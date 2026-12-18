//
//  HistoryMaintenanceViews.swift
//  OPC_player
//
//  Retention settings, cleanup, optimize (with confirmation and progress) and
//  the health banner of the local history database. Reusable in Settings
//  and the About window.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

/// Retention policy controls plus "Clean Up Now". The @AppStorage keys are
/// the ones `HistoryRetentionPolicy.load()` reads.
struct HistoryRetentionSettingsView: View {
    var database: DatabaseManager = .shared
    var activity: HistoryActivity?
    var onCleanup: () -> Void = {}

    @AppStorage(HistoryRetentionPolicy.Keys.automatic) private var automatic = true
    @AppStorage(HistoryRetentionPolicy.Keys.maxAgeDays) private var maxAgeDays = HistoryRetentionPolicy.defaultMaxAgeDays
    @AppStorage(HistoryRetentionPolicy.Keys.maxSizeMB) private var maxSizeMB = HistoryRetentionPolicy.defaultMaxSizeMB
    @AppStorage(HistoryRetentionPolicy.Keys.minFreeDiskMB) private var minFreeDiskMB = HistoryRetentionPolicy.defaultMinFreeDiskMB
    @State private var confirmCleanup = false
    @State private var ownActivity = HistoryActivity()

    private static let ageOptions = [7, 14, 30, 90, 180, 365, 0]
    private static let sizeOptions = [1024, 2048, 4096, 8192, 16_384, 32_768, 0]
    private static let freeSpaceOptions = [1024, 2048, 5120, 10_240, 0]

    private var policy: HistoryRetentionPolicy {
        HistoryRetentionPolicy(automatic: automatic, maxAgeDays: maxAgeDays, maxSizeMB: maxSizeMB, minFreeDiskMB: minFreeDiskMB)
    }

    private var runningActivity: HistoryActivity { activity ?? ownActivity }

    /// The limits are binary megabytes (what the database compares against),
    /// so they are shown in binary units: 4096 reads "4 GB", not "4.29 GB".
    static func sizeText(megabytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(max(megabytes, 0)) * 1_048_576, countStyle: .memory)
    }

    var body: some View {
        Section {
            Toggle("Clean up the history automatically", isOn: $automatic)
                .help("Runs at launch and every hour. Sessions being recorded are kept.")
            Picker("Keep sessions for", selection: $maxAgeDays) {
                ForEach(Self.ageOptions, id: \.self) { days in
                    if days == 0 { Text("Forever").tag(0) } else { Text("\(days) days").tag(days) }
                }
            }
            Picker("Maximum history size", selection: $maxSizeMB) {
                ForEach(Self.sizeOptions, id: \.self) { mb in
                    if mb == 0 {
                        Text("Unlimited").tag(0)
                    } else {
                        Text(verbatim: Self.sizeText(megabytes: mb)).tag(mb)
                    }
                }
            }
            .help("Above this size the oldest sessions are deleted.")
            Picker("Pause recording below", selection: $minFreeDiskMB) {
                ForEach(Self.freeSpaceOptions, id: \.self) { mb in
                    if mb == 0 {
                        Text("Never").tag(0)
                    } else {
                        Text("\(Self.sizeText(megabytes: mb)) free").tag(mb)
                    }
                }
            }
            .help("Data changes and events are not stored while less disk space is free, so the history never fills the disk.")
            HStack {
                Spacer()
                Button("Clean Up Now…") { confirmCleanup = true }
                    .disabled(runningActivity.isRunning || (maxAgeDays == 0 && maxSizeMB == 0))
            }
            .confirmationDialog("Clean up the history now?", isPresented: $confirmCleanup, titleVisibility: .visible) {
                Button("Clean Up", role: .destructive) { cleanUp() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(cleanupMessage)
            }
        } header: {
            Text("Local History")
        } footer: {
            Text("Whole sessions are deleted, including their writes, notes and connection records. Entries without a session are deleted by age.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var cleanupMessage: String {
        var parts: [String] = []
        if maxAgeDays > 0 { parts.append(String(localized: "Sessions that ended more than \(maxAgeDays) days ago are deleted.")) }
        if maxSizeMB > 0 {
            let size = Self.sizeText(megabytes: maxSizeMB)
            parts.append(String(localized: "The oldest sessions are deleted until the history is smaller than \(size)."))
        }
        parts.append(String(localized: "This can't be undone."))
        return parts.joined(separator: " ")
    }

    private func cleanUp() {
        let policy = policy
        let database = database
        let done = onCleanup
        runningActivity.run(String(localized: "Cleaning up the history…")) { _ in
            let result = await database.enforceRetention(policy)
            switch result.outcome {
            case .skippedBusy:
                // The automatic cleanup (or one started in another window) is
                // still running; this one did nothing and failed at nothing.
                ToastManager.shared.info(String(localized: "Another cleanup is running"),
                                         message: String(localized: "Try again when it has finished."))
            case .finished:
                let freed = ByteCountFormatter.string(fromByteCount: max(result.bytesBefore - result.bytesAfter, 0), countStyle: .file)
                ToastManager.shared.success(
                    String(localized: "History cleaned up"),
                    message: String(localized: "\(result.sessionsDeleted) sessions and \(result.rowsDeleted) entries deleted, \(freed) freed."))
                if result.limitUnreachable {
                    ToastManager.shared.warning(
                        String(localized: "History size limit too small"),
                        message: String(localized: "Data that the size limit can't remove (method calls, writes and notes of running sessions, connection records) already exceeds it, so recordings were kept. Raise the limit."))
                }
            case .failed:
                let health = await database.currentHealth()
                ToastManager.shared.error(String(localized: "Cleanup stopped"),
                                          message: health.lastError?.localizedDescription)
            }
            done()
        }
    }
}

/// "Optimize…": shows size, reclaimable space and requirements first, then
/// compacts with progress. Refuses a full rebuild while anything records.
struct DatabaseOptimizeButton: View {
    var database: DatabaseManager = .shared
    let activity: HistoryActivity
    var onFinished: () -> Void = {}

    @State private var plan: OptimizationPlan?

    var body: some View {
        Button("Optimize…") {
            Task { plan = await database.optimizationPlan() }
        }
        .disabled(activity.isRunning)
        .help("Compact the database file and return free space to the disk")
        .confirmationDialog("Optimize the history database?",
                            isPresented: Binding(get: { plan != nil }, set: { if !$0 { plan = nil } }),
                            titleVisibility: .visible, presenting: plan) { plan in
            if plan.blockingReason == nil {
                Button("Optimize") { run() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { plan in
            Text(Self.message(for: plan))
        }
    }

    static func message(for plan: OptimizationPlan) -> String {
        let size = ByteCountFormatter.string(fromByteCount: plan.fileBytes, countStyle: .file)
        let reclaimable = ByteCountFormatter.string(fromByteCount: plan.reclaimableBytes, countStyle: .file)
        var text = String(localized: "Database size \(size), about \(reclaimable) can be freed.")
        switch plan.mode {
        case .incremental:
            text += " " + String(localized: "Free space is returned in small steps; recording continues.")
        case .rebuild:
            let required = ByteCountFormatter.string(fromByteCount: plan.requiredFreeBytes, countStyle: .file)
            text += " " + String(localized: "The database is rebuilt once (needs \(required) of free disk space and can take several minutes). Later optimizations run in small steps.")
        }
        if let reason = plan.blockingReason {
            text += "\n\n" + (reason.errorDescription ?? "")
        }
        return text
    }

    private func run() {
        let database = database
        let done = onFinished
        activity.run(String(localized: "Optimizing the database…")) { running in
            do {
                let result = try await database.optimize { value in
                    Task { @MainActor in running.update(fraction: value) }
                }
                let before = ByteCountFormatter.string(fromByteCount: result.bytesBefore, countStyle: .file)
                let after = ByteCountFormatter.string(fromByteCount: result.bytesAfter, countStyle: .file)
                ToastManager.shared.success(String(localized: "Database optimized"), message: "\(before) → \(after)")
            } catch {
                ToastManager.shared.error(String(localized: "Optimize failed"), message: error.localizedDescription)
            }
            done()
        }
    }
}

/// Write problems of the history database (disk full, paused recording).
struct HistoryHealthBanner: View {
    let health: DatabaseHealth

    var body: some View {
        if health.recordingPausedForDiskSpace {
            banner(icon: "externaldrive.badge.exclamationmark",
                   text: Text("Recording is paused: the disk is almost full. Data changes and events are not stored until space is freed."))
        } else if health.consecutiveFailures > 0 {
            banner(icon: "exclamationmark.triangle.fill",
                   text: Text("Recording to the history failed: \(health.lastError?.localizedDescription ?? "")"))
        }
    }

    private func banner(icon: String, text: Text) -> some View {
        Label { text } icon: { Image(systemName: icon) }
            .font(.callout)
            .foregroundStyle(.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.xs)
            .background(.orange.opacity(0.08))
    }
}
