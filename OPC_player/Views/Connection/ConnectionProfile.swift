//
//  ConnectionProfile.swift
//  OPC_player
//
//  Remembered connection settings per server (the connection dialog's
//  "Recent Servers"), URL validation and the classification of connect
//  failures shown inline in the dialog.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import CryptoKit

// Connection profile

/// Settings of a server the user connected to: endpoint (security mode and
/// policy), authentication type, user name and timeouts. The password is
/// never part of the profile; it lives in the Keychain, and only when the
/// user asked for it.
nonisolated struct ConnectionProfile: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var url: String
    /// Name the user gave the entry (Rename); nil shows the server name.
    var customName: String?
    /// ApplicationName the server reported on the last connect.
    var serverName: String?
    var lastConnected: Date
    /// `OPCUAEndpoint.SecurityMode` raw value; nil for entries from 1.x.
    var securityModeRaw: Int?
    var securityPolicyUri: String?
    /// `OPCUAClientConfiguration.AuthenticationType` raw value.
    var authTypeRaw: Int?
    var username: String?
    /// The user ticked "Remember password in Keychain".
    var rememberPassword: Bool
    var connectTimeout: UInt32?
    var sessionTimeout: UInt32?
    /// "Read only (live plant)": Write, Call, node management and history
    /// updates are blocked for this server (`MainViewModel.isReadOnly`).
    var readOnly: Bool
    /// Reverse connect: the port this Mac listens on; nil for a normal
    /// connection where the client dials the server.
    var reversePort: UInt16?
    /// Reverse connect: ApplicationUri of the server that may connect.
    var reverseServerUri: String?
    /// Reverse connect: how long to wait for the server, in seconds.
    var reverseTimeout: Int?

    @MainActor
    init(id: UUID = UUID(), url: String, customName: String? = nil, serverName: String? = nil,
         lastConnected: Date = Date(), securityMode: OPCUAEndpoint.SecurityMode? = nil,
         securityPolicyUri: String? = nil, authType: OPCUAClientConfiguration.AuthenticationType? = nil,
         username: String? = nil, rememberPassword: Bool = false,
         connectTimeout: UInt32? = nil, sessionTimeout: UInt32? = nil, readOnly: Bool = false,
         reversePort: UInt16? = nil, reverseServerUri: String? = nil, reverseTimeout: Int? = nil) {
        self.id = id
        self.url = url
        self.customName = customName
        self.serverName = serverName
        self.lastConnected = lastConnected
        self.securityModeRaw = securityMode?.rawValue
        self.securityPolicyUri = securityPolicyUri
        self.authTypeRaw = authType?.rawValue
        self.username = username
        self.rememberPassword = rememberPassword
        self.connectTimeout = connectTimeout
        self.sessionTimeout = sessionTimeout
        self.readOnly = readOnly
        self.reversePort = reversePort
        self.reverseServerUri = reverseServerUri
        self.reverseTimeout = reverseTimeout
    }

    private enum CodingKeys: String, CodingKey {
        case id, url, customName, serverName, lastConnected, securityModeRaw, securityPolicyUri
        case authTypeRaw, username, rememberPassword, connectTimeout, sessionTimeout
        case readOnly, reversePort, reverseServerUri, reverseTimeout
    }

    /// Tolerant decoding: entries of the 1.x "Recent Servers" list only carry
    /// url, lastConnected and serverName.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        url = try c.decode(String.self, forKey: .url)
        customName = try c.decodeIfPresent(String.self, forKey: .customName)
        serverName = try c.decodeIfPresent(String.self, forKey: .serverName)
        lastConnected = try c.decodeIfPresent(Date.self, forKey: .lastConnected) ?? .distantPast
        securityModeRaw = try c.decodeIfPresent(Int.self, forKey: .securityModeRaw)
        securityPolicyUri = try c.decodeIfPresent(String.self, forKey: .securityPolicyUri)
        authTypeRaw = try c.decodeIfPresent(Int.self, forKey: .authTypeRaw)
        username = try c.decodeIfPresent(String.self, forKey: .username)
        rememberPassword = try c.decodeIfPresent(Bool.self, forKey: .rememberPassword) ?? false
        connectTimeout = try c.decodeIfPresent(UInt32.self, forKey: .connectTimeout)
        sessionTimeout = try c.decodeIfPresent(UInt32.self, forKey: .sessionTimeout)
        readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        reversePort = try c.decodeIfPresent(UInt16.self, forKey: .reversePort).flatMap { $0 == 0 ? nil : $0 }
        reverseServerUri = try c.decodeIfPresent(String.self, forKey: .reverseServerUri)
        // A value the dialog can't offer is dropped (it falls back to its default).
        reverseTimeout = (try? c.decodeIfPresent(Int.self, forKey: .reverseTimeout)).flatMap { $0 > 0 ? $0 : nil }
    }

    /// Saved as a reverse connection (the server dials in).
    var isReverse: Bool { reversePort != nil }

    @MainActor var securityMode: OPCUAEndpoint.SecurityMode? {
        securityModeRaw.flatMap(OPCUAEndpoint.SecurityMode.init(rawValue:))
    }

    @MainActor var authType: OPCUAClientConfiguration.AuthenticationType? {
        authTypeRaw.flatMap(OPCUAClientConfiguration.AuthenticationType.init(rawValue:))
    }

    /// Key that identifies the server independent of spelling.
    var key: String { Self.normalizedURL(url) }

    /// "host:port" of the URL (the URL itself if it doesn't parse).
    var hostLabel: String {
        guard let parts = Self.parts(of: url) else { return url }
        return "\(parts.host):\(parts.port)"
    }

    var displayName: String {
        if let customName, !customName.isEmpty { return customName }
        if let serverName, !serverName.isEmpty { return serverName }
        return hostLabel
    }

    /// Age of the last connect on the recent server cards, in whole words
    /// ("5 minutes ago", "yesterday"): abbreviated units would show German
    /// "Sek." and "Min." next to the "s" used elsewhere. Below a minute it
    /// reads "this minute", so a card only needs a refresh once a minute.
    func lastConnectedLabel(locale: Locale) -> String {
        var style = Date.RelativeFormatStyle(allowedFields: [.year, .month, .week, .day, .hour, .minute],
                                             presentation: .named, unitsStyle: .wide)
        style.locale = locale
        return lastConnected.formatted(style)
    }

    // URL normalization

    /// Comparable form of an endpoint URL: scheme and host lowercased, the
    /// default port 4840 made explicit and trailing slashes removed. Used as
    /// the key of profiles and Keychain passwords, so "opc.tcp://PLC1:4840/"
    /// and "opc.tcp://plc1" find the same entry.
    static func normalizedURL(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeEnd = trimmed.range(of: "://"),
              let components = URLComponents(string: "http://" + trimmed[schemeEnd.upperBound...]),
              let host = components.percentEncodedHost, !host.isEmpty
        else { return trimmed.lowercased() }
        let scheme = trimmed[..<schemeEnd.lowerBound].lowercased()
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        return "\(scheme)://\(host.lowercased()):\(components.port ?? 4840)\(path)"
    }

    /// Host (IPv6 in brackets) and port of an opc.tcp URL.
    static func parts(of url: String) -> (host: String, port: Int)? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeEnd = trimmed.range(of: "://"),
              let components = URLComponents(string: "http://" + trimmed[schemeEnd.upperBound...]),
              let host = components.host, !host.isEmpty
        else { return nil }
        return (host, components.port ?? 4840)
    }

    /// Keychain account of a remembered certificate or key file.
    static func certificateAccount(_ kind: CertificateFileKind, url: String) -> String {
        "\(kind.rawValue):\(normalizedURL(url))"
    }

    /// Account the 1.x dialog used (raw URL), read as a fallback.
    static func legacyCertificateAccount(_ kind: CertificateFileKind, url: String) -> String {
        "\(kind.rawValue):\(url)"
    }

    enum CertificateFileKind: String, Sendable {
        case certificate = "client.cert"
        case privateKey = "client.key"
    }
}

// Profile list

/// The list behind the dialog's "Recent Servers" (newest first). Stored as
/// JSON under `NavigationState.recentServersKey`, so File › Open Recent ›
/// Clear Menu clears it together with the menu's URL list.
nonisolated enum ConnectionProfileStore {
    static let maximumCount = 10

    static func decode(_ data: Data) -> [ConnectionProfile] {
        guard !data.isEmpty, let list = try? JSONDecoder().decode([ConnectionProfile].self, from: data) else { return [] }
        return list
    }

    static func encode(_ profiles: [ConnectionProfile]) -> Data {
        (try? JSONEncoder().encode(profiles)) ?? Data()
    }

    static func load(from defaults: UserDefaults = .standard) -> [ConnectionProfile] {
        decode(defaults.data(forKey: NavigationState.recentServersKey) ?? Data())
    }

    static func save(_ profiles: [ConnectionProfile], to defaults: UserDefaults = .standard) {
        defaults.set(encode(profiles), forKey: NavigationState.recentServersKey)
    }

    /// The profile to use for `url`: the given one if it belongs to that
    /// server, else the most recent profile of the server.
    static func profile(for url: String, preferring id: UUID? = nil, in list: [ConnectionProfile]) -> ConnectionProfile? {
        let key = ConnectionProfile.normalizedURL(url)
        if let id, let match = list.first(where: { $0.id == id && $0.key == key }) { return match }
        return list.filter { $0.key == key }.max { $0.lastConnected < $1.lastConnected }
    }

    /// A saved profile of `url` has Read only set, and it is not the one
    /// loaded in the dialog (`loaded`). Connecting by typing the URL then
    /// keeps the server read only, so the flag can't be lost by accident.
    static func keepsSavedReadOnly(for url: String, loaded id: UUID?, in list: [ConnectionProfile]) -> Bool {
        guard let saved = profile(for: url, preferring: id, in: list) else { return false }
        return saved.readOnly && saved.id != id
    }

    /// Stores the settings of a successful connect at the top of the list.
    /// The entry the user picked (`replacing`) is updated when it belongs to
    /// the same server and is of the same kind (direct or reverse), otherwise
    /// the server's existing entry of that kind: a reverse connect is keyed
    /// by the URL the server reports and must not take over a direct profile,
    /// not even the one loaded before switching the connection type. A custom
    /// name is kept. The list is capped at `maximumCount`.
    static func recording(_ profile: ConnectionProfile, replacing id: UUID?, in list: [ConnectionProfile]) -> [ConnectionProfile] {
        var list = list
        var entry = profile
        let index = id.flatMap { id in
            list.firstIndex { $0.id == id && $0.key == profile.key && $0.isReverse == profile.isReverse }
        } ?? list.firstIndex { $0.key == profile.key && $0.isReverse == profile.isReverse }
        if let index {
            entry.id = list[index].id
            entry.customName = list[index].customName
            list.remove(at: index)
        }
        list.insert(entry, at: 0)
        return Array(list.prefix(maximumCount))
    }

    /// Same id for the same server on every call, so list identity holds
    /// for entries that exist only in File › Open Recent.
    static func stableID(for key: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data(key.utf8)))
        return UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                           digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
    }

    static func removing(_ id: UUID, from list: [ConnectionProfile]) -> [ConnectionProfile] {
        list.filter { $0.id != id }
    }

    static func renaming(_ id: UUID, to name: String, in list: [ConnectionProfile]) -> [ConnectionProfile] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return list.map { profile in
            guard profile.id == id else { return profile }
            var renamed = profile
            renamed.customName = trimmed.isEmpty ? nil : trimmed
            return renamed
        }
    }

    /// A copy right after the original, e.g. for a second user on the same
    /// server. Over the limit the oldest entry is dropped.
    static func duplicating(_ id: UUID, in list: [ConnectionProfile]) -> [ConnectionProfile] {
        guard let index = list.firstIndex(where: { $0.id == id }) else { return list }
        var copy = list[index]
        copy.id = UUID()
        copy.customName = String(localized: "\(list[index].displayName) (Copy)")
        var result = list
        result.insert(copy, at: index + 1)
        return Array(result.prefix(maximumCount))
    }

    /// Profiles plus URLs that only File › Open Recent knows (connects made
    /// before 2.0 or outside the dialog), so both lists show the same servers.
    @MainActor
    static func merged(_ profiles: [ConnectionProfile], withRecentURLs urls: [String]) -> [ConnectionProfile] {
        var result = profiles
        var keys = Set(profiles.map(\.key))
        for url in urls {
            let key = ConnectionProfile.normalizedURL(url)
            guard keys.insert(key).inserted else { continue }
            result.append(ConnectionProfile(id: stableID(for: key), url: url, lastConnected: .distantPast))
        }
        return Array(result.prefix(maximumCount))
    }
}

// URL validation

/// Validation of the URL typed into the connection dialog. It uses the same
/// rules as `OPCUAService.validateEndpointUrl` (so IPv6 literals such as
/// `[fe80::1%en0]` and host names with "_" pass) plus the transport the
/// client supports.
enum ConnectionURLValidator {
    /// nil when the URL can be used, else a message for the user.
    static func problem(in url: String) -> String? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return String(localized: "Server URL cannot be empty") }
        if let schemeEnd = trimmed.range(of: "://") {
            let authority = trimmed[schemeEnd.upperBound...].prefix { $0 != "/" }
            if !authority.hasPrefix("["), authority.filter({ $0 == ":" }).count > 1 {
                return String(localized: "Put IPv6 addresses in brackets, e.g. opc.tcp://[fe80::1]:4840")
            }
        }
        do {
            try OPCUAService.validateEndpointUrl(trimmed)
        } catch let error as OPCUAError {
            if case .connectionFailed(let message) = error { return message }
            return error.localizedDescription
        } catch {
            return error.localizedDescription
        }
        guard trimmed.lowercased().hasPrefix("opc.tcp://") else {
            return String(localized: "Only opc.tcp:// endpoints are supported")
        }
        return nil
    }
}

// Connect failures

/// Why a step of the connection dialog failed, with advice that fits the
/// status code and the step to repeat.
nonisolated struct ConnectionFailure: Error, Equatable, Sendable {
    enum Stage: Sendable, Equatable {
        /// GetEndpoints: Retry discovers again.
        case discovery
        /// Secure channel / session / login: Retry connects again.
        case connect
        /// Server certificate missing, rejected or not trusted.
        case certificate
        /// The server offers only weaker security than the mode saved for
        /// it: Retry discovers again, an endpoint chosen by hand asks first.
        case weakerSecurity
    }

    let stage: Stage
    /// Explained cause ("BadUserAccessDenied (0x801F0000): …").
    let message: String
    /// OPC UA status: the one the service reported for the connect
    /// (`OPCUAService.lastConnectStatus`), else one found in the message
    /// (discovery errors carry it only as text).
    let status: UInt32?
    /// Local Network privacy hint for hosts on the local network.
    var localNetworkHint: String?
    /// The stack's log of the failed connect (`lastConnectDiagnostics`),
    /// shown on request below the cause.
    var diagnostics: String?
    /// The server certificate was issued by a certificate authority this
    /// Mac does not trust (`ConnectionTrust.missingAuthorityHint`).
    var authorityHint: String?

    init(stage: Stage, message: String, status: UInt32? = nil, url: String? = nil, diagnostics: String? = nil) {
        self.stage = stage
        self.message = message
        self.status = status ?? Self.statusCode(in: message)
        let trimmed = diagnostics?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.diagnostics = trimmed.isEmpty ? nil : trimmed
        if let url, ConnectionViewModel.isLocalNetworkHost(in: url) {
            localNetworkHint = String(localized: "If macOS blocked access to the local network: allow iOPCPlayer in System Settings › Privacy & Security › Local Network.")
        }
    }

    /// First "0x8…" status code in a message from the service layer.
    static func statusCode(in text: String) -> UInt32? {
        guard let range = text.range(of: #"0x[0-9A-Fa-f]{8}"#, options: .regularExpression) else { return nil }
        return UInt32(text[range].dropFirst(2), radix: 16)
    }

    var title: String {
        switch stage {
        case .discovery: return String(localized: "Endpoint discovery failed")
        case .connect: return String(localized: "Connection failed")
        case .certificate: return String(localized: "Certificate check failed")
        case .weakerSecurity: return String(localized: "Weaker security than saved")
        }
    }

    /// What to check, by status code; the generic text depends on the step.
    var advice: String {
        switch (status ?? 0) & 0xFFFF_0000 {
        case 0x801F_0000, 0x8020_0000, 0x8021_0000, 0x8057_0000:
            return String(localized: "The server rejected the login. Check the user name and password (or the user certificate) and whether this user may log in.")
        case 0x801A_0000, 0x8013_0000:
            // Both codes occur in either direction: the server rejecting our
            // certificate (first connect to a secured PLC) or this app
            // rejecting a server certificate that changed after it was trusted.
            return String(localized: "A certificate was not accepted. Usually the server does not trust the iOPCPlayer certificate yet: ask the server administrator to move it from the server's rejected list to its trusted list (Connection › Certificates exports it), then retry. Otherwise the server certificate may have changed since you trusted it; discover the endpoints again to check.")
        case 0x810D_0000:
            // BadCertificateChainIncomplete: the leaf alone is pinned, but
            // open62541 needs the issuing authority to build the chain.
            return String(localized: "The server certificate was issued by a certificate authority that this Mac does not know, and the server did not send that authority's certificate. Import the CA certificate under Connection › Certificates, then connect again.")
        case 0x8012_0000, 0x8014_0000, 0x8016_0000, 0x8017_0000, 0x8018_0000,
             0x801B_0000, 0x801D_0000, 0x801E_0000, 0x8059_0000:
            return String(localized: "A certificate check failed. A certificate may be expired, revoked or issued for another host; see Connection › Certificates.")
        case 0x8054_0000, 0x8055_0000, 0x80E6_0000:
            return String(localized: "The server does not accept this security mode or policy. Discover the endpoints and choose another one.")
        case 0x8056_0000, 0x807D_0000, 0x80B7_0000:
            return String(localized: "The server has no free session or connection. Close other clients or try again later.")
        case 0x800A_0000, 0x8005_0000, 0x80AC_0000, 0x80AD_0000, 0x80AE_0000, 0x808A_0000,
             0x8086_0000, 0x800D_0000, 0x8083_0000:
            return String(localized: "The server could not be reached or refused the connection. Check the URL, the port, that the server is running and the network (firewall, VPN).")
        default:
            switch stage {
            case .discovery: return String(localized: "Check the URL and that the server is running.")
            case .connect: return String(localized: "Check the endpoint and the login, then try again.")
            case .certificate: return String(localized: "The server certificate could not be verified.")
            case .weakerSecurity:
                return String(localized: "Check with the server's operator whether its security settings were changed. To connect anyway, select one of the endpoints below and confirm the warning.")
            }
        }
    }

    /// Message, advice and hints as one text (inline and for VoiceOver).
    var fullDescription: String {
        [message, advice, authorityHint, localNetworkHint].compactMap { $0 }.joined(separator: "\n")
    }
}

// Server certificate trust list

nonisolated enum ConnectionTrust {
    /// What the dialog does with the certificate a server presents.
    enum Decision: Equatable {
        /// Pinned (or issued by a trusted CA) and usable: connect.
        case trusted
        /// The server presented another certificate before; warn first.
        case changed(previous: Data)
        /// Unknown certificate, or one outside its validity period: ask
        /// (trust on first use); the prompt explains invalid dates.
        case untrusted
    }

    static func decision(forServer url: String, presented der: Data, now: Date = Date()) -> Decision {
        if let previous = CertificateTrustStore.previouslyTrustedCertificate(forServer: url, presented: der) {
            return .changed(previous: previous.der)
        }
        // The C++ verifier rejects a certificate outside its validity period
        // without an override, also one pinned with a time override by a 2.0
        // beta: the prompt explains it instead of a connect that fails.
        guard CertificateTrustStore.timeValidity(of: der, now: now).isValid else { return .untrusted }
        return CertificateTrustStore.isTrusted(der, now: now) ? .trusted : .untrusted
    }

    /// `decision` off the main thread: checking the chain against a trusted
    /// certificate authority may block for a moment, and the connection
    /// dialog stays responsive meanwhile.
    static func decisionInBackground(forServer url: String, presented der: Data) async -> Decision {
        await Task.detached(priority: .userInitiated) {
            decision(forServer: url, presented: der)
        }.value
    }

    /// Endpoints older than this are discovered again before a secure connect,
    /// so a certificate the server renewed during a long session is seen.
    static let endpointFreshness: TimeInterval = 120

    /// True when the server certificate must be fetched again before a secure
    /// connect: the user did not just confirm one, and the endpoint in hand
    /// was not discovered moments ago (e.g. it was taken over from a session
    /// that has been running for days).
    @MainActor
    static func needsFreshServerCertificate(securityMode: OPCUAEndpoint.SecurityMode, confirmedCertificate: Data?,
                                            endpointsFetchedAt: Date?, now: Date = Date()) -> Bool {
        guard securityMode != .none, securityMode != .invalid, confirmedCertificate == nil else { return false }
        guard let endpointsFetchedAt else { return true }
        let age = now.timeIntervalSince(endpointsFetchedAt)
        return age < 0 || age > endpointFreshness
    }

    /// A failed secure connect whose status may mean that the server
    /// certificate changed: the dialog then checks the certificate again.
    static func mayBeChangedServerCertificate(_ status: UInt32?) -> Bool {
        switch (status ?? 0) & 0xFFFF_0000 {
        case 0x801A_0000, 0x8013_0000, 0x8012_0000, 0x8014_0000: return true
        default: return false
        }
    }

    /// The reconnect of a connection with `mode` failed with `status`: the
    /// server may present a certificate the session's trust list lacks
    /// (renewed meanwhile), so the certificate it presents now is checked
    /// instead of retrying the same way.
    static func checksRenewedCertificate(mode: OPCUAEndpoint.SecurityMode, status: UInt32?) -> Bool {
        mode != .none && mode != .invalid && mayBeChangedServerCertificate(status)
    }

    /// "Retry Now" while the automatic reconnect of a directly dialled
    /// secure connection stopped on a certificate check would fail again:
    /// the connection dialog opens instead and asks about the certificate
    /// the server presents now.
    static func retryOpensConnectionDialog(reconnectStopped: Bool, reverse: Bool,
                                           mode: OPCUAEndpoint.SecurityMode, reconnectError: String?) -> Bool {
        guard reconnectStopped, !reverse, let reconnectError else { return false }
        return checksRenewedCertificate(mode: mode, status: ConnectionFailure.statusCode(in: reconnectError))
    }

    /// The connect retries the waiting reconnect, but with a server
    /// certificate the user just confirmed that the session's trust list
    /// does not hold: that reconnect would fail again, so the session is
    /// reconnected with a new trust list instead.
    static func renewsTrust(retriesReconnect: Bool, resolvedCertificate: Data?,
                            trustListAdmits: (Data) -> Bool) -> Bool {
        guard retriesReconnect, let resolvedCertificate else { return false }
        return !trustListAdmits(resolvedCertificate)
    }

    /// A failed secure connect whose status may come from a server
    /// certificate whose issuing authority is unknown here.
    static func mayBeMissingAuthority(_ status: UInt32?) -> Bool {
        switch (status ?? 0) & 0xFFFF_0000 {
        case 0x801A_0000, 0x8013_0000, 0x8012_0000: return true
        default: return false
        }
    }

    /// How to fix a connect that fails on a certificate issued by an
    /// authority this Mac does not trust: open62541 needs the CA certificate
    /// to build the chain, pinning the server certificate alone is not
    /// enough. nil for self-signed certificates and those whose authority is
    /// already trusted.
    static func missingAuthorityHint(for der: Data) -> String? {
        let info = CertificateTrustStore.info(for: der)
        guard !info.isSelfSigned, !CertificateTrustStore.isIssuedByTrustedAuthority(der) else { return nil }
        return missingAuthorityText(issuer: info.issuer)
    }

    static func missingAuthorityText(issuer: String) -> String {
        let name = issuer.isEmpty ? String(localized: "a certificate authority") : issuer
        return String(localized: "The server certificate was issued by \(name). Unless the server sends that authority's certificate along, trusting the server certificate alone is not enough (BadCertificateChainIncomplete). Import the CA certificate under Connection › Certificates, then connect again.")
    }

    /// The live session's trust list already admits `der`, so reusing the
    /// session (Reconnect) checks the channel against the same certificate.
    static func trustList(_ paths: [String], admits der: Data) -> Bool {
        let name = "\(CertificateTrustStore.thumbprint(der)).der"
        return paths.contains { URL(fileURLWithPath: $0).lastPathComponent == name }
    }

    /// Why a certificate outside its validity period can't be used, and what
    /// helps. The C++ verifier rejects such certificates without an
    /// override, so trusting one anyway would only pin a certificate that
    /// still fails. nil for a valid certificate.
    static func timeInvalidExplanation(_ validity: CertificateTimeValidity) -> String? {
        switch validity {
        case .valid:
            return nil
        case .expired(let date):
            return String(localized: "The certificate expired on \(date.formatted(date: .abbreviated, time: .shortened)). Secure connections never accept a certificate outside its validity period. Ask the operator to renew the server certificate, or check the clocks of the server and this Mac.")
        case .notYetValid(let date):
            return String(localized: "The certificate is only valid from \(date.formatted(date: .abbreviated, time: .shortened)). Secure connections never accept a certificate outside its validity period. The clock of the server or of this Mac is probably wrong: check both clocks.")
        }
    }

    /// Trust list for a secure reverse connect: the server's certificate is
    /// not known before it dials in, so every trusted certificate is passed
    /// on (the dialog requires the expected server URI for this case). Empty
    /// when nothing is trusted yet; the caller must not connect then, since
    /// an empty list would accept any certificate.
    static func reverseTrustListPaths() -> [String] {
        CertificateTrustStore.trustedCertPaths()
    }

    /// Trust list for a connect to a server that presented `der`: only that
    /// pinned certificate plus trusted CA certificates. Handing every pinned
    /// certificate over would let a server present the certificate of
    /// another trusted server and still pass the channel check.
    static func trustListPaths(presenting der: Data) -> [String] {
        let pinned = CertificateTrustStore.trustedDir
            .appendingPathComponent("\(CertificateTrustStore.thumbprint(der)).der").path
        var paths: [String] = []
        if CertificateTrustStore.isPinned(der) { paths.append(pinned) }
        for path in CertificateTrustStore.trustedCertPaths() where path != pinned {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  CertificateTrustStore.info(for: data).isCertificateAuthority else { continue }
            paths.append(path)
        }
        return paths
    }
}
