//
//  PerformanceTestCenter.swift
//  OPC_player
//
//  Owner of the test models (outside the windows), App Nap protection and
//  saved reports
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import AppKit
import os

/// Holds one performance model per server connection and the stress model.
/// The windows only show them: switching the active connection, adding a
/// server or closing a window leaves a run and its results alone.
@MainActor
final class PerformanceTestCenter {
    static let shared = PerformanceTestCenter()

    private var models: [UUID: PerformanceTestModel] = [:]
    let stressTest = StressTestModel()
    private var terminationObserver: (any NSObjectProtocol)?

    private init() {
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { PerformanceTestCenter.shared.endRunsForTermination() }
        }
    }

    /// The model bound to `connection` (created on first use).
    func model(for connection: ServerConnection) -> PerformanceTestModel {
        if let model = models[connection.id] { return model }
        let model = PerformanceTestModel()
        model.attach(to: connection.viewModel)
        models[connection.id] = model
        return model
    }

    /// Runs going on, optionally without the one of connection `id`.
    func runningModels(in pool: ConnectionPool, except id: UUID? = nil) -> [(ServerConnection, PerformanceTestModel)] {
        pool.connections.compactMap { connection in
            guard connection.id != id, let model = models[connection.id], model.isRunning else { return nil }
            return (connection, model)
        }
    }

    /// Forgets models of connections that were closed (their run already
    /// ended with the disconnect).
    func prune(keeping ids: Set<UUID>) {
        for (id, model) in models where !ids.contains(id) {
            model.stop()
            models[id] = nil
        }
    }

    /// Quit: stop everything and give the test sessions a moment to close
    /// on the servers instead of leaving them open until they time out.
    private func endRunsForTermination() {
        for model in models.values { model.stopForTermination() }
        stressTest.stopForTermination()
    }
}

/// Keeps App Nap and idle sleep away while a measurement runs; timers and
/// thread priority of a napping app would show up as latency.
@MainActor
final class ActivityAssertion {
    private var token: (any NSObjectProtocol)?

    func begin(reason: String) {
        end()
        token = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                      reason: reason)
    }

    func end() {
        if let token { ProcessInfo.processInfo.endActivity(token) }
        token = nil
    }

    isolated deinit {
        end()
    }
}

/// Reports saved automatically (on the Mac only) so a long run survives a
/// quit, a crash or a closed window: Application Support/Test Reports.
nonisolated enum RunReportStore {
    private static let keep = 30
    private static let logger = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "performance")
    /// One serial queue for all writes: a periodic save and the final save of
    /// a run go to the same file, and the last requested state has to win.
    private static let queue = DispatchQueue(label: "com.opcplayer.reports", qos: .utility)

    static var directory: URL {
        URL.applicationSupportDirectory.appending(path: "Test Reports", directoryHint: .isDirectory)
    }

    /// Same file for the same run, rewritten on each save. `synchronously`
    /// only when the app is quitting. `folder` is replaced in tests.
    static func save(_ data: Data, kind: String, startedAt: Date, runID: UUID, label: String? = nil,
                     in folder: URL = directory, synchronously: Bool = false) {
        guard !data.isEmpty else { return }
        let url = folder.appending(path: fileName(kind: kind, startedAt: startedAt, runID: runID, label: label))
        if synchronously {
            queue.sync { write(data, to: url) }
        } else {
            queue.async { write(data, to: url) }
        }
    }

    /// `<kind>-<start>[-<label>]-<run>.json`: runs on several connections can
    /// start in the same second, the run ID keeps their files apart.
    static func fileName(kind: String, startedAt: Date, runID: UUID, label: String? = nil) -> String {
        let stamp = startedAt.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "-")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        let safeLabel = String((label ?? "").unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .trimmingCharacters(in: CharacterSet(charactersIn: "-."))
            .prefix(40)
        let run = runID.uuidString.prefix(8).lowercased()
        return safeLabel.isEmpty ? "\(kind)-\(stamp)-\(run).json" : "\(kind)-\(stamp)-\(safeLabel)-\(run).json"
    }

    private static func write(_ data: Data, to url: URL) {
        do {
            let folder = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            pruneOldReports(in: folder)
        } catch {
            logger.error("Report not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func pruneOldReports(in folder: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let reports = files.filter { $0.pathExtension == "json" }.sorted { lhs, rhs in
            let left = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let right = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return left > right
        }
        for url in reports.dropFirst(keep) { try? FileManager.default.removeItem(at: url) }
    }

    @MainActor
    static func showInFinder() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }
}
