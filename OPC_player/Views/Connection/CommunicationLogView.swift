//
//  CommunicationLogView.swift
//  OPC_player
//
//  The open62541 log of one connection (secure channel, session, network),
//  polled once a second, plus the diagnostics of the last failed connect.
//  For support cases on real plants: what the stack did, without a packet
//  capture.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit

struct CommunicationLogView: View {
    let viewModel: MainViewModel

    @Environment(\.dismiss) private var dismiss
    /// Optional where no pool is injected (previews); names identical
    /// servers apart.
    @Environment(ConnectionPool.self) private var pool: ConnectionPool?
    @State private var lines: [Line] = []
    @State private var lastSequence: UInt64 = 0
    /// Local ids: a reconnect creates a new client whose log numbering
    /// starts again.
    @State private var nextLineID = 0
    @State private var minimumLevel: Level = .info
    @State private var isPaused = false

    /// One log line, copied out of the bridge object.
    struct Line: Identifiable, Equatable, Sendable {
        let id: Int
        let time: Date
        let level: Level
        let category: String
        let message: String

        /// "12:00:01.234 WARN  SecureChannel message" for the clipboard.
        var text: String {
            "\(time.formatted(Line.timeStyle)) \(level.tag) \(category) \(message)"
        }

        static let timeStyle = Date.FormatStyle(date: .omitted, time: .omitted)
            .hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits)
            .secondFraction(.fractional(3))
    }

    enum Level: Int, CaseIterable, Comparable, Sendable {
        case debug = 200
        case info = 300
        case warning = 400
        case error = 500

        init(_ level: OPCLogLevel) {
            switch level.rawValue {
            case ..<300: self = .debug
            case 300..<400: self = .info
            case 400..<500: self = .warning
            default: self = .error
            }
        }

        static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }

        var tag: String {
            switch self {
            case .debug: return "DEBUG"
            case .info: return "INFO "
            case .warning: return "WARN "
            case .error: return "ERROR"
            }
        }

        var title: String {
            switch self {
            case .debug: return String(localized: "Debug")
            case .info: return String(localized: "Info")
            case .warning: return String(localized: "Warnings")
            case .error: return String(localized: "Errors")
            }
        }

        var color: Color {
            switch self {
            case .debug: return .secondary
            case .info: return .primary
            case .warning: return .orange
            case .error: return .red
            }
        }
    }

    /// Lines kept in the view; older ones are dropped first.
    static let lineLimit = 2000

    /// `existing` plus `new`, the oldest dropped beyond `limit`.
    static func merged(_ existing: [Line], adding new: [Line], limit: Int = lineLimit) -> [Line] {
        var result = existing
        result.append(contentsOf: new)
        if result.count > max(limit, 0) { result.removeFirst(result.count - max(limit, 0)) }
        return result
    }

    static func category(_ category: OPCLogCategory) -> String {
        switch category {
        case .network: return "Network"
        case .secureChannel: return "SecureChannel"
        case .session: return "Session"
        case .server: return "Server"
        case .client: return "Client"
        case .userland: return "Userland"
        case .securityPolicy: return "SecurityPolicy"
        case .eventLoop: return "EventLoop"
        case .pubSub: return "PubSub"
        case .discovery: return "Discovery"
        @unknown default: return "Other"
        }
    }

    private var visibleLines: [Line] { lines.filter { $0.level >= minimumLevel } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(minWidth: 640, idealWidth: 760, minHeight: 420, idealHeight: 520)
        .task { await poll() }
        // The client keeps Info and above by default; Debug lines exist only
        // while asked for, so the level goes back when the window closes.
        .onChange(of: minimumLevel) { applyLogLevel() }
        .onDisappear { viewModel.opcuaService.setCommunicationLogLevel(.info) }
    }

    /// The level the client logs at: Debug only while Debug is shown.
    private func applyLogLevel() {
        viewModel.opcuaService.setCommunicationLogLevel(minimumLevel == .debug ? .debug : .info)
    }

    private var header: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                Text("Communication Log")
                    .font(.headline)
                Text(verbatim: ServerNaming.displayName(for: viewModel, in: pool))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Picker("Show", selection: $minimumLevel) {
                ForEach(Level.allCases, id: \.self) { level in
                    Text(level.title).tag(level)
                }
            }
            .fixedSize()
            .help(Text("Lowest level shown; Debug also makes the stack log debug lines while this window is open"))
            Toggle("Pause", isOn: $isPaused)
                .toggleStyle(.button)
                .help(Text("Stop adding new lines"))
        }
        .padding(DesignTokens.Spacing.lg)
    }

    @ViewBuilder
    private var content: some View {
        if visibleLines.isEmpty {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                Text(viewModel.opcuaService.hasClient
                     ? "No log lines at this level yet."
                     : "There is no connection, so there is no live log.")
                    .foregroundStyle(.secondary)
                if let diagnostics = viewModel.opcuaService.lastConnectDiagnostics {
                    Text("Log of the last failed connect:")
                        .font(.subheadline.weight(.semibold))
                    ScrollView {
                        Text(verbatim: diagnostics)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(DesignTokens.Spacing.lg)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            ScrollViewReader { proxy in
                List(visibleLines) { line in
                    HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.sm) {
                        Text(line.time, format: Line.timeStyle)
                            .foregroundStyle(.secondary)
                        Text(verbatim: line.category)
                            .foregroundStyle(.secondary)
                            .frame(width: 110, alignment: .leading)
                            .lineLimit(1)
                        Text(verbatim: line.message)
                            .foregroundStyle(line.level.color)
                            .textSelection(.enabled)
                    }
                    .font(.system(.caption, design: .monospaced))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text(verbatim: "\(line.level.title), \(line.category): \(line.message)"))
                    .id(line.id)
                }
                .listStyle(.plain)
                .onChange(of: lines.last?.id) { _, newest in
                    guard !isPaused, let newest, visibleLines.last?.id == newest else { return }
                    proxy.scrollTo(newest, anchor: .bottom)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("\(visibleLines.count) lines")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Copy") {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(visibleLines.map(\.text).joined(separator: "\n"), forType: .string)
            }
            .disabled(visibleLines.isEmpty)
            .help(Text("Copy the shown lines, e.g. for a support request"))
            Button("Clear") { lines = [] }
                .disabled(lines.isEmpty)
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(DesignTokens.Spacing.lg)
    }

    /// Fetches the new lines once a second until the view goes away. The read
    /// is lock-free on the client, never queued behind a bridge call.
    private func poll() async {
        let service = viewModel.opcuaService
        while !Task.isCancelled {
            // A (re)connect creates a client that logs at Info again.
            if minimumLevel == .debug { service.setCommunicationLogLevel(.debug) }
            if !isPaused {
                var entries = service.communicationLog(after: lastSequence, maxEntries: 500)
                // A reconnect replaced the client: its numbering starts again.
                if entries.isEmpty, lastSequence > 0,
                   let newest = service.communicationLog(after: 0, maxEntries: 1).last, newest.sequence < lastSequence {
                    entries = service.communicationLog(after: 0, maxEntries: 500)
                }
                if let last = entries.last {
                    lastSequence = last.sequence
                    let firstID = nextLineID
                    nextLineID += entries.count
                    let new = entries.enumerated().map { offset, entry in
                        Line(id: firstID + offset, time: entry.timestamp, level: Level(entry.level),
                             category: Self.category(entry.category), message: entry.message)
                    }
                    lines = Self.merged(lines, adding: new)
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
