//
//  SessionDatabaseBackup.swift
//  OPC_player
//
//  Backup, restore and opening of history database backups, the session
//  export document, and the progress model shared by long history tasks
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A long-running history task (export, backup, optimize, restore) with
/// progress and cancel, shown by the history views. MainActor-isolated, so
/// progress callbacks from the database actor can capture it.
@MainActor
@Observable
final class HistoryActivity {
    private(set) var title = ""
    /// 0…1, nil = indeterminate.
    private(set) var fraction: Double?
    private(set) var detail = ""
    private(set) var isRunning = false
    private var task: Task<Void, Never>?

    var canCancel: Bool { task != nil }

    /// Starts `work` unless another task runs; false when busy.
    @discardableResult
    func run(_ title: String, cancellable: Bool = false, _ work: @escaping @MainActor (HistoryActivity) async -> Void) -> Bool {
        guard !isRunning else { return false }
        self.title = title
        fraction = nil
        detail = ""
        isRunning = true
        let job = Task { @MainActor in
            await work(self)
            self.finish()
        }
        task = cancellable ? job : nil
        return true
    }

    func update(fraction: Double?, detail: String = "") {
        self.fraction = fraction.map { min(max($0, 0), 1) }
        self.detail = detail
    }

    func cancel() {
        task?.cancel()
    }

    private func finish() {
        isRunning = false
        task = nil
        fraction = nil
        detail = ""
    }
}

/// Inline progress bar of a running history task.
struct HistoryActivityBar: View {
    let activity: HistoryActivity

    var body: some View {
        if activity.isRunning {
            HStack(spacing: DesignTokens.Spacing.sm) {
                if let fraction = activity.fraction {
                    ProgressView(value: fraction) {
                        Text(verbatim: activity.title)
                    }
                    .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .controlSize(.small)
                    Text(verbatim: activity.title)
                }
                if !activity.detail.isEmpty {
                    Text(verbatim: activity.detail)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: DesignTokens.Spacing.sm)
                if activity.canCancel {
                    Button("Cancel") { activity.cancel() }
                }
            }
            .font(.callout)
            .controlSize(.small)
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.xs)
            .background(.bar)
        }
    }
}

@MainActor
enum SessionDatabaseBackup {
    private static let sqliteType = UTType(filenameExtension: "sqlite") ?? .database

    /// Asks for a destination and saves a consistent copy of the database.
    /// The copy is made in the app's temporary folder first, so SQLite never
    /// writes next to the user's file (the sandbox only grants that one file),
    /// and then moved (no second copy on the same volume).
    static func run(database: DatabaseManager = .shared, activity: HistoryActivity? = nil) async {
        let panel = NSSavePanel()
        panel.title = String(localized: "Back Up Database")
        panel.message = String(localized: "Saves a copy of the local history with all recorded sessions.")
        panel.prompt = String(localized: "Back Up")
        panel.nameFieldStringValue = "iOPCPlayer-History-\(Date().formatted(.iso8601.year().month().day()))"
        panel.allowedContentTypes = [sqliteType]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        if let activity {
            activity.run(String(localized: "Backing up the database…")) { running in
                await backup(database, to: destination, activity: running)
            }
        } else {
            await backup(database, to: destination, activity: nil)
        }
    }

    private static func backup(_ database: DatabaseManager, to destination: URL, activity: HistoryActivity?) async {
        let progress: @Sendable (Double) -> Void = { value in
            Task { @MainActor in activity?.update(fraction: value) }
        }
        let fileManager = FileManager.default
        let temporary = fileManager.temporaryDirectory
            .appending(path: "iopc-backup-\(UUID().uuidString).sqlite")
        defer { try? fileManager.removeItem(at: temporary) }

        do {
            try await database.backupDatabase(to: temporary, progress: progress)
        } catch {
            ToastManager.shared.error(String(localized: "Backup failed"), message: error.localizedDescription)
            return
        }
        do {
            // The save panel already confirmed replacing an existing file.
            if fileManager.fileExists(atPath: destination.path(percentEncoded: false)) {
                try fileManager.removeItem(at: destination)
            }
            do {
                try fileManager.moveItem(at: temporary, to: destination)
            } catch {
                // Other volume or not allowed to rename into place: copy.
                try fileManager.copyItem(at: temporary, to: destination)
            }
            ToastManager.shared.success(String(localized: "Database backed up"), message: destination.lastPathComponent)
        } catch {
            ToastManager.shared.error(String(localized: "Backup failed"), message: error.localizedDescription)
        }
    }

    /// Lets the user pick a history backup (.sqlite).
    static func chooseBackup(title: String, prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = prompt
        panel.allowedContentTypes = [sqliteType, .database, .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}

/// CSV or JSON export of one session for `fileExporter`.
nonisolated struct SessionExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText, .json] }

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
