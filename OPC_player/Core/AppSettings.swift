//
//  AppSettings.swift
//  OPC_player
//
//  Typed read access to the preferences edited in SettingsView.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

/// Read-only view of the user preferences that SettingsView writes via
/// `@AppStorage`. Keys, types and defaults must stay identical to SettingsView;
/// a missing value falls back to the default. All getters are `nonisolated`
/// (UserDefaults is thread-safe) so services can read them from any context.
enum AppSettings {
    /// UserDefaults is documented as thread-safe but not marked Sendable.
    nonisolated struct Store: @unchecked Sendable {
        let defaults: UserDefaults
    }

    /// Store the getters read and the recording choice writes: `.standard`
    /// in the app. Tests bind an isolated suite for a scope with
    /// `withDefaults(_:_:)` (task-local, so parallel tests never see each
    /// other's values).
    @TaskLocal nonisolated static var store = Store(defaults: fallbackDefaults)

    /// Under the test host, code outside a `withDefaults` scope reads and
    /// writes a suite of its own process instead of the user's settings
    /// (the host shares the installed app's container).
    nonisolated private static var fallbackDefaults: UserDefaults {
        guard AppLauncher.isHostingTests, let suite = UserDefaults(suiteName: testHostSuiteName) else { return .standard }
        return suite
    }

    nonisolated static var testHostSuiteName: String {
        "com.LucasAapps.iOPCPlayerTests.p\(ProcessInfo.processInfo.processIdentifier).Host"
    }

    nonisolated static var defaults: UserDefaults { store.defaults }

    /// Runs `body` with every getter and setter on `defaults`.
    nonisolated static func withDefaults<R>(_ defaults: UserDefaults, _ body: () throws -> R) rethrows -> R {
        try $store.withValue(Store(defaults: defaults), operation: body)
    }

    nonisolated static var defaultServerUrl: String {
        string("defaultServerUrl", default: "opc.tcp://localhost:4840")
    }

    nonisolated static var defaultPublishingInterval: Double {
        double("defaultPublishingInterval", default: 500)
    }

    /// The Settings value kept within 50 ms … 10 s (the field accepts anything).
    nonisolated static var clampedPublishingInterval: Double {
        let value = defaultPublishingInterval
        return value.isFinite ? min(max(value, 50), 10_000) : 500
    }

    /// Subscription lifetime and keep-alive counts used when none are given.
    nonisolated static let defaultLifetimeCount: UInt32 = 10_000
    nonisolated static let defaultMaxKeepAliveCount: UInt32 = 10

    /// Record data changes, events and calls of new connections to the local
    /// history. Written when the user toggles recording, so the choice
    /// survives the next connection and launch.
    nonisolated static var recordHistoryByDefault: Bool {
        get { bool(recordHistoryKey, default: true) }
        set { defaults.set(newValue, forKey: recordHistoryKey) }
    }
    nonisolated static let recordHistoryKey = "recordHistoryByDefault"

    /// Keep the Mac from idle sleep while a connection records (a closed lid
    /// without an external display still sleeps).
    nonisolated static var preventSleepWhileRecording: Bool {
        bool("preventSleepWhileRecording", default: true)
    }

    nonisolated static var defaultSamplingInterval: Double {
        double("defaultSamplingInterval", default: 250)
    }

    nonisolated static var maxRecentChanges: Int {
        int("maxRecentChanges", default: 100)
    }

    nonisolated static var showTimestamps: Bool {
        bool("showTimestamps", default: true)
    }

    /// Layout density of the Data Monitor and Node Browser: "standard" or "compact".
    nonisolated static var monitorDensity: String {
        string("monitorDensity", default: "standard")
    }

    /// Compact layout hides the sparklines.
    nonisolated static var monitorCompactHidesSparklines: Bool {
        bool("monitorCompactHidesSparklines", default: false)
    }

    nonisolated static var connectTimeout: Int {
        int("connectTimeout", default: 5000)
    }

    nonisolated static var requestTimeout: Int {
        int("requestTimeout", default: 10000)
    }

    nonisolated static var sessionTimeout: Int {
        int("sessionTimeout", default: 1_200_000)
    }

    nonisolated static var defaultQueueSize: Int {
        int("defaultQueueSize", default: 1)
    }

    /// Short policy name as stored by the Settings picker:
    /// "None", "Basic256Sha256", "Aes128" or "Aes256".
    nonisolated static var preferredSecurityPolicy: String {
        string("preferredSecurityPolicy", default: "Basic256Sha256")
    }

    /// Full OPC UA SecurityPolicy URI for a short name from the Settings picker,
    /// or nil for an unknown value.
    nonisolated static func securityPolicyUri(for shortName: String) -> String? {
        let base = "http://opcfoundation.org/UA/SecurityPolicy#"
        switch shortName {
        case "None":           return base + "None"
        case "Basic256Sha256": return base + "Basic256Sha256"
        case "Aes128":         return base + "Aes128_Sha256_RsaOaep"
        case "Aes256":         return base + "Aes256_Sha256_RsaPss"
        default:               return nil
        }
    }

    // Typed lookups: a missing (or foreign-typed) value yields the default.

    nonisolated private static func string(_ key: String, default value: String) -> String {
        defaults.object(forKey: key) as? String ?? value
    }

    nonisolated private static func double(_ key: String, default value: Double) -> Double {
        (defaults.object(forKey: key) as? NSNumber)?.doubleValue ?? value
    }

    nonisolated private static func int(_ key: String, default value: Int) -> Int {
        (defaults.object(forKey: key) as? NSNumber)?.intValue ?? value
    }

    nonisolated private static func bool(_ key: String, default value: Bool) -> Bool {
        (defaults.object(forKey: key) as? NSNumber)?.boolValue ?? value
    }
}
