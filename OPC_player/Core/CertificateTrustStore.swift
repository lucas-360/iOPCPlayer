//
//  CertificateTrustStore.swift
//  OPC_player
//
//  Trust-on-first-use (TOFU) store for OPC UA server certificates plus the
//  client's own application instance certificate. Everything lives inside the
//  sandbox container under Application Support/iOPCPlayer/pki:
//
//    pki/own/client_cert.der , client_key.der   — our channel certificate
//    pki/own/archive/<date>/                     — replaced own pairs (never deleted)
//    pki/trusted/<sha256>.der                    — user-trusted server certs
//    pki/trusted-ignore-time/<sha256>            — trusted despite invalid dates
//    pki/servers.json                            — server -> last trusted thumbprint
//
//  Trust is enforced by open62541's real certificate verifier: the trusted
//  server certs are passed to setDefaultEncryption as the trust list. We never
//  hand-roll certificate verification.
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import CryptoKit
import Security
import Synchronization
import os

/// Whether a certificate is inside its validity period.
nonisolated enum CertificateTimeValidity: Sendable, Equatable {
    case valid
    case notYetValid(since: Date)
    case expired(at: Date)

    var isValid: Bool { self == .valid }
}

/// Details shown in the trust prompt and the certificate views. The
/// thumbprint (SHA-256 of the DER) is the security-critical identifier; the
/// other fields are best-effort display.
nonisolated struct CertificateDisplayInfo: Identifiable, Sendable {
    let id = UUID()
    let der: Data
    let commonName: String
    let thumbprint: String
    let notBefore: Date?
    let notAfter: Date?
    var sha1Thumbprint: String = ""
    var issuer: String = ""
    /// ApplicationUri from the subjectAltName (OPC UA requires it).
    var applicationUri: String?
    var dnsNames: [String] = []
    /// IP addresses from the subjectAltName (servers addressed by IP).
    var ipAddresses: [String] = []
    var keySizeBits: Int?
    var serialNumber: String = ""
    var isSelfSigned = false
    var isCertificateAuthority = false
    /// Trusted although outside its validity period (explicit user decision).
    var ignoresTimeValidity = false

    /// Thumbprint grouped in colon-separated byte pairs for readability.
    var thumbprintGrouped: String { Self.grouped(thumbprint) }
    var sha1Grouped: String { Self.grouped(sha1Thumbprint) }
    /// The same, split into lines of whole bytes, so a fingerprint never
    /// wraps inside a byte pair and compares line by line with the operator.
    var thumbprintLines: String { Self.fingerprintLines(thumbprintGrouped) }
    var sha1Lines: String { Self.fingerprintLines(sha1Grouped) }

    /// Colon-separated byte pairs in balanced lines of at most
    /// `maxBytesPerLine` (SHA-256: 2 x 16, SHA-1: 2 x 10).
    static func fingerprintLines(_ grouped: String, maxBytesPerLine: Int = 16) -> String {
        let bytes = grouped.split(separator: ":")
        guard maxBytesPerLine > 0, bytes.count > maxBytesPerLine else { return grouped }
        let lineCount = (bytes.count + maxBytesPerLine - 1) / maxBytesPerLine
        let perLine = (bytes.count + lineCount - 1) / lineCount
        return stride(from: 0, to: bytes.count, by: perLine).map { start in
            bytes[start..<min(start + perLine, bytes.count)].joined(separator: ":")
        }.joined(separator: "\n")
    }

    func timeValidity(at now: Date = Date()) -> CertificateTimeValidity {
        CertificateTrustStore.timeValidity(notBefore: notBefore, notAfter: notAfter, now: now)
    }

    /// Host names and IP addresses the certificate is issued for.
    var hostNames: [String] { dnsNames + ipAddresses }

    /// The certificate names `host` (DNS name, case-insensitive, or IP
    /// address in any notation of the same address). False when it names no
    /// host at all; callers decide whether that is a mismatch.
    func names(host: String) -> Bool {
        let wanted = CertificateTrustStore.normalizedHost(host)
        guard !wanted.isEmpty else { return false }
        return hostNames.contains { CertificateTrustStore.normalizedHost($0) == wanted }
    }

    private static func grouped(_ hex: String) -> String {
        stride(from: 0, to: hex.count, by: 2).map { i -> String in
            let start = hex.index(hex.startIndex, offsetBy: i)
            let end = hex.index(start, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            return String(hex[start..<end]).uppercased()
        }.joined(separator: ":")
    }
}

/// Result of pinning a server certificate.
nonisolated enum CertificateTrustOutcome: Sendable, Equatable {
    case trusted
    /// Outside its validity period and no explicit override was given.
    case timeInvalid(CertificateTimeValidity)
    case writeFailed(String)
}

/// State of the client's own certificate.
nonisolated enum ClientCertificateStatus: Sendable, Equatable {
    case missing
    /// Files exist but can't be parsed (or the key is missing).
    case unusable
    case valid(notAfter: Date)
    /// Within `CertificateTrustStore.warningLeadTime` of its end.
    case expiringSoon(notAfter: Date)
    case expired(notAfter: Date)
}

/// What `provisionClientCertificate` did.
nonisolated enum ClientCertificateProvisioning: Sendable, Equatable {
    case existing(ClientCertificateStatus)
    case created(thumbprint: String)
    /// The old pair was archived; servers must trust the new certificate.
    case renewed(oldThumbprint: String, newThumbprint: String)
    case failed(String)

    var isUsable: Bool {
        switch self {
        case .created, .renewed: return true
        case .existing(let status):
            if case .valid = status { return true }
            if case .expiringSoon = status { return true }
            return false
        case .failed: return false
        }
    }
}

nonisolated enum CertificateFileFormat: String, CaseIterable, Sendable {
    case der, pem
}

nonisolated enum CertificateStoreError: Error, LocalizedError, Equatable {
    case unreadable(String)
    case notACertificate
    case encryptedKey
    case keyDoesNotMatch
    case timeInvalid(CertificateTimeValidity)
    case writeFailed(String)
    case generationFailed
    case notARevocationList

    var errorDescription: String? {
        switch self {
        case .unreadable(let message): return String(localized: "The file could not be read: \(message)")
        case .notACertificate: return String(localized: "The file does not contain an X.509 certificate (DER or PEM).")
        case .encryptedKey: return String(localized: "The private key is password-protected. Export it without a password first.")
        case .keyDoesNotMatch: return String(localized: "The private key does not belong to the certificate.")
        case .timeInvalid(let validity):
            switch validity {
            case .valid: return nil
            case .expired(let date):
                return String(localized: "The certificate expired on \(date.formatted(date: .abbreviated, time: .shortened)).")
            case .notYetValid(let date):
                return String(localized: "The certificate is only valid from \(date.formatted(date: .abbreviated, time: .shortened)).")
            }
        case .writeFailed(let message): return String(localized: "The certificate could not be saved: \(message)")
        case .generationFailed: return String(localized: "A new client certificate could not be created.")
        case .notARevocationList: return String(localized: "The file does not contain a certificate revocation list (DER or PEM).")
        }
    }
}

/// Nonisolated: file and Security-framework work that callers run off the
/// main actor (provisioning) as well as from views.
nonisolated enum CertificateTrustStore {
    /// ApplicationUri embedded in the client certificate. The client must
    /// announce the same URI, or strict servers reject secure sessions with
    /// BadCertificateUriInvalid.
    nonisolated static let clientApplicationUri: String = OPCUAClientApplicationUri

    nonisolated private static let logger = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "pki")

    // FileManager.default is thread-safe for the operations used here (no
    // delegate). Computed + nonisolated (no shared static storage) so the
    // certificate-provisioning chain below can run off the main actor.
    nonisolated private static var fm: FileManager { .default }

    /// Tests point the store at a temporary folder; nil = Application Support.
    nonisolated private static let baseOverride = Mutex<URL?>(nil)

    nonisolated static func useDirectoryForTesting(_ url: URL?) {
        baseOverride.withLock { $0 = url }
    }

    // Locations. nonisolated because they are reached from the off-main
    // ensureClientCertificate; they only build URLs from app-private paths.

    nonisolated static var pkiDir: URL {
        if let override = baseOverride.withLock({ $0 }) { return override }
        let base = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                appropriateFor: nil, create: true)) ?? fm.temporaryDirectory
        return base.appendingPathComponent("iOPCPlayer/pki", isDirectory: true)
    }
    nonisolated static var ownDir: URL { pkiDir.appendingPathComponent("own", isDirectory: true) }
    nonisolated static var trustedDir: URL { pkiDir.appendingPathComponent("trusted", isDirectory: true) }
    nonisolated static var timeOverrideDir: URL { pkiDir.appendingPathComponent("trusted-ignore-time", isDirectory: true) }
    nonisolated static var revocationDir: URL { pkiDir.appendingPathComponent("crl", isDirectory: true) }
    nonisolated private static var serverIndexURL: URL { pkiDir.appendingPathComponent("servers.json") }

    nonisolated static var ownCertPath: String { ownDir.appendingPathComponent("client_cert.der").path }
    nonisolated static var ownKeyPath: String { ownDir.appendingPathComponent("client_key.der").path }

    /// The own folder holds the private key (and its archived predecessors):
    /// owner-only (0700), also for folders created by older versions.
    nonisolated private static func ensureDirs() {
        let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: NSNumber(value: 0o700)]
        try? fm.createDirectory(at: ownDir, withIntermediateDirectories: true, attributes: ownerOnly)
        try? fm.setAttributes(ownerOnly, ofItemAtPath: ownDir.path)
        try? fm.createDirectory(at: trustedDir, withIntermediateDirectories: true)
    }

    // Thumbprints

    nonisolated static func thumbprint(_ der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func sha1Thumbprint(_ der: Data) -> String {
        Insecure.SHA1.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }

    // Validity

    nonisolated static func timeValidity(notBefore: Date?, notAfter: Date?, now: Date = Date()) -> CertificateTimeValidity {
        if let notBefore, now < notBefore { return .notYetValid(since: notBefore) }
        if let notAfter, now > notAfter { return .expired(at: notAfter) }
        return .valid
    }

    /// A cert whose dates can't be parsed counts as valid — open62541's
    /// verifier stays the authoritative time check.
    nonisolated static func timeValidity(of der: Data, now: Date = Date()) -> CertificateTimeValidity {
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else { return .valid }
        return timeValidity(notBefore: SecCertificateCopyNotValidBeforeDate(certificate) as Date?,
                            notAfter: SecCertificateCopyNotValidAfterDate(certificate) as Date?, now: now)
    }

    // Server-certificate trust (TOFU)

    private static func trustedURL(_ der: Data) -> URL {
        trustedDir.appendingPathComponent("\(thumbprint(der)).der")
    }

    private static func timeOverrideURL(_ der: Data) -> URL {
        timeOverrideDir.appendingPathComponent(thumbprint(der))
    }

    /// The certificate itself is in the trust list (whatever its dates).
    static func isPinned(_ der: Data) -> Bool {
        fm.fileExists(atPath: trustedURL(der).path)
    }

    static func ignoresTimeValidity(_ der: Data) -> Bool {
        fm.fileExists(atPath: timeOverrideURL(der).path)
    }

    /// Pinned and inside its validity period, or issued by a trusted CA.
    /// Never true outside the validity period: the C++ verifier rejects such
    /// a certificate also with a time override (pinned by a 2.0 beta), so a
    /// caller trusting it would only start a connect that fails.
    static func isTrusted(_ der: Data, now: Date = Date()) -> Bool {
        guard timeValidity(of: der, now: now).isValid else { return false }
        return isPinned(der) || isIssuedByTrustedAuthority(der, now: now)
    }

    /// Kept for existing callers; see `pin` for the reason of a refusal.
    @discardableResult
    static func trust(_ der: Data) -> Bool {
        pin(der) == .trusted
    }

    /// Adds the certificate to the trust list. A certificate outside its
    /// validity period is only pinned with `ignoringTimeValidity` (an explicit
    /// user decision, kept from the 2.0 betas). The secure channel still
    /// rejects such a certificate: no time override reaches the connection,
    /// so the marker only shows in the certificate list. `server` records
    /// which server presented it, so a later different certificate is
    /// recognized.
    @discardableResult
    static func pin(_ der: Data, ignoringTimeValidity: Bool = false, forServer server: String? = nil) -> CertificateTrustOutcome {
        let validity = timeValidity(of: der)
        if !validity.isValid && !ignoringTimeValidity { return .timeInvalid(validity) }
        ensureDirs()
        do {
            try der.write(to: trustedURL(der), options: .atomic)
            if !validity.isValid {
                try fm.createDirectory(at: timeOverrideDir, withIntermediateDirectories: true)
                try Data().write(to: timeOverrideURL(der))
            }
        } catch {
            return .writeFailed(error.localizedDescription)
        }
        if let server { recordServer(server, thumbprint: thumbprint(der)) }
        return .trusted
    }

    /// Thumbprints (SHA-256 hex) the user trusted despite invalid dates. Not
    /// handed to the connection: the secure channel rejects
    /// BadCertificateTimeInvalid for every certificate, these included.
    static func timeOverrideThumbprints() -> [String] {
        let files = (try? fm.contentsOfDirectory(atPath: timeOverrideDir.path)) ?? []
        // Only for certificates that are still pinned.
        return files.filter { fm.fileExists(atPath: trustedDir.appendingPathComponent("\($0).der").path) }.sorted()
    }

    /// All currently-trusted server certificates as file paths, to hand to the
    /// C++ layer as open62541's trust list.
    static func trustedCertPaths() -> [String] {
        guard let files = try? fm.contentsOfDirectory(at: trustedDir,
                                                      includingPropertiesForKeys: nil) else { return [] }
        return files.filter { $0.pathExtension == "der" }.map(\.path).sorted()
    }

    /// Parsed display info for every trusted server certificate (for the
    /// management UI). Skips files that can't be read.
    static func trustedCertificates() -> [CertificateDisplayInfo] {
        trustedCertPaths().compactMap { path in
            guard let der = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
            return info(for: der)
        }.sorted { $0.commonName.localizedCaseInsensitiveCompare($1.commonName) == .orderedAscending }
    }

    /// Remove a certificate from the trust list by its DER (revoke trust).
    @discardableResult
    static func untrust(_ der: Data) -> Bool {
        try? fm.removeItem(at: timeOverrideURL(der))
        do { try fm.removeItem(at: trustedURL(der)); return true } catch { return false }
    }

    /// Imports a server or CA certificate file (DER, PEM; the first
    /// certificate of a PEM bundle) into the trust list.
    @discardableResult
    static func importTrustedCertificate(from url: URL, ignoringTimeValidity: Bool = false) throws(CertificateStoreError) -> CertificateDisplayInfo {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw .unreadable(error.localizedDescription) }
        guard let der = certificateDER(from: data) else { throw .notACertificate }
        switch pin(der, ignoringTimeValidity: ignoringTimeValidity) {
        case .trusted: return info(for: der)
        case .timeInvalid(let validity): throw .timeInvalid(validity)
        case .writeFailed(let message): throw .writeFailed(message)
        }
    }

    // Changed certificates

    /// "host:port" of an endpoint URL, the key of the server index.
    nonisolated static func serverKey(_ url: String) -> String {
        guard let components = URLComponents(string: url.trimmingCharacters(in: .whitespaces)),
              let host = components.host?.lowercased() else { return url.lowercased() }
        return "\(host):\(components.port ?? 4840)"
    }

    private static func loadServerIndex() -> [String: String] {
        guard let data = try? Data(contentsOf: serverIndexURL),
              let index = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return index
    }

    private static func recordServer(_ server: String, thumbprint: String) {
        var index = loadServerIndex()
        index[serverKey(server)] = thumbprint
        ensureDirs()
        if let data = try? JSONEncoder().encode(index) {
            try? data.write(to: serverIndexURL, options: .atomic)
        }
    }

    /// Another server than `server` is recorded with this certificate, so it
    /// must stay in the trust list when `server` gets a new one.
    static func isRecordedForOtherServer(_ der: Data, except server: String) -> Bool {
        let own = serverKey(server)
        let wanted = thumbprint(der)
        return loadServerIndex().contains { $0.key != own && $0.value == wanted }
    }

    /// Whether replacing `previous` for `server` may remove it from the trust
    /// list. Asked before the new certificate is pinned. Only a certificate
    /// recorded for exactly this server and for no other one is removed. A
    /// pin without such a record (trusted before 2.0, matched by its
    /// ApplicationUri) may serve another port of the device that was not
    /// connected since, so it stays and only the new pin is added.
    static func removesReplacedCertificate(_ previous: Data, forServer server: String) -> Bool {
        loadServerIndex()[serverKey(server)] == thumbprint(previous)
            && !isRecordedForOtherServer(previous, except: server)
    }

    /// Records that `server` presented `der` (on trust), so a different
    /// certificate of the same server is recognized as a change later.
    static func rememberServer(_ server: String, for der: Data) {
        recordServer(server, thumbprint: thumbprint(der))
    }

    /// The certificate this server presented when it was trusted is still
    /// pinned and inside its validity period. An unattended connect (at
    /// launch) requires it for secure profiles, so no trust prompt is skipped.
    static func hasTrustedCertificate(forServer server: String, now: Date = Date()) -> Bool {
        guard let known = loadServerIndex()[serverKey(server)],
              let data = try? Data(contentsOf: trustedDir.appendingPathComponent("\(known).der")) else { return false }
        return isTrusted(data, now: now)
    }

    /// The certificate trusted before for this server when the server now
    /// presents a different one; the prompt then warns about a changed
    /// certificate. The host:port index decides. Without an entry (trusted
    /// before 2.0, or under another port) a pinned certificate counts only if
    /// it has the same ApplicationUri and also names this host: many devices
    /// share a default ApplicationUri (e.g. every open62541 server), so the
    /// URI alone would raise a false alarm on the first contact. A pinned
    /// certificate that the index records for another server belongs to that
    /// server and is never taken as this server's previous one.
    static func previouslyTrustedCertificate(forServer server: String, presented der: Data) -> CertificateDisplayInfo? {
        let presented = thumbprint(der)
        let index = loadServerIndex()
        if let known = index[serverKey(server)] {
            guard known != presented,
                  let data = try? Data(contentsOf: trustedDir.appendingPathComponent("\(known).der")) else { return nil }
            return info(for: data)
        }
        guard let uri = info(for: der).applicationUri, !uri.isEmpty,
              let host = URLComponents(string: server.trimmingCharacters(in: .whitespaces))?.host else { return nil }
        return trustedCertificates().first {
            $0.applicationUri == uri && $0.thumbprint != presented && !$0.isCertificateAuthority
                && !index.values.contains($0.thumbprint) && $0.names(host: host)
        }
    }

    /// Lowercased host without IPv6 brackets; IP addresses in canonical form.
    nonisolated static func normalizedHost(_ host: String) -> String {
        var text = host.trimmingCharacters(in: .whitespaces).lowercased()
        if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        if let zone = text.firstIndex(of: "%") { text = String(text[..<zone]) }
        return canonicalIP(text) ?? text
    }

    /// inet_ntop form of an IPv4/IPv6 address text; nil for host names.
    nonisolated private static func canonicalIP(_ text: String) -> String? {
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 { return ipString(Data(bytes: &v4, count: MemoryLayout<in_addr>.size)) }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, text, &v6) == 1 { return ipString(Data(bytes: &v6, count: MemoryLayout<in6_addr>.size)) }
        return nil
    }

    /// Text of a 4- or 16-byte address (as stored in an iPAddress SAN).
    nonisolated static func ipString(_ bytes: Data) -> String? {
        let family: Int32
        switch bytes.count {
        case 4: family = AF_INET
        case 16: family = AF_INET6
        default: return nil
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let ok = bytes.withUnsafeBytes { raw in
            inet_ntop(family, raw.baseAddress, &buffer, socklen_t(buffer.count)) != nil
        }
        guard ok else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    // Revocation lists

    /// Imports a certificate revocation list (DER or PEM "X509 CRL") of a
    /// trusted CA. Stored by content hash, so importing the same list twice
    /// keeps one copy. Not wired to the connection yet: the secure channel
    /// gets no revocation list, so revoked certificates are not detected
    /// (the certificate window says so).
    @discardableResult
    static func importRevocationList(from url: URL) throws(CertificateStoreError) -> URL {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw .unreadable(error.localizedDescription) }
        guard let der = revocationListDER(from: data) else { throw .notARevocationList }
        let target = revocationDir.appendingPathComponent("\(thumbprint(der)).crl")
        do {
            try fm.createDirectory(at: revocationDir, withIntermediateDirectories: true)
            try der.write(to: target, options: .atomic)
        } catch {
            throw .writeFailed(error.localizedDescription)
        }
        return target
    }

    static func revocationListPaths() -> [String] {
        let files = (try? fm.contentsOfDirectory(at: revocationDir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "crl" }.map(\.path).sorted()
    }

    @discardableResult
    static func removeRevocationList(at path: String) -> Bool {
        // Only files of the store, never an arbitrary path.
        let url = URL(fileURLWithPath: path)
        // Resolved on both sides: the folder may be reached through a symlink
        // (/var and /private/var), and the listing returns either spelling.
        guard url.deletingLastPathComponent().resolvingSymlinksInPath()
                == revocationDir.resolvingSymlinksInPath() else { return false }
        return (try? fm.removeItem(at: url)) != nil
    }

    /// DER of a CRL: SEQUENCE { tbsCertList SEQUENCE, algorithm SEQUENCE,
    /// signature BIT STRING } spanning the whole input. Structure check only;
    /// open62541 verifies the signature against the issuing CA.
    nonisolated static func revocationListDER(from data: Data) -> Data? {
        let der = pemBlock(in: data, labels: ["X509 CRL"])?.der ?? data
        let bytes = [UInt8](der)
        var index = 0
        func header(_ tag: UInt8) -> Int? {
            guard index < bytes.count, bytes[index] == tag, index + 1 < bytes.count else { return nil }
            index += 1
            let first = Int(bytes[index])
            index += 1
            guard first & 0x80 != 0 else { return first }
            let count = first & 0x7F
            guard (1...4).contains(count), index + count <= bytes.count else { return nil }
            var length = 0
            for _ in 0..<count {
                length = length << 8 | Int(bytes[index])
                index += 1
            }
            return length
        }
        guard let outer = header(0x30), index + outer == bytes.count,
              let tbs = header(0x30), index + tbs <= bytes.count else { return nil }
        index += tbs
        guard let algorithm = header(0x30), index + algorithm <= bytes.count else { return nil }
        index += algorithm
        guard let signature = header(0x03), index + signature == bytes.count else { return nil }
        return der
    }

    // Trusted authorities

    /// Chain check against trusted CA certificates (basicConstraints CA).
    /// Only the gate before connecting; open62541 verifies authoritatively.
    static func isIssuedByTrustedAuthority(_ der: Data, now: Date = Date()) -> Bool {
        let anchors = trustedCertificates().filter(\.isCertificateAuthority)
            .compactMap { SecCertificateCreateWithData(nil, $0.der as CFData) }
        guard !anchors.isEmpty, let leaf = SecCertificateCreateWithData(nil, der as CFData) else { return false }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(leaf, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
              let trust else { return false }
        SecTrustSetAnchorCertificates(trust, anchors as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        SecTrustSetNetworkFetchAllowed(trust, false)
        SecTrustSetVerifyDate(trust, now as CFDate)
        return SecTrustEvaluateWithError(trust, nil)
    }

    // Client instance certificate

    /// Serializes provisioning: generation is slow (RSA keygen) and must never
    /// run twice at once for the same files. NSLock (a mutex, not a spin lock)
    /// because the critical section blocks for a noticeable time.
    nonisolated private static let provisioningLock = NSLock()

    /// Warn this long before the own certificate expires.
    nonisolated static let warningLeadTime: TimeInterval = 30 * 24 * 60 * 60
    /// Renew automatically only this close to the end (or after it): earlier
    /// the certificate stays, because every server that trusts it would
    /// reject a new one.
    nonisolated static let automaticRenewalLeadTime: TimeInterval = 24 * 60 * 60

    nonisolated private static let warnedThisLaunch = Mutex(false)

    nonisolated static func clientCertificateStatus(now: Date = Date()) -> ClientCertificateStatus {
        let certURL = URL(fileURLWithPath: ownCertPath)
        let keyURL = URL(fileURLWithPath: ownKeyPath)
        guard isNonEmptyFile(certURL) || isNonEmptyFile(keyURL) else { return .missing }
        guard isNonEmptyFile(certURL), isNonEmptyFile(keyURL),
              let der = try? Data(contentsOf: certURL),
              let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let notAfter = SecCertificateCopyNotValidAfterDate(certificate) as Date?
        else { return .unusable }
        if now > notAfter { return .expired(notAfter: notAfter) }
        if notAfter.timeIntervalSince(now) < warningLeadTime { return .expiringSoon(notAfter: notAfter) }
        return .valid(notAfter: notAfter)
    }

    /// Kept for existing callers: true when a usable own pair exists.
    @discardableResult
    nonisolated static func ensureClientCertificate() -> Bool {
        provisionClientCertificate().isUsable
    }

    /// Ensures the client owns a usable channel certificate. A missing or
    /// unusable pair is created; an existing one is kept until shortly before
    /// it expires (then renewed and archived, with a notice). While it expires
    /// within 30 days a warning is shown once per launch.
    ///
    /// `nonisolated` so callers can run it off the main actor via `Task.detached`
    /// (blocking file/crypto work). Concurrent calls are serialized by
    /// `provisioningLock`; the new pair is generated under temporary names and
    /// moved into place with atomic renames, so a reader never sees a
    /// half-written file. The private key file is owner-only (0600).
    nonisolated static func provisionClientCertificate(now: Date = Date()) -> ClientCertificateProvisioning {
        provisioningLock.lock()
        defer { provisioningLock.unlock() }
        ensureDirs()

        let status = clientCertificateStatus(now: now)
        switch status {
        case .valid:
            restrictKeyPermissions(ownKeyPath)
            return .existing(status)
        case .expiringSoon(let notAfter) where notAfter.timeIntervalSince(now) > automaticRenewalLeadTime:
            restrictKeyPermissions(ownKeyPath)
            warnOnce(notAfter: notAfter)
            return .existing(status)
        case .missing, .unusable:
            guard let created = generatePair() else { return .failed(String(localized: "Client certificate could not be created")) }
            return .created(thumbprint: created)
        case .expiringSoon, .expired:
            let old = ownThumbprint() ?? ""
            archiveOwnPair(now: now)
            guard let created = generatePair() else { return .failed(String(localized: "Client certificate could not be renewed")) }
            notifyRenewal(newThumbprint: created)
            return .renewed(oldThumbprint: old, newThumbprint: created)
        }
    }

    /// Explicit renewal from the certificate view: the old pair is archived.
    nonisolated static func renewClientCertificate(now: Date = Date()) -> ClientCertificateProvisioning {
        provisioningLock.lock()
        defer { provisioningLock.unlock() }
        ensureDirs()
        let old = ownThumbprint() ?? ""
        archiveOwnPair(now: now)
        guard let created = generatePair() else { return .failed(String(localized: "Client certificate could not be renewed")) }
        return old.isEmpty ? .created(thumbprint: created) : .renewed(oldThumbprint: old, newThumbprint: created)
    }

    /// Replaces the own pair by an imported certificate (DER/PEM) and its
    /// unencrypted private key (DER/PEM, PKCS#1 or PKCS#8). The key must
    /// belong to the certificate. The previous pair is archived.
    nonisolated static func importClientCertificate(certificate certURL: URL, privateKey keyURL: URL,
                                                    now: Date = Date()) throws(CertificateStoreError) -> CertificateDisplayInfo {
        let certData: Data
        let keyData: Data
        do {
            certData = try Data(contentsOf: certURL)
            keyData = try Data(contentsOf: keyURL)
        } catch {
            throw .unreadable(error.localizedDescription)
        }
        guard let der = certificateDER(from: certData),
              let certificate = SecCertificateCreateWithData(nil, der as CFData) else { throw .notACertificate }
        let keyDER = try privateKeyDER(from: keyData)
        guard keyMatches(keyDER, certificate: certificate) else { throw .keyDoesNotMatch }
        let validity = timeValidity(of: der, now: now)
        guard validity.isValid else { throw .timeInvalid(validity) }

        provisioningLock.lock()
        defer { provisioningLock.unlock() }
        ensureDirs()
        archiveOwnPair(now: now)
        let token = UUID().uuidString
        let tmpCert = ownDir.appendingPathComponent(".client_cert.\(token).tmp")
        let tmpKey = ownDir.appendingPathComponent(".client_key.\(token).tmp")
        defer {
            try? fm.removeItem(at: tmpCert)
            try? fm.removeItem(at: tmpKey)
        }
        do {
            try keyDER.write(to: tmpKey)
            try der.write(to: tmpCert)
        } catch {
            throw .writeFailed(error.localizedDescription)
        }
        guard restrictKeyPermissions(tmpKey.path),
              rename(tmpKey.path, ownKeyPath) == 0,
              rename(tmpCert.path, ownCertPath) == 0
        else { throw .writeFailed(String(cString: strerror(errno))) }
        return info(for: der)
    }

    /// Own certificate for display; nil before the first secure connect.
    static func ownCertificateInfo() -> CertificateDisplayInfo? {
        guard let der = try? Data(contentsOf: URL(fileURLWithPath: ownCertPath)), !der.isEmpty else { return nil }
        return info(for: der)
    }

    /// The own certificate (never the private key) for a server admin.
    static func exportOwnCertificate(format: CertificateFileFormat) -> Data? {
        guard let der = try? Data(contentsOf: URL(fileURLWithPath: ownCertPath)), !der.isEmpty else { return nil }
        return format == .der ? der : Data(pemEncoded(der).utf8)
    }

    nonisolated private static func ownThumbprint() -> String? {
        (try? Data(contentsOf: URL(fileURLWithPath: ownCertPath))).map(thumbprint)
    }

    /// Copies the current pair to `own/archive/<date>/` (archive, not delete).
    nonisolated private static func archiveOwnPair(now: Date) {
        guard fm.fileExists(atPath: ownCertPath) || fm.fileExists(atPath: ownKeyPath) else { return }
        let stamp = ISO8601DateFormatter.string(from: now, timeZone: .gmt, formatOptions: [.withFullDate, .withTime])
            .replacingOccurrences(of: ":", with: "-")
        let folder = ownDir.appendingPathComponent("archive/\(stamp)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: NSNumber(value: 0o700)])
            for path in [ownCertPath, ownKeyPath] where fm.fileExists(atPath: path) {
                try fm.copyItem(atPath: path, toPath: folder.appendingPathComponent((path as NSString).lastPathComponent).path)
            }
            restrictKeyPermissions(folder.appendingPathComponent("client_key.der").path)
        } catch {
            logger.error("Archiving the client certificate failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// New self-signed pair via the bridge (open62541 UA_CreateCertificate);
    /// returns its thumbprint. Caller holds `provisioningLock`.
    nonisolated private static func generatePair() -> String? {
        let certURL = URL(fileURLWithPath: ownCertPath)
        let keyURL = URL(fileURLWithPath: ownKeyPath)
        let token = UUID().uuidString
        let tmpCert = ownDir.appendingPathComponent(".client_cert.\(token).tmp")
        let tmpKey = ownDir.appendingPathComponent(".client_key.\(token).tmp")
        // Leftovers only exist on failure; after the renames these are no-ops.
        defer {
            try? fm.removeItem(at: tmpCert)
            try? fm.removeItem(at: tmpKey)
        }
        do {
            try OPCUAClient.generateInstanceCertificate(toCertPath: tmpCert.path,
                                                        keyPath: tmpKey.path,
                                                        applicationUri: clientApplicationUri,
                                                        commonName: "iOPCPlayer@localhost")
        } catch {
            return nil
        }
        guard isNonEmptyFile(tmpCert), isNonEmptyFile(tmpKey),
              restrictKeyPermissions(tmpKey.path)
        else { return nil }
        // rename(2) is atomic within the directory and replaces an existing
        // file. Key first, so the published certificate never precedes its key.
        guard rename(tmpKey.path, keyURL.path) == 0,
              rename(tmpCert.path, certURL.path) == 0,
              let der = try? Data(contentsOf: certURL)
        else { return nil }
        return thumbprint(der)
    }

    nonisolated private static func warnOnce(notAfter: Date) {
        let first = warnedThisLaunch.withLock { (warned: inout Bool) -> Bool in
            defer { warned = true }
            return !warned
        }
        guard first else { return }
        let date = notAfter.formatted(date: .abbreviated, time: .omitted)
        Task { @MainActor in
            ToastManager.shared.warning(
                String(localized: "Client certificate expires soon"),
                message: String(localized: "It expires on \(date). Renew it under Certificates and give the new certificate to the server administrators."))
        }
    }

    nonisolated private static func notifyRenewal(newThumbprint: String) {
        logger.notice("Client certificate renewed, new SHA-256 \(newThumbprint, privacy: .public)")
        Task { @MainActor in
            ToastManager.shared.warning(
                String(localized: "Client certificate renewed"),
                message: String(localized: "The old certificate expired. Servers that trusted it must trust the new one (see Certificates)."))
        }
    }

    nonisolated private static func isNonEmptyFile(_ url: URL) -> Bool {
        guard let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else {
            return false
        }
        return size.intValue > 0
    }

    /// Private key must be owner-only (0600). Returns false if it can't be set.
    @discardableResult
    nonisolated private static func restrictKeyPermissions(_ path: String) -> Bool {
        (try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: path)) != nil
    }

    // Encoding

    /// "-----BEGIN CERTIFICATE-----" with 64-character lines.
    nonisolated static func pemEncoded(_ der: Data, label: String = "CERTIFICATE") -> String {
        let base64 = der.base64EncodedString()
        var lines: [String] = []
        var index = base64.startIndex
        while index < base64.endIndex {
            let end = base64.index(index, offsetBy: 64, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(String(base64[index..<end]))
            index = end
        }
        return "-----BEGIN \(label)-----\n" + lines.joined(separator: "\n") + "\n-----END \(label)-----\n"
    }

    /// DER of the first PEM block with one of `labels`, nil if none.
    nonisolated static func pemBlock(in data: Data, labels: [String]) -> (label: String, der: Data)? {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else { return nil }
        for label in labels {
            guard let start = text.range(of: "-----BEGIN \(label)-----"),
                  let end = text.range(of: "-----END \(label)-----", range: start.upperBound..<text.endIndex)
            else { continue }
            let body = text[start.upperBound..<end.lowerBound]
            if body.contains("Proc-Type:") { return (label, Data()) }
            let base64 = body.filter { !$0.isWhitespace }
            guard let der = Data(base64Encoded: base64) else { continue }
            return (label, der)
        }
        return nil
    }

    /// Certificate DER from DER or PEM input.
    nonisolated static func certificateDER(from data: Data) -> Data? {
        if SecCertificateCreateWithData(nil, data as CFData) != nil { return data }
        guard let block = pemBlock(in: data, labels: ["CERTIFICATE", "X509 CERTIFICATE"]),
              SecCertificateCreateWithData(nil, block.der as CFData) != nil else { return nil }
        return block.der
    }

    /// Unencrypted private key DER (PKCS#1 or PKCS#8) from DER or PEM input.
    nonisolated static func privateKeyDER(from data: Data) throws(CertificateStoreError) -> Data {
        if pemBlock(in: data, labels: ["ENCRYPTED PRIVATE KEY"]) != nil {
            throw .encryptedKey
        }
        if let block = pemBlock(in: data, labels: ["RSA PRIVATE KEY", "PRIVATE KEY", "EC PRIVATE KEY"]) {
            guard !block.der.isEmpty else { throw .encryptedKey }
            return block.der
        }
        guard data.first == 0x30 else { throw .unreadable(String(localized: "Unknown private key format")) }
        return data
    }

    /// The key's public part equals the certificate's public key (RSA).
    nonisolated static func keyMatches(_ keyDER: Data, certificate: SecCertificate) -> Bool {
        guard let certificateKey = SecCertificateCopyKey(certificate),
              let certificatePublic = SecKeyCopyExternalRepresentation(certificateKey, nil) as Data? else { return false }
        for candidate in [keyDER, pkcs8Payload(keyDER)].compactMap({ $0 }) {
            let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                                             kSecAttrKeyClass as String: kSecAttrKeyClassPrivate]
            if let privateKey = SecKeyCreateWithData(candidate as CFData, attributes as CFDictionary, nil),
               let publicKey = SecKeyCopyPublicKey(privateKey),
               let publicData = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? {
                return publicData == certificatePublic
            }
        }
        return false
    }

    /// The inner PKCS#1 key of a PKCS#8 PrivateKeyInfo
    /// (SEQUENCE { INTEGER, SEQUENCE algorithm, OCTET STRING key }).
    nonisolated static func pkcs8Payload(_ der: Data) -> Data? {
        let bytes = [UInt8](der)
        var index = 0
        func readHeader(expecting tag: UInt8) -> Int? {
            guard index < bytes.count, bytes[index] == tag else { return nil }
            index += 1
            guard index < bytes.count else { return nil }
            var length = Int(bytes[index])
            index += 1
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard count <= 4, index + count <= bytes.count else { return nil }
                length = 0
                for _ in 0..<count {
                    length = (length << 8) | Int(bytes[index])
                    index += 1
                }
            }
            return index + length <= bytes.count ? length : nil
        }
        guard readHeader(expecting: 0x30) != nil,
              let versionLength = readHeader(expecting: 0x02) else { return nil }
        index += versionLength
        guard let algorithmLength = readHeader(expecting: 0x30) else { return nil }
        index += algorithmLength
        guard let keyLength = readHeader(expecting: 0x04) else { return nil }
        return Data(bytes[index..<(index + keyLength)])
    }

    // Parse for display

    static func info(for der: Data) -> CertificateDisplayInfo {
        var commonName = "—"
        var notBefore: Date?
        var notAfter: Date?
        var display = CertificateDisplayInfo(der: der, commonName: commonName, thumbprint: thumbprint(der),
                                             notBefore: nil, notAfter: nil)
        guard let cert = SecCertificateCreateWithData(nil, der as CFData) else { return display }

        var cn: CFString?
        if SecCertificateCopyCommonName(cert, &cn) == errSecSuccess, let s = cn as String? {
            commonName = s
        }
        // macOS 15+ accessors (deployment target 26) replace the older
        // SecCertificateCopyValues dictionary parsing for the dates.
        notBefore = SecCertificateCopyNotValidBeforeDate(cert) as Date?
        notAfter = SecCertificateCopyNotValidAfterDate(cert) as Date?
        display = CertificateDisplayInfo(der: der, commonName: commonName, thumbprint: thumbprint(der),
                                         notBefore: notBefore, notAfter: notAfter)
        display.sha1Thumbprint = sha1Thumbprint(der)
        if let serial = SecCertificateCopySerialNumberData(cert, nil) as Data? {
            display.serialNumber = serial.map { String(format: "%02X", $0) }.joined(separator: ":")
        }
        if let key = SecCertificateCopyKey(cert),
           let attributes = SecKeyCopyAttributes(key) as? [String: Any] {
            display.keySizeBits = (attributes[kSecAttrKeySizeInBits as String] as? NSNumber)?.intValue
        }
        if let subject = SecCertificateCopyNormalizedSubjectSequence(cert) as Data?,
           let issuer = SecCertificateCopyNormalizedIssuerSequence(cert) as Data? {
            display.isSelfSigned = subject == issuer
        }

        let keys = [kSecOIDSubjectAltName, kSecOIDX509V1IssuerName, kSecOIDBasicConstraints] as CFArray
        if let values = SecCertificateCopyValues(cert, keys, nil) as? [String: Any] {
            for entry in propertyEntries(values[kSecOIDSubjectAltName as String]) {
                let label = (entry[kSecPropertyKeyLabel as String] as? String ?? "").lowercased()
                let value = entry[kSecPropertyKeyValue as String]
                if label.hasPrefix("ip") {
                    // Security reports iPAddress names as text or raw bytes.
                    if let ip = (value as? Data).flatMap(ipString) ?? (value as? String).map(normalizedHost) {
                        display.ipAddresses.append(ip)
                    }
                    continue
                }
                let text = (value as? String) ?? (value as? URL)?.absoluteString
                guard let text else { continue }
                if label.contains("uri") {
                    display.applicationUri = display.applicationUri ?? text
                } else if label.contains("dns") {
                    display.dnsNames.append(text)
                }
            }
            display.issuer = distinguishedName(propertyEntries(values[kSecOIDX509V1IssuerName as String]))
            display.isCertificateAuthority = propertyEntries(values[kSecOIDBasicConstraints as String]).contains { entry in
                let label = (entry[kSecPropertyKeyLabel as String] as? String ?? "").lowercased()
                let value = "\(entry[kSecPropertyKeyValue as String] ?? "")".lowercased()
                return label.contains("authority") && (value == "yes" || value == "1" || value == "true")
            }
        }
        display.ignoresTimeValidity = ignoresTimeValidity(der)
        return display
    }

    private static func propertyEntries(_ property: Any?) -> [[String: Any]] {
        (property as? [String: Any])?[kSecPropertyKeyValue as String] as? [[String: Any]] ?? []
    }

    /// "CN=…, O=…" from the issuer entries (labels are attribute OIDs).
    private static func distinguishedName(_ entries: [[String: Any]]) -> String {
        let names = ["2.5.4.3": "CN", "2.5.4.11": "OU", "2.5.4.10": "O", "2.5.4.7": "L", "2.5.4.6": "C"]
        let parts = entries.compactMap { entry -> String? in
            guard let label = entry[kSecPropertyKeyLabel as String] as? String,
                  let value = entry[kSecPropertyKeyValue as String] as? String else { return nil }
            return "\(names[label] ?? label)=\(value)"
        }
        return parts.joined(separator: ", ")
    }
}
