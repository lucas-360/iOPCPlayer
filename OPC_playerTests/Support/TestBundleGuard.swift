//
//  TestBundleGuard.swift
//  OPC_playerTests
//
//  Principal class of the test bundle: points the shared stores at
//  temporary locations before the first test and reports, without undoing
//  anything, when a test still reached the user's real preferences.
//  Author: Lucas Abdulwahed
//

import Foundation
import XCTest
import Security
import Synchronization
import os
@testable import OPC_player

/// The tests run hosted in iOPCPlayer, i.e. with the same bundle identifier
/// and sandbox container as the installed app. Isolation happens up front:
/// `AppSettings` and `KeychainService.shared` switch to test stores under the
/// test host, the certificate store and the NodeSet autosave point at this
/// process's temporary folder, and tests use their own suites (`TestDefaults`).
///
/// The guard itself never writes the user's preferences: rolling a snapshot
/// back would also undo changes the user makes in the running app meanwhile.
/// It only reports keys that changed during the run, so a writer that still
/// reaches `.standard` shows up in the test log and can be isolated.
final class TestBundleGuard: NSObject, XCTestObservation {
    override init() {
        super.init()
        // Runs whose host was killed never reach their own cleanup.
        TestDefaults.removeLeftovers()
        TestPaths.removeLeftovers()
        MainActor.assumeIsolated { TestPaths.redirectSharedStores() }
        AppSettings.defaults.set(false, forKey: AppSettings.recordHistoryKey)
        UserStateWatch.begin()
        // Swift Testing may still run after XCTest's bundle end, so the
        // cleanup (and a final report) happen at process exit; the runner
        // may terminate a host before that, hence the report at bundle end.
        atexit {
            UserStateWatch.report()
            TestDefaults.removeAll()
            TestKeychain.removeSharedItems()
            TestPaths.removeAll()
        }
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        UserStateWatch.report()
    }
}

/// Detects (never restores) changes to the user's real state during a run.
nonisolated enum UserStateWatch {
    private static let logger = Logger(subsystem: "com.LucasAapps.iOPCPlayerTests", category: "user-state")

    /// Property-list values only (immutable once read), compared with `isEqual`.
    private struct Snapshot: @unchecked Sendable {
        var preferences: [String: Any]
        var databaseDate: Date?
    }

    private static let snapshot = Mutex<Snapshot?>(nil)

    private static var domain: String? { Bundle.main.bundleIdentifier }

    static var isWatching: Bool { snapshot.withLock { $0 != nil } }

    static func begin() {
        // The guard of an earlier version kept a copy of the preferences here.
        try? FileManager.default.removeItem(at: URL.cachesDirectory.appending(path: "iOPCPlayerTestGuard"))
        let current = Snapshot(preferences: preferences(),
                               databaseDate: modificationDate(of: DatabaseManager.defaultDatabaseURL))
        snapshot.withLock { $0 = current }
    }

    /// Keys of the app's preferences that differ from the start of the run.
    /// The installed app may change some meanwhile; the report names them all.
    static func changedPreferenceKeys() -> [String] {
        guard let before = snapshot.withLock({ $0?.preferences }) else { return [] }
        let after = preferences()
        return Set(before.keys).union(after.keys).filter { key in
            switch (before[key], after[key]) {
            case (nil, nil): false
            case let (old?, new?): !(old as AnyObject).isEqual(new)
            default: true
            }
        }.sorted()
    }

    static func report() {
        let keys = changedPreferenceKeys()
        logger.notice("User-state watch of process \(getpid()): \(keys.count) changed preference keys")
        if !keys.isEmpty {
            let list = keys.joined(separator: ", ")
            logger.error("Tests changed the app's real preferences: \(list, privacy: .public)")
            fputs("TestBundleGuard: the run changed keys in the app's real preferences: \(list)\n", stderr)
        }
        let before = snapshot.withLock { $0?.databaseDate }
        if modificationDate(of: DatabaseManager.defaultDatabaseURL) != before {
            logger.error("Tests touched the app's real history database")
            fputs("TestBundleGuard: the run touched the app's real history database\n", stderr)
        }
    }

    private static func preferences() -> [String: Any] {
        guard let domain else { return [:] }
        return UserDefaults.standard.persistentDomain(forName: domain) ?? [:]
    }

    private static func modificationDate(of url: URL) -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        return attributes?[.modificationDate] as? Date
    }
}

/// Items that code under test saved through `KeychainService.shared`, which
/// uses the tests' namespace under the test host.
nonisolated enum TestKeychain {
    static func removeSharedItems() {
        let prefix = KeychainService.testHostServicePrefix
        let queries: [[String: Any]] = [
            [kSecClass as String: kSecClassInternetPassword, kSecAttrSecurityDomain as String: prefix],
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: prefix],
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: prefix + ".certpaths"]
        ]
        for query in queries { SecItemDelete(query as CFDictionary) }
    }
}
