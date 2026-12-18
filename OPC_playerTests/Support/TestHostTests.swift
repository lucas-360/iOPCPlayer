//
//  TestHostTests.swift
//  OPC_playerTests
//
//  The test host is the empty app (no main window, pool or app delegate),
//  the shared stores point at test locations and the user-state watch runs.
//  Author: Lucas Abdulwahed
//

import Testing
import AppKit
@testable import OPC_player

@MainActor
@Suite("Test host")
struct TestHostTests {

    @Test func hostIsTheEmptyApp() {
        #expect(AppLauncher.isHostingTests)
        let mainWindows = NSApp.windows.filter {
            $0.identifier?.rawValue.hasPrefix(OPC_playerApp.mainWindowID) == true
        }
        #expect(mainWindows.isEmpty, "The full app's main window must not open next to the tests")
    }

    @Test func userStateWatchIsArmed() {
        #expect(UserStateWatch.isWatching)
    }

    @Test func settingsFallback_isASuiteOfThisProcess_notTheUsersSettings() throws {
        let domain = try #require(Bundle.main.bundleIdentifier)
        #expect(AppSettings.defaults !== UserDefaults.standard)
        #expect(!AppSettings.recordHistoryByDefault, "Code outside a test's own suite never records")

        // A write outside any `withDefaults` scope lands in the host suite.
        let key = "OPC_playerTests.fallback.\(UUID().uuidString)"
        AppSettings.defaults.set(true, forKey: key)
        defer { AppSettings.defaults.removeObject(forKey: key) }
        #expect(UserDefaults(suiteName: AppSettings.testHostSuiteName)?.bool(forKey: key) == true)
        #expect(UserDefaults.standard.persistentDomain(forName: domain)?[key] == nil)
    }

    /// The app's unscoped queries would see every item; the shared instance
    /// under the test host only sees its own namespace, so it can neither
    /// read nor delete the user's saved passwords.
    @Test func sharedKeychain_usesTheTestNamespace() throws {
        #expect(KeychainService.testHostServicePrefix != KeychainService.defaultServicePrefix)
        let server = "opc.tcp://test-host-check.invalid:4840"
        let user = "check-\(UUID().uuidString)"
        let other = KeychainService(servicePrefix: "com.LucasAapps.iOPCPlayerTests.\(UUID().uuidString)")
        try other.savePassword("other", for: server, username: user)
        defer { try? other.deletePassword(for: server, username: user) }
        #expect(try KeychainService.shared.loadPassword(for: server, username: user) == nil)

        try KeychainService.shared.savePassword("secret", for: server, username: user)
        defer { try? KeychainService.shared.deletePassword(for: server, username: user) }
        #expect(try KeychainService.shared.loadPassword(for: server, username: user) == "secret")
        #expect(try other.loadPassword(for: server, username: user) == "other")
    }

    @Test func certificateStoreAndAutosave_liveInTheRunsTemporaryFolder() {
        let root = TestPaths.root.path(percentEncoded: false)
        #expect(CertificateTrustStore.pkiDir.path(percentEncoded: false).hasPrefix(root))
        #expect(NodeSetAutosave.directory.path(percentEncoded: false).hasPrefix(root))
    }

    @Test func isolatedSuites_neverWriteTheAppDomain() throws {
        let domain = try #require(Bundle.main.bundleIdentifier)
        let key = "OPC_playerTests.isolation.\(UUID().uuidString)"
        let suite = TestDefaults.make("HostCheck")
        suite.set(true, forKey: key)
        #expect(UserDefaults.standard.persistentDomain(forName: domain)?[key] == nil)
        #expect(UserDefaults.standard.object(forKey: key) == nil)
    }
}
