//
//  KeychainService.swift
//  OPC_player
//
//  Keychain-backed storage for OPC UA server credentials and client
//  certificate files (security-scoped bookmarks). Replaces the legacy plaintext storage in
//  connection_history. Server-certificate trust lives in CertificateTrustStore
//  (file based, the list open62541 verifies against), not here.
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Security
import Synchronization
import os

/// Stateless wrapper around SecItem*. Every method is `nonisolated` and
/// synchronous: SecItem calls are thread-safe but may block (keychain I/O,
/// unlock prompts), so UI code should call them from a detached task.
@MainActor
final class KeychainService {
    /// Under the test host the shared instance uses the tests' namespace, so
    /// code that reaches it never reads or changes the user's real items.
    nonisolated static let shared = KeychainService(
        servicePrefix: AppLauncher.isHostingTests ? testHostServicePrefix : defaultServicePrefix)

    /// Namespace of the app's own items.
    nonisolated static let defaultServicePrefix = "com.LucasAapps.iOPCPlayer"
    nonisolated static let testHostServicePrefix = "com.LucasAapps.iOPCPlayerTests.shared"

    /// `servicePrefix`: namespace of every item this instance reads or
    /// writes. Tests pass their own, so they never see or change the
    /// user's saved passwords and certificate paths.
    nonisolated init(servicePrefix: String = KeychainService.defaultServicePrefix) {
        self.servicePrefix = servicePrefix
        service = servicePrefix
        legacyTrustService = servicePrefix + ".trustlist"
        certPathService = servicePrefix + ".certpaths"
        // The one-time cleanup concerns the app's own items only.
        if servicePrefix == Self.defaultServicePrefix { removeLegacyTrustItems() }
    }

    private let servicePrefix: String
    private let service: String
    /// Service of the per-URL thumbprint pinning of 1.x, superseded by
    /// CertificateTrustStore; its items are removed once.
    private let legacyTrustService: String
    private let certPathService: String
    private let logger = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "keychain")

    // nonisolated: thrown from the nonisolated methods below.
    nonisolated enum KeychainError: Error, LocalizedError {
        case unhandledStatus(OSStatus)
        case invalidData

        var errorDescription: String? {
            switch self {
            case .unhandledStatus(let status):
                return String(localized: "Keychain operation failed: status \(status)")
            case .invalidData:
                return String(localized: "Keychain returned data that could not be decoded")
            }
        }
    }

    // Note on protection: these items are created without
    // kSecUseDataProtectionKeychain, so on macOS they live in the file-based
    // (login) keychain. That keychain ignores kSecAttrAccessible; protection
    // comes from the login keychain's lock state and the item's default access
    // control (this app only). File-based items never sync via iCloud Keychain.
    // kSecAttrAccessible is still set on add so the intent carries over should
    // the items ever move to the data-protection keychain.

    // Server passwords (kSecClassInternetPassword)

    /// Store the password for a (serverURL, username) pair in the Keychain.
    nonisolated func savePassword(_ password: String, for serverURL: String, username: String) throws {
        guard let data = password.data(using: .utf8) else { throw KeychainError.invalidData }

        let query = scoped([
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: serverURL,
            kSecAttrAccount as String: username,
            kSecAttrProtocol as String: kSecAttrProtocolHTTPS
        ])
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: "iOPCPlayer: \(username)@\(serverURL)"
        ]

        do {
            try upsert(query: query, attributes: attributes)
        } catch {
            logger.error("savePassword failed: \(String(describing: error), privacy: .public)")
            throw error
        }
        // Redact the server URL (host inventory is mild PII) — let os.Logger
        // apply its default private redaction instead of forcing it public.
        logger.info("Password saved for \(serverURL, privacy: .private)")
    }

    /// Look up the password for a (serverURL, username) pair.
    nonisolated func loadPassword(for serverURL: String, username: String) throws -> String? {
        let query = scoped([
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: serverURL,
            kSecAttrAccount as String: username,
            kSecAttrProtocol as String: kSecAttrProtocolHTTPS,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ])

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecItemNotFound:
            return nil
        case errSecSuccess:
            guard let data = result as? Data,
                  let pwd = String(data: data, encoding: .utf8) else {
                throw KeychainError.invalidData
            }
            return pwd
        default:
            throw KeychainError.unhandledStatus(status)
        }
    }

    nonisolated func deletePassword(for serverURL: String, username: String) throws {
        let query = scoped([
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: serverURL,
            kSecAttrAccount as String: username
        ])
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.unhandledStatus(status)
        }
    }

    /// Password items carry no service attribute; another prefix keeps its
    /// items apart through the security domain. The app's queries stay as
    /// they always were.
    nonisolated private func scoped(_ query: [String: Any]) -> [String: Any] {
        guard servicePrefix != Self.defaultServicePrefix else { return query }
        var scoped = query
        scoped[kSecAttrSecurityDomain as String] = servicePrefix
        return scoped
    }

    // Client certificate paths

    /// Marks a stored value as a base64 security-scoped bookmark.
    nonisolated private static let bookmarkPrefix = "bookmark:"
    /// Files whose security scope this process already entered (once each;
    /// the access lasts until the app quits, open62541 reads the files at
    /// every connect).
    nonisolated private static let accessedFiles = Mutex<Set<String>>([])

    /// Remembers a user-chosen certificate or key file for `account`. Stored
    /// as a security-scoped bookmark: in the sandbox a plain path outside the
    /// container can't be opened after a relaunch. Falls back to the plain
    /// path when no bookmark can be made (file gone, no access). The own
    /// client certificate lives in CertificateTrustStore and needs no entry.
    nonisolated func saveCertificatePath(_ path: String, for account: String) throws {
        let url = URL(fileURLWithPath: path)
        if let bookmark = try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                includingResourceValuesForKeys: nil, relativeTo: nil) {
            try saveGenericString(Self.bookmarkPrefix + bookmark.base64EncodedString(),
                                  service: certPathService, account: account)
        } else {
            try saveGenericString(path, service: certPathService, account: account)
        }
    }

    /// Path of the remembered file with read access granted for this
    /// process (bookmark resolved and its scope entered). Nil when nothing is
    /// stored or the file can no longer be found.
    nonisolated func loadCertificatePath(for account: String) throws -> String? {
        guard let stored = try loadGenericString(service: certPathService, account: account) else { return nil }
        guard stored.hasPrefix(Self.bookmarkPrefix) else { return stored }
        guard let data = Data(base64Encoded: String(stored.dropFirst(Self.bookmarkPrefix.count))) else {
            throw KeychainError.invalidData
        }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                                 relativeTo: nil, bookmarkDataIsStale: &isStale) else {
            logger.info("Remembered certificate file not found for \(account, privacy: .private)")
            return nil
        }
        let path = url.path(percentEncoded: false)
        let entered = Self.accessedFiles.withLock { files in
            guard !files.contains(path) else { return true }
            guard url.startAccessingSecurityScopedResource() else { return false }
            files.insert(path)
            return true
        }
        if !entered { logger.info("No security scope for \(path, privacy: .private)") }
        // Moved or renamed: refresh the bookmark while access is granted.
        if isStale { try? saveCertificatePath(path, for: account) }
        return path
    }

    nonisolated func deleteCertificatePath(for account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: certPathService,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.unhandledStatus(status)
        }
    }

    // Legacy trust items

    /// Removes the orphaned thumbprint items of the old Keychain trust API
    /// (once; a second model next to CertificateTrustStore gave diverging answers).
    nonisolated private func removeLegacyTrustItems() {
        let flag = "keychain.legacyTrustItemsRemoved"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyTrustService
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            UserDefaults.standard.set(true, forKey: flag)
        }
    }

    // Generic helpers

    nonisolated private func saveGenericString(_ value: String, service: String, account: String) throws {
        guard let data = value.data(using: .utf8) else { throw KeychainError.invalidData }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        try upsert(query: query, attributes: [kSecValueData as String: data])
    }

    /// Update the item matching `query` in place; add it if it doesn't exist.
    /// Unlike delete-then-add there is no window in which the item is missing,
    /// and the existing item's access control is preserved.
    nonisolated private func upsert(query: [String: Any], attributes: [String: Any]) throws {
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery.merge(attributes) { _, new in new }
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(addQuery as CFDictionary, nil)
            // Lost a race against a concurrent add: update the winner instead.
            if status == errSecDuplicateItem {
                status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            }
        }
        guard status == errSecSuccess else {
            throw KeychainError.unhandledStatus(status)
        }
    }

    nonisolated private func loadGenericString(service: String, account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecItemNotFound: return nil
        case errSecSuccess:
            guard let data = result as? Data, let str = String(data: data, encoding: .utf8) else {
                throw KeychainError.invalidData
            }
            return str
        default: throw KeychainError.unhandledStatus(status)
        }
    }
}
