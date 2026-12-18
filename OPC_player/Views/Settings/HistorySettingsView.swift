//
//  HistorySettingsView.swift
//  OPC_player
//
//  Settings ▸ History: recording defaults, retention, size and maintenance
//  of the local history database (moved here from About ▸ Storage)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct HistorySettingsView: View {
    @AppStorage(AppSettings.recordHistoryKey) private var recordByDefault = true
    @AppStorage("preventSleepWhileRecording") private var preventSleep = true
    @State private var stats: DatabaseStats?
    @State private var health: DatabaseHealth?
    @State private var activity = HistoryActivity()

    var body: some View {
        Form {
            if let health {
                HistoryHealthBanner(health: health)
            }

            Section {
                Toggle("Record new connections to the local history", isOn: $recordByDefault)
                Toggle("Keep the Mac awake while recording", isOn: $preventSleep)
            } header: {
                Text("Recording")
            } footer: {
                Text("Recording stores data changes, events, writes and method calls on this Mac. It can be switched per connection in the status bar. A closed lid without an external display still sleeps.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HistoryRetentionSettingsView(activity: activity, onCleanup: reload)

            Section("Storage") {
                if let stats {
                    LabeledContent("Sessions") { Text(verbatim: "\(stats.sessionCount)") }
                    LabeledContent("Data Changes") { Text(verbatim: "\(stats.dataChangeCount)") }
                    LabeledContent("Events") { Text(verbatim: "\(stats.eventCount)") }
                    LabeledContent("Connections") { Text(verbatim: "\(stats.connectionCount)") }
                    // Database, WAL and shared-memory file: what the disk holds.
                    LabeledContent("Size on disk") { Text(verbatim: stats.fileSizeFormatted) }
                    if stats.freeBytes > 0 {
                        LabeledContent("Reusable free space") {
                            Text(verbatim: ByteCountFormatter.string(fromByteCount: stats.freeBytes, countStyle: .file))
                        }
                    }
                    LabeledContent("Location") {
                        HStack {
                            Text(verbatim: stats.databasePath)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Button("Reveal") {
                                NSWorkspace.shared.selectFile(stats.databasePath, inFileViewerRootedAtPath: "")
                            }
                            .controlSize(.small)
                        }
                    }
                } else {
                    ProgressView()
                }

                HStack {
                    DatabaseOptimizeButton(activity: activity, onFinished: reload)
                    Button("Back Up Database…") {
                        Task {
                            await SessionDatabaseBackup.run(activity: activity)
                            reload()
                        }
                    }
                    .disabled(activity.isRunning)
                    .help("Save a copy of the whole local history database")
                    Spacer()
                }
                HistoryActivityBar(activity: activity)
            }
        }
        .formStyle(.grouped)
        .padding()
        .task { reload() }
    }

    private func reload() {
        Task {
            stats = await DatabaseManager.shared.getDatabaseStats()
            health = await DatabaseManager.shared.currentHealth()
        }
    }
}
