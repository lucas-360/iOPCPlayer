//
//  TestEnvironment.swift
//  OPC_playerTests
//
//  Isolated settings, databases and ports for tests, so no test reads or
//  changes the user's real preferences, history or saved servers.
//
//  Isolation of the test target: SWIFT_DEFAULT_ACTOR_ISOLATION stays
//  nonisolated. With MainActor as default the compiler isolates the
//  inherited initializers of every XCTestCase subclass (init(),
//  init(invocation:), init(selector:)) to the main actor, which conflicts
//  with XCTestCase's nonisolated declarations (over 150 errors, one set per
//  class). Test classes that use app types are marked @MainActor instead.
//  Author: Lucas Abdulwahed
//

import Foundation
import XCTest
import Darwin
import Synchronization
@testable import OPC_player

/// UserDefaults suites of their own, never the app's `.standard`.
nonisolated enum TestDefaults {
    private static let created = Mutex<[String]>([])

    /// A fresh suite. Recording is off by default, so a service built from it
    /// never writes to a history database unless a test turns it on. Every
    /// suite is removed when the bundle finishes; `XCTestCase.isolatedDefaults()`
    /// removes its suite right after the test.
    static func make(_ label: String = "Test", recording: Bool = false) -> UserDefaults {
        makeNamed(label, recording: recording).defaults
    }

    /// Suite names carry the pid, so a later run can remove what a killed
    /// one left behind (`removeLeftovers()`).
    static let prefix = "com.LucasAapps.iOPCPlayerTests."

    static func makeNamed(_ label: String, recording: Bool = false) -> (defaults: UserDefaults, name: String) {
        let name = "\(prefix)p\(getpid()).\(label).\(UUID().uuidString)"
        // nil only for the app's own domain and NSGlobalDomain.
        guard let defaults = UserDefaults(suiteName: name) else {
            preconditionFailure("UserDefaults refused the suite name \(name)")
        }
        defaults.set(recording, forKey: AppSettings.recordHistoryKey)
        created.withLock { $0.append(name) }
        return (defaults, name)
    }

    /// Removes the contents of a suite by name.
    static func remove(named name: String) {
        UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        created.withLock { $0.removeAll { $0 == name } }
    }

    /// Clears every suite this process created (bundle end), including the
    /// one `AppSettings` falls back to under the test host.
    static func removeAll() {
        let names = created.withLock { list in
            defer { list.removeAll() }
            return list
        }
        for name in names + [AppSettings.testHostSuiteName] {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: plistURL(of: name))
        }
    }

    /// Suites of test processes that no longer run (killed or crashed runs,
    /// and older runs whose names carried no pid).
    static func removeLeftovers() {
        let folder = URL.libraryDirectory.appending(path: "Preferences", directoryHint: .isDirectory)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        for file in files where file.hasPrefix(prefix) && file.hasSuffix(".plist") {
            let name = String(file.dropLast(".plist".count))
            if let pid = owner(of: name), isRunning(pid) { continue }
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder.appending(path: file))
        }
    }

    private static func plistURL(of name: String) -> URL {
        URL.libraryDirectory.appending(path: "Preferences/\(name).plist")
    }

    /// `<prefix>p<pid>.<label>…` → pid.
    private static func owner(of name: String) -> pid_t? {
        let rest = name.dropFirst(prefix.count)
        guard rest.first == "p", let end = rest.firstIndex(of: ".") else { return nil }
        return pid_t(rest[rest.index(after: rest.startIndex)..<end])
    }

    static func isRunning(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}

/// Temporary folders of this test process for everything the app would
/// otherwise keep in Application Support.
nonisolated enum TestPaths {
    private static let prefix = "OPC_playerTests-"

    static let root: URL = FileManager.default.temporaryDirectory
        .appending(path: "\(prefix)\(getpid())", directoryHint: .isDirectory)

    /// Default certificate store of the run (own client certificate and
    /// key, trust lists, the simulation server's certificate). Tests with a
    /// folder of their own reset to this one, never to Application Support.
    static let pki = root.appending(path: "pki", directoryHint: .isDirectory)

    static let autosave = root.appending(path: "Autosave", directoryHint: .isDirectory)

    /// Before the first test (bundle load).
    @MainActor static func redirectSharedStores() {
        CertificateTrustStore.useDirectoryForTesting(pki)
        NodeSetAutosave.directory = autosave
    }

    /// Bundle end: the folder and everything in it.
    static func removeAll() {
        try? FileManager.default.removeItem(at: root)
    }

    /// Folders of test processes that no longer run.
    static func removeLeftovers() {
        let temp = FileManager.default.temporaryDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: temp.path(percentEncoded: false))) ?? []
        for name in names where name.hasPrefix(prefix) {
            guard let pid = pid_t(name.dropFirst(prefix.count)), !TestDefaults.isRunning(pid) else { continue }
            try? FileManager.default.removeItem(at: temp.appending(path: name, directoryHint: .isDirectory))
        }
    }
}

/// Factories for app objects that keep their state out of the user's real
/// stores. Bind `AppSettings.withDefaults(_:_:)` around code that creates
/// further objects itself (e.g. `ConnectionPool()`).
@MainActor
enum TestEnvironment {
    /// Navigation state with its own suite (tabs, panels, recent servers).
    static func navigationState(_ defaults: UserDefaults = TestDefaults.make("Navigation")) -> NavigationState {
        NavigationState(defaults: defaults)
    }

    /// Main view model whose favorites, recording choice and marks live in
    /// `defaults`; recording stays off unless a test enables it.
    static func mainViewModel(_ defaults: UserDefaults = TestDefaults.make("Main"),
                              database: DatabaseManager = TestDatabase.scratch) -> MainViewModel {
        AppSettings.withDefaults(defaults) { MainViewModel(defaults: defaults, database: database) }
    }

    /// Service with its own settings suite and a scratch database.
    static func service(_ defaults: UserDefaults = TestDefaults.make("Service"),
                        database: DatabaseManager = TestDatabase.scratch) -> OPCUAService {
        OPCUAService(remembersRecordingChoice: false, database: database, defaults: defaults)
    }

    /// Connection pool whose first connection is isolated; later connections
    /// must be added inside `AppSettings.withDefaults` as well.
    static func pool(_ defaults: UserDefaults = TestDefaults.make("Pool")) -> ConnectionPool {
        AppSettings.withDefaults(defaults) { ConnectionPool() }
    }

    /// `pool.addConnection` with the new view model on an isolated suite.
    @discardableResult
    static func addConnection(to pool: ConnectionPool, navigationState: NavigationState,
                              activate: Bool = true) -> ServerConnection {
        AppSettings.withDefaults(TestDefaults.make("Pool")) {
            pool.addConnection(navigationState: navigationState, activate: activate)
        }
    }

    /// A configuration for the in-process simulation server (no security).
    static var plainConfiguration: OPCUAClientConfiguration {
        var config = OPCUAClientConfiguration()
        config.securityMode = .none
        config.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        return config
    }

    /// Starts `server` on a free port and returns it; retries with another
    /// port when a parallel test process took the first one.
    nonisolated static func startOnFreePort(_ server: OPCUASimulationServer) throws -> UInt16 {
        var lastError: (any Error)?
        for _ in 0..<5 {
            let port = UInt16(freePort())
            do {
                try server.start(onPort: port)
                return port
            } catch {
                lastError = error
            }
        }
        throw lastError ?? XCTSkip("No free port")
    }

    /// Whether this Mac lets a socket send and receive UDP multicast on its
    /// default interface, with the same options the PubSub transport sets
    /// (no multicast-capable interface or a refusing sandbox: false).
    nonisolated static let multicastAvailable: Bool = {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var request = ip_mreq(imr_multiaddr: in_addr(s_addr: inet_addr("224.0.0.22")),
                              imr_interface: in_addr(s_addr: INADDR_ANY))
        // macOS takes an in_addr for IP_MULTICAST_IF (patches/open62541-macos-multicast-if.patch).
        var interface = in_addr(s_addr: INADDR_ANY)
        return setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &interface, socklen_t(MemoryLayout<in_addr>.size)) == 0
            && setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &request, socklen_t(MemoryLayout<ip_mreq>.size)) == 0
    }()

    /// The open62541 log line of a multicast socket the system refused.
    nonisolated static let multicastRefusedLog = "Cannot set socket for multicast"

    /// The open62541 log line when macOS blocks local network traffic of a
    /// process without Local Network permission (EHOSTUNREACH).
    nonisolated static let localNetworkBlockedLog = "Send failed with error No route to host"

    /// A random high port that is free right now (other processes may still
    /// take it; callers retry a failed start with a new one).
    nonisolated static func freePort() -> Int {
        let start = UInt16.random(in: 42_000...58_000)
        let port = OPCUASimulationServer.firstFreePort(from: start, to: start + 500)
        return Int(port == 0 ? start : port)
    }
}

/// History databases in a temporary folder of this process.
nonisolated enum TestDatabase {
    static let folder: URL = TestPaths.root.appending(path: "Databases", directoryHint: .isDirectory)

    /// Shared by objects that need a database but never record in the test.
    static let scratch = DatabaseManager(databaseURL: folder.appending(path: "scratch.sqlite"))

    /// A database of its own (the caller deletes `url`'s folder when done).
    static func make() -> (database: DatabaseManager, url: URL) {
        let url = folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            .appending(path: "history.sqlite")
        return (DatabaseManager(databaseURL: url), url)
    }

}

extension XCTestCase {
    /// An empty UserDefaults suite of this test, removed after it.
    func isolatedDefaults(recording: Bool = false) -> UserDefaults {
        let (defaults, name) = TestDefaults.makeNamed(String(describing: type(of: self)), recording: recording)
        addTeardownBlock { TestDefaults.remove(named: name) }
        return defaults
    }
}

/// A value that test closures (e.g. replaced confirmation prompts) read and
/// the test changes later; main-actor isolated, so capturing it is safe.
@MainActor
final class TestRef<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

/// Polling with a deadline for state that changes asynchronously (callbacks
/// arrive on the main queue), instead of fixed sleeps.
@MainActor
enum TestWait {
    struct Timeout: Error, CustomStringConvertible {
        let what: String
        var description: String { "Timed out waiting for \(what)" }
    }

    static func until(_ what: String = "condition", timeout: Duration = .seconds(15),
                      _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Timeout(what: what) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
