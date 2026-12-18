//
//  SessionHistoryView.swift
//  OPC_player
//
//  Recorded sessions: list, timeline, notes, rename, export, delete, backup
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Which session the list selects after recording starts or stops. Pure, so
/// the rule is testable: a new recording is followed when nothing, or the
/// previously recording session, was selected; a deliberately chosen older
/// session stays selected.
nonisolated enum SessionSelection {
    static func next(current: Set<Int64>, previousActive: Int64?, newActive: Int64?,
                     available: [Int64]) -> Set<Int64> {
        var selection = current.filter(available.contains)
        let followsPrevious = previousActive.map { selection == [$0] } ?? false
        if let newActive, available.contains(newActive), selection.isEmpty || followsPrevious {
            selection = [newActive]
        }
        if selection.isEmpty, let first = available.first {
            selection = [first]
        }
        return selection
    }
}

/// Live refresh of a searched timeline: only the rows recorded since the
/// last look are searched, then merged into the page shown. Pure, so the
/// order and the page limit are testable.
nonisolated enum SessionTimelineMerge {
    /// Rows that arrive late (buffered writes of another table) still fall
    /// into the next window.
    static let lookback: TimeInterval = 30

    /// `fresh` (any order) merged into `entries` (newest first), without
    /// duplicates, in the timeline order (time, kind rank, row id; newest
    /// first). `truncated` tells that rows fell off the end of the page.
    static func merge(_ fresh: [SessionEntry], into entries: [SessionEntry],
                      limit: Int) -> (entries: [SessionEntry], truncated: Bool) {
        var seen = Set(entries.map(\.id))
        let added = fresh.filter { seen.insert($0.id).inserted }
        guard !added.isEmpty else { return (entries, false) }
        let merged = (added + entries).sorted { isNewer($0.cursor, than: $1.cursor) }
        let limit = max(limit, 1)
        return merged.count > limit ? (Array(merged.prefix(limit)), true) : (merged, false)
    }

    private static func isNewer(_ lhs: SessionTimelineCursor, than rhs: SessionTimelineCursor) -> Bool {
        (lhs.timestamp, lhs.rank, lhs.id) > (rhs.timestamp, rhs.rank, rhs.id)
    }
}

struct SessionHistoryView: View {
    @Environment(MainViewModel.self) private var viewModel
    /// Bumped by the History reload button.
    var reloadToken = 0

    /// An opened backup (read-only view); nil = the live history.
    @State private var archive: DatabaseManager?
    @State private var archiveName = ""

    @State private var sessions: [StoredSession] = []
    @State private var totalSessions = 0
    @State private var sessionLimit = Self.sessionPageSize
    @State private var selection: Set<Int64> = []
    @State private var entries: [SessionEntry] = []
    /// The last timeline page was full: older entries can be loaded.
    @State private var hasOlderEntries = false
    /// Older pages were appended; live refresh pauses so they stay.
    @State private var showsOlderPages = false
    /// Timeline starts at this time instead of "now".
    @State private var jumpDate: Date?
    @State private var showJumpPicker = false
    @State private var jumpPickerDate = Date()
    @State private var kinds: Set<SessionEntry.Kind> = Set(SessionEntry.Kind.allCases)
    @State private var searchText = ""
    /// The timeline load started last (search, filter, jump). A new one
    /// cancels it, which also stops its query in the database.
    @State private var entriesTask: Task<Void, Never>?
    /// The live refresh of the recording session in flight. Any new load
    /// cancels it, so a refresh never keeps a new search waiting.
    @State private var refreshTask: Task<Void, Never>?
    /// When the timeline shown was last read from the database; a live
    /// refresh of a search only searches the rows recorded since then.
    @State private var entriesReadAt: Date?
    /// Width of the list and timeline area; below `stackedBelowWidth` the
    /// list moves above the timeline.
    @State private var contentWidth: CGFloat = 1000
    @State private var selectedEntryId: SessionEntry.ID?
    @State private var isLoadingEntries = false
    /// Latest timeline request; older results (e.g. quick filter changes) are dropped.
    @State private var entriesRequest = 0
    /// Latest session-list request.
    @State private var sessionsRequest = 0
    @State private var isRecording = true
    @State private var recordOnlyMarked = false
    @State private var stats: DatabaseStats?
    @State private var health = DatabaseHealth()
    /// The recording session seen last, to follow a new one after connect.
    @State private var lastActiveSessionId: Int64?

    @State private var editingSession: StoredSession?
    @State private var pendingDelete: [StoredSession] = []
    @State private var showNoteSheet = false
    @State private var pendingRestore: URL?
    @State private var showStorage = false
    @State private var activity = HistoryActivity()

    private static let timelinePageSize = 1000
    private static let sessionPageSize = 200
    /// List minimum plus timeline minimum side by side (with divider).
    private static let stackedBelowWidth: CGFloat = 600

    /// Received time in full, plus the server's time where it differs.
    private static func timeHelp(_ entry: SessionEntry) -> String {
        let received = entry.timestamp.formatted(date: .abbreviated, time: .standard)
        guard let source = entry.sourceTimestamp, abs(source.timeIntervalSince(entry.timestamp)) >= 0.001 else {
            return received
        }
        let server = source.formatted(.dateTime.year().month(.abbreviated).day().hour().minute().second().secondFraction(.fractional(3)))
        return String(localized: "Received \(received), server time \(server)")
    }

    private var database: DatabaseManager { archive ?? .shared }
    private var isArchive: Bool { archive != nil }

    private var selectedSessionId: Int64? {
        selection.count == 1 ? selection.first : nil
    }

    private var selectedSession: StoredSession? {
        guard let id = selectedSessionId else { return nil }
        return sessions.first { $0.id == id }
    }

    /// Recording session of the server shown in the window (other connections
    /// may record in parallel).
    private var activeSession: StoredSession? {
        guard !isArchive else { return nil }
        let id = viewModel.opcuaService.recordingSessionId
        return sessions.first { $0.id == id && $0.isActive }
    }

    var body: some View {
        VStack(spacing: 0) {
            if isArchive { archiveBanner }
            controlBar
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.sm)
            if !isArchive { HistoryHealthBanner(health: health) }
            HistoryActivityBar(activity: activity)
            Divider()
            sessionSplit
        }
        .task { await reloadSessions(); lastActiveSessionId = activeSession?.id }
        .task(id: selectedSessionId) { await followSelectedSession() }
        .onChange(of: kinds) { reloadEntries() }
        .onChange(of: searchText) { reloadEntries(after: .milliseconds(300)) }
        .onChange(of: reloadToken) { Task { await reloadSessions(); reloadEntries() } }
        .onChange(of: viewModel.isConnected) { Task { await followRecordingChange() } }
        .onReceive(viewModel.opcuaService.$persistToDatabase) { on in
            guard isRecording != on else { return }
            isRecording = on
            // The service opens/closes the session asynchronously.
            Task { await followRecordingChange() }
        }
        .onReceive(viewModel.opcuaService.$logOnlyMarkedNodes) { recordOnlyMarked = $0 }
        .onDisappear {
            entriesTask?.cancel()
            refreshTask?.cancel()
            if let archive { Task { await archive.discardArchive() } }
        }
        .sheet(item: $editingSession) { session in
            SessionRenameSheet(session: session) { name, notes in
                Task {
                    let ok = await database.renameSession(session.id, name: name, notes: notes.isEmpty ? nil : notes)
                    if !ok { await reportFailure(String(localized: "Rename failed")) }
                    await reloadSessions()
                }
            }
        }
        .sheet(isPresented: $showNoteSheet) {
            SessionNoteSheet { text in
                Task { await addNote(text) }
            }
        }
        .confirmationDialog(
            pendingDelete.count == 1 ? Text("Delete this session?") : Text("Delete \(pendingDelete.count) sessions?"),
            isPresented: Binding(get: { !pendingDelete.isEmpty }, set: { if !$0 { pendingDelete = [] } }),
            titleVisibility: .visible
        ) {
            Button(pendingDelete.count == 1 ? "Delete Session" : "Delete Sessions", role: .destructive) {
                let targets = pendingDelete
                Task { await delete(targets) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All \(pendingDelete.reduce(0) { $0 + $1.totalCount }) entries recorded in these sessions are deleted from the local database. This can't be undone.")
        }
        .confirmationDialog(
            "Replace the local history with this backup?",
            isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
            titleVisibility: .visible,
            presenting: pendingRestore
        ) { url in
            Button("Restore", role: .destructive) { restore(from: url) }
            Button("Cancel", role: .cancel) {}
        } message: { url in
            Text("All sessions are replaced by those in “\(url.lastPathComponent)”. The current history is saved to the Backups folder first.")
        }
    }

    /// Side by side when there is room. With the Data Monitor panel open at
    /// the minimum window size the list moves above the timeline, so the
    /// timeline keeps a usable width (German labels included).
    private var sessionSplit: some View {
        Group {
            if contentWidth < Self.stackedBelowWidth {
                VSplitView {
                    sessionSidebar
                        .frame(minHeight: 100, idealHeight: 170, maxHeight: 320)
                    sessionDetail
                        .frame(minHeight: 260, maxHeight: .infinity)
                }
            } else {
                HSplitView {
                    sessionSidebar
                        .frame(minWidth: 200, idealWidth: 260, maxWidth: 420)
                    sessionDetail
                        .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
    }

    // Controls

    private var archiveBanner: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "archivebox")
            Text("Backup “\(archiveName)” (read-only)")
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button("Close Backup") { closeArchive() }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .background(.blue.opacity(0.1))
    }

    private var controlBar: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Toggle(isOn: Binding(
                get: { isRecording },
                set: { viewModel.opcuaService.persistToDatabase = $0 })) {
                Text("Record Session")
            }
            .toggleStyle(.switch)
            .help("Record data changes, events, writes, method calls and connection events of the current connection")

            Toggle("Record only marked nodes", isOn: Binding(
                get: { recordOnlyMarked },
                set: { viewModel.opcuaService.logOnlyMarkedNodes = $0 }))
                .toggleStyle(.checkbox)
                .help("When on, only data changes of nodes marked with Log Changes are stored. Events, writes and method calls are always recorded.")

            Spacer(minLength: DesignTokens.Spacing.md)

            Button {
                showNoteSheet = true
            } label: {
                Label("Note…", systemImage: "note.text.badge.plus")
            }
            .disabled(activeSession == nil)
            .help(activeSession == nil
                  ? Text("Notes can be added while a session is being recorded")
                  : Text("Add a note to the session being recorded"))

            Menu {
                Button("Back Up Database…", systemImage: "externaldrive.badge.checkmark") {
                    Task { await SessionDatabaseBackup.run(database: .shared, activity: activity) }
                }
                Divider()
                Button("Open Backup…", systemImage: "archivebox") { openArchive() }
                Button("Restore from Backup…", systemImage: "clock.arrow.circlepath") {
                    pendingRestore = SessionDatabaseBackup.chooseBackup(
                        title: String(localized: "Restore History"), prompt: String(localized: "Restore"))
                }
            } label: {
                Label("Backup", systemImage: "externaldrive.badge.checkmark")
            }
            .fixedSize()
            .disabled(activity.isRunning)
            .help("Back up, open or restore the local history database")
        }
        .controlSize(.small)
        .disabled(isArchive)
    }

    // Sidebar

    private var sessionSidebar: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(sessions) { session in
                    SessionRow(session: session)
                        .tag(session.id)
                }
                if sessions.count < totalSessions {
                    Button {
                        sessionLimit += Self.sessionPageSize
                        Task { await reloadSessions() }
                    } label: {
                        Label("Load More Sessions", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.borderless)
                    .selectionDisabled()
                }
            }
            .contextMenu(forSelectionType: Int64.self) { ids in
                sessionMenu(ids)
            }
            .overlay {
                if sessions.isEmpty {
                    ContentUnavailableView(
                        "No Sessions",
                        systemImage: "externaldrive.badge.timemachine",
                        description: Text("Every connection is recorded as a session while recording is on."))
                }
            }

            Divider()

            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "internaldrive")
                    .accessibilityHidden(true)
                if let stats {
                    Text(stats.fileSizeFormatted)
                        .monospacedDigit()
                        .help(Text("\(stats.databasePath)\nIn use: \(ByteCountFormatter.string(fromByteCount: stats.usedBytes, countStyle: .memory)), free inside the file: \(ByteCountFormatter.string(fromByteCount: stats.freeBytes, countStyle: .memory))"))
                }
                if sessions.count < totalSessions {
                    Text("\(sessions.count) of \(totalSessions) sessions")
                        .monospacedDigit()
                } else {
                    Text("\(totalSessions) sessions")
                        .monospacedDigit()
                }
                Spacer()
                if !isArchive {
                    Button {
                        showStorage = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .buttonStyle(.borderless)
                    .help("History storage: retention, cleanup and optimize")
                    .accessibilityLabel(Text("History storage"))
                    .popover(isPresented: $showStorage) { storagePopover }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .controlSize(.small)
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.xs + 2)
        }
    }

    private var storagePopover: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Form {
                HistoryRetentionSettingsView(database: .shared, activity: activity) {
                    Task { await reloadSessions() }
                }
            }
            .formStyle(.grouped)
            HStack {
                if let stats {
                    Text("\(stats.fileSizeFormatted) on disk")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                DatabaseOptimizeButton(database: .shared, activity: activity) {
                    Task { await reloadSessions() }
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.bottom, DesignTokens.Spacing.md)
        }
        .frame(width: 440)
    }

    @ViewBuilder
    private func sessionMenu(_ ids: Set<Int64>) -> some View {
        let chosen = sessions.filter { ids.contains($0.id) }
        if chosen.count == 1, let session = chosen.first {
            if !isArchive {
                Button("Rename…", systemImage: "pencil") { editingSession = session }
            }
            Group {
                Button("Export as CSV…", systemImage: "tablecells") { export(session, format: .csv) }
                Button("Export as CSV for Excel…", systemImage: "tablecells.badge.ellipsis") {
                    export(session, format: .csv, excel: true)
                }
                Button("Export as JSON…", systemImage: "curlybraces") { export(session, format: .json) }
            }
            .disabled(activity.isRunning)
        }
        if !isArchive, !chosen.isEmpty {
            Divider()
            let deletable = chosen.filter { !$0.isActive }
            Button(deletable.count > 1 ? "Delete \(deletable.count) Sessions…" : "Delete…",
                   systemImage: "trash", role: .destructive) { pendingDelete = deletable }
                .disabled(deletable.isEmpty || activity.isRunning)
        }
    }

    // Detail

    @ViewBuilder
    private var sessionDetail: some View {
        if let session = selectedSession {
            VStack(spacing: 0) {
                sessionHeader(session)
                    .padding(DesignTokens.Spacing.lg)
                Divider()
                timelineFilterBar
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .padding(.vertical, DesignTokens.Spacing.sm)
                Divider()
                VSplitView {
                    timelineTable
                        .frame(minHeight: 160)
                    if let entry = entries.first(where: { $0.id == selectedEntryId }) {
                        SessionEntryDetailView(entry: entry)
                            .frame(minHeight: 120, idealHeight: 220)
                    }
                }
            }
        } else if selection.count > 1 {
            ContentUnavailableView {
                Label("\(selection.count) Sessions Selected", systemImage: "square.stack")
            } description: {
                Text("Select a single session to see its timeline.")
            } actions: {
                if !isArchive {
                    Button("Delete Sessions…", role: .destructive) {
                        pendingDelete = sessions.filter { selection.contains($0.id) && !$0.isActive }
                    }
                    .disabled(activity.isRunning)
                }
            }
        } else {
            ContentUnavailableView(
                "No Session Selected",
                systemImage: "list.bullet.rectangle",
                description: Text("Select a session to see everything recorded in it."))
        }
    }

    private func sessionHeader(_ session: StoredSession) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            sessionTitleRow(session)
                .controlSize(.small)

            if session.hasCustomName {
                Text(verbatim: session.endpointUrl)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignTokens.Spacing.md) { sessionTimes(session) }
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) { sessionTimes(session) }
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            if let notes = session.notes, !notes.isEmpty {
                Text(verbatim: notes)
                    .font(.callout)
                    .textSelection(.enabled)
                    .padding(.top, DesignTokens.Spacing.xxs)
            }

            SessionCountsView(session: session)
                .padding(.top, DesignTokens.Spacing.xxs)
        }
    }

    /// The title (often a long endpoint URL) is shortened first; the
    /// buttons fold into one menu only when they don't fit on their own
    /// beside the shortest title (narrow timeline, German labels).
    private func sessionTitleRow(_ session: StoredSession) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Text(verbatim: SessionRow.title(of: session))
                .font(.title3.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(minWidth: 120, alignment: .leading)
                .help(SessionRow.title(of: session))
            if session.isActive {
                Badge(text: "Recording", color: .green)
                    .fixedSize()
            } else if session.wasInterrupted {
                Badge(text: "Interrupted", color: .orange, style: .subtle)
                    .fixedSize()
                    .help("The app ended while this session was recorded.")
            }
            Spacer(minLength: DesignTokens.Spacing.md)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignTokens.Spacing.sm) { sessionActionButtons(session) }
                sessionActionsMenu(session)
            }
            .layoutPriority(1)
        }
    }

    @ViewBuilder
    private func sessionActionButtons(_ session: StoredSession) -> some View {
        if !isArchive {
            Button {
                editingSession = session
            } label: {
                Label("Rename…", systemImage: "pencil")
            }
            .fixedSize()
        }
        Menu {
            exportButtons(session)
        } label: {
            Label("Export", systemImage: "square.and.arrow.up")
        }
        .fixedSize()
        .disabled(activity.isRunning)
        if !isArchive {
            Button(role: .destructive) {
                pendingDelete = [session]
            } label: {
                Label("Delete…", systemImage: "trash")
            }
            .fixedSize()
            .disabled(session.isActive)
            .help(deleteHelp(session))
        }
    }

    private func sessionActionsMenu(_ session: StoredSession) -> some View {
        Menu {
            if !isArchive {
                Button("Rename…", systemImage: "pencil") { editingSession = session }
            }
            Menu("Export", systemImage: "square.and.arrow.up") {
                exportButtons(session)
            }
            .disabled(activity.isRunning)
            if !isArchive {
                Divider()
                Button("Delete…", systemImage: "trash", role: .destructive) { pendingDelete = [session] }
                    .disabled(session.isActive)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Rename, export or delete the session")
        .accessibilityLabel(Text("Actions"))
    }

    @ViewBuilder
    private func exportButtons(_ session: StoredSession) -> some View {
        Button("CSV…") { export(session, format: .csv) }
        Button("CSV for Excel…") { export(session, format: .csv, excel: true) }
        Button("JSON…") { export(session, format: .json) }
    }

    private func deleteHelp(_ session: StoredSession) -> Text {
        session.isActive
            ? Text("The session being recorded can't be deleted. Stop recording or disconnect first.")
            : Text("Delete this session and everything recorded in it")
    }

    @ViewBuilder
    private func sessionTimes(_ session: StoredSession) -> some View {
        Text("Started \(session.startedAt, format: .dateTime.year().month(.abbreviated).day().hour().minute().second())")
            .lineLimit(1)
        if let end = session.endedAt {
            Text("Ended \(end, format: .dateTime.year().month(.abbreviated).day().hour().minute().second())")
                .lineLimit(1)
        }
        HStack(spacing: DesignTokens.Spacing.xs) {
            Text("Duration")
            SessionDurationText(session: session)
        }
        .lineLimit(1)
    }

    private var timelineFilterBar: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    ForEach(SessionEntry.Kind.allCases, id: \.self) { kind in
                        Toggle(isOn: Binding(
                            get: { kinds.contains(kind) },
                            set: { on in
                                if on { kinds.insert(kind) } else { kinds.remove(kind) }
                            })) {
                            Label(SessionKindStyle.title(kind), systemImage: SessionKindStyle.icon(kind))
                        }
                        .toggleStyle(.button)
                        .tint(SessionKindStyle.color(kind))
                    }
                    if kinds.count < SessionEntry.Kind.allCases.count {
                        Button("Show All") { kinds = Set(SessionEntry.Kind.allCases) }
                            .buttonStyle(.borderless)
                    }
                }
            }
            Button {
                jumpPickerDate = jumpDate ?? selectedSession?.endedAt ?? Date()
                showJumpPicker = true
            } label: {
                Label(jumpDate == nil ? "Go to Time…" : "Time Set", systemImage: "clock.arrow.circlepath")
            }
            .help("Show the timeline up to a point in time")
            .popover(isPresented: $showJumpPicker) { jumpPopover }
            SearchField(text: $searchText, placeholder: "Search whole session")
                .frame(minWidth: 140, maxWidth: 220)
                .help("Searches every entry of the session, not only the loaded ones. 0x… or Good also match status codes.")
        }
        .controlSize(.small)
    }

    private var jumpPopover: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            Text("Show Entries Up To")
                .font(.headline)
            DatePicker("Time", selection: $jumpPickerDate, displayedComponents: [.date, .hourAndMinute])
                .labelsHidden()
            HStack {
                if jumpDate != nil {
                    Button("Back to Newest") {
                        jumpDate = nil
                        showJumpPicker = false
                        reloadEntries()
                    }
                }
                Spacer()
                Button("Go") {
                    // Include the whole chosen minute.
                    jumpDate = jumpPickerDate.addingTimeInterval(59.999)
                    showJumpPicker = false
                    reloadEntries()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(width: 300)
    }

    private var timelineTable: some View {
        VStack(spacing: 0) {
            // The minimum widths add up to less than the narrowest timeline
            // (380 pt), so no column is pushed out of sight.
            Table(entries, selection: $selectedEntryId) {
                TableColumn("Time") { entry in
                    Text(entry.timestamp, format: .dateTime.hour().minute().second().secondFraction(.fractional(3)))
                        .monospacedDigit()
                        .lineLimit(1)
                        .help(Self.timeHelp(entry))
                }
                .width(min: 80, ideal: 110)

                TableColumn("Kind") { entry in
                    Label(SessionKindStyle.entryTitle(entry.kind), systemImage: SessionKindStyle.icon(entry.kind))
                        .foregroundStyle(SessionKindStyle.color(entry.kind))
                        .lineLimit(1)
                }
                .width(min: 60, ideal: 130)

                TableColumn("Node") { entry in
                    Text(verbatim: entry.nodeId)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(entry.nodeId)
                }
                .width(min: 50, ideal: 150)

                TableColumn("Title") { entry in
                    Text(verbatim: entry.title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(entry.title)
                }
                .width(min: 50, ideal: 180)

                TableColumn("Value") { entry in
                    Text(verbatim: SessionKindStyle.valueText(entry))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(entry.value)
                }
                .width(min: 60, ideal: 200)

                TableColumn("Status") { entry in
                    Text(verbatim: SessionKindStyle.statusText(entry))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .width(min: 44, ideal: 90)
            }
            .overlay {
                if entries.isEmpty {
                    if isLoadingEntries {
                        ProgressView()
                    } else if !searchText.isEmpty {
                        ContentUnavailableView.search(text: searchText)
                    } else {
                        ContentUnavailableView(
                            "No Entries",
                            systemImage: "tray",
                            description: Text("Nothing of the selected kinds was recorded in this session."))
                    }
                }
            }
            timelineFooter
        }
    }

    @ViewBuilder
    private var timelineFooter: some View {
        if hasOlderEntries || showsOlderPages || jumpDate != nil {
            HStack(spacing: DesignTokens.Spacing.sm) {
                if let jumpDate {
                    Text("Up to \(jumpDate, format: .dateTime.month(.abbreviated).day().hour().minute())")
                } else if showsOlderPages && selectedSession?.isActive == true {
                    Text("Live updates paused while older entries are shown.")
                }
                Text("\(entries.count) entries loaded")
                    .monospacedDigit()
                Spacer()
                if showsOlderPages || jumpDate != nil {
                    Button("Show Newest") {
                        jumpDate = nil
                        reloadEntries()
                    }
                }
                if hasOlderEntries {
                    Button("Load Older") { Task { await loadOlderEntries() } }
                        .disabled(isLoadingEntries)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .controlSize(.small)
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.xs)
        }
    }

    // Data

    private func reloadSessions(includeStats: Bool = true) async {
        sessionsRequest += 1
        let request = sessionsRequest
        let db = database
        let loaded = await db.getSessions(limit: sessionLimit)
        let total = await db.countSessions()
        guard request == sessionsRequest, db === database else { return }
        sessions = loaded
        totalSessions = total
        selection = SessionSelection.next(current: selection, previousActive: nil, newActive: activeSession?.id,
                                          available: loaded.map(\.id))
        if includeStats {
            stats = await db.getDatabaseStats(includeCounts: false)
            if !isArchive { health = await db.currentHealth() }
        }
    }

    /// Connect, disconnect or the recording switch changed: wait until the
    /// service has opened/closed its session (instead of a fixed delay), then
    /// follow the new recording if the old one or nothing was selected.
    private func followRecordingChange() async {
        guard !isArchive else { return }
        let previous = lastActiveSessionId
        for _ in 0..<25 {
            if viewModel.opcuaService.recordingSessionId != previous { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        // The session row is closed asynchronously after the id is cleared.
        try? await Task.sleep(for: .milliseconds(150))
        await reloadSessions()
        let newActive = activeSession?.id
        selection = SessionSelection.next(current: selection, previousActive: previous, newActive: newActive,
                                          available: sessions.map(\.id))
        lastActiveSessionId = newActive
    }

    private func loadEntries() async {
        entriesRequest += 1
        showsOlderPages = false
        guard let id = selectedSessionId else {
            entries = []
            hasOlderEntries = false
            isLoadingEntries = false
            return
        }
        let request = entriesRequest
        isLoadingEntries = true
        let readAt = Date()
        let loaded = await database.getSessionEntries(id, kinds: kinds, limit: Self.timelinePageSize,
                                                      search: searchText, until: jumpDate)
        // Superseded (its query was stopped, the result may be cut short):
        // the load that replaced it fills the timeline.
        guard !Task.isCancelled, request == entriesRequest else { return }
        isLoadingEntries = false
        guard id == selectedSessionId else { return }
        entries = loaded
        hasOlderEntries = loaded.count >= Self.timelinePageSize
        entriesReadAt = readAt
    }

    private func loadOlderEntries() async {
        guard let id = selectedSessionId, let cursor = entries.last?.cursor else { return }
        refreshTask?.cancel()
        entriesRequest += 1
        let request = entriesRequest
        isLoadingEntries = true
        let older = await database.getSessionEntries(id, kinds: kinds, limit: Self.timelinePageSize,
                                                     search: searchText, after: cursor)
        guard request == entriesRequest, id == selectedSessionId else { return }
        isLoadingEntries = false
        entries += older
        showsOlderPages = true
        hasOlderEntries = older.count >= Self.timelinePageSize
    }

    /// Starts a timeline load and cancels the one still running, so a
    /// search that was typed over stops in the database instead of keeping
    /// recording waiting. `delay` debounces typing.
    @discardableResult
    private func reloadEntries(after delay: Duration? = nil) -> Task<Void, Never> {
        entriesTask?.cancel()
        refreshTask?.cancel()
        let task = Task {
            if let delay {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            await loadEntries()
        }
        entriesTask = task
        return task
    }

    /// Loads the timeline and keeps it current while the session records.
    /// Only the selected session is refreshed, never the whole list. Every
    /// load runs as a task a new search or filter cancels (and with it its
    /// query), so the refresh never holds up the recording.
    private func followSelectedSession() async {
        selectedEntryId = nil
        jumpDate = nil
        await awaitCancellable(reloadEntries())
        while !Task.isCancelled, selectedSession?.isActive == true {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let id = selectedSessionId else { return }
            if let fresh = await database.getSession(id), let index = sessions.firstIndex(where: { $0.id == id }) {
                sessions[index] = fresh
            }
            // A search or filter still loading shows the newest rows itself.
            guard !showsOlderPages, jumpDate == nil, !isLoadingEntries else { continue }
            let refresh = Task { await refreshEntries(id) }
            refreshTask = refresh
            await awaitCancellable(refresh)
        }
    }

    /// Waits for `task` and cancels it when the waiting task is cancelled
    /// (another session selected, view closed).
    private func awaitCancellable(_ task: Task<Void, Never>) async {
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Brings the timeline of the recording session up to date without the
    /// loading indicator. With a search only the rows recorded since the
    /// last read are searched, not the whole session again every time.
    private func refreshEntries(_ id: Int64) async {
        let request = entriesRequest
        let readAt = Date()
        let pageSize = Self.timelinePageSize
        if !searchText.trimmingCharacters(in: .whitespaces).isEmpty, let lastRead = entriesReadAt {
            let fresh = await database.getSessionEntries(id, kinds: kinds, limit: pageSize, search: searchText,
                                                         until: lastRead.addingTimeInterval(-SessionTimelineMerge.lookback),
                                                         ascending: true)
            guard !Task.isCancelled, request == entriesRequest, id == selectedSessionId else { return }
            // Fewer than a page since the last read: merge. Otherwise the
            // newest page is read in full below (plenty of matches, so fast).
            if fresh.count < pageSize {
                let merged = SessionTimelineMerge.merge(fresh, into: entries, limit: pageSize)
                entries = merged.entries
                if merged.truncated { hasOlderEntries = true }
                entriesReadAt = readAt
                return
            }
        }
        let loaded = await database.getSessionEntries(id, kinds: kinds, limit: pageSize, search: searchText)
        guard !Task.isCancelled, request == entriesRequest, id == selectedSessionId else { return }
        entries = loaded
        hasOlderEntries = loaded.count >= pageSize
        entriesReadAt = readAt
    }

    private func addNote(_ text: String) async {
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return }
        guard let session = activeSession?.id else { return }
        if await DatabaseManager.shared.saveLogEntry(category: .note, message: note, session: session) {
            ToastManager.shared.success(String(localized: "Note added to the session"))
        } else {
            await reportFailure(String(localized: "Note could not be saved"))
        }
        await reloadSessions()
        reloadEntries()
    }

    private func delete(_ targets: [StoredSession]) async {
        let ids = targets.filter { !$0.isActive }.map(\.id)
        guard !ids.isEmpty else { return }
        startActivity(String(localized: "Deleting sessions…")) { running in
            var deleted = 0
            for (index, id) in ids.enumerated() {
                if await DatabaseManager.shared.deleteSession(id) { deleted += 1 }
                running.update(fraction: Double(index + 1) / Double(ids.count))
            }
            selection.subtract(ids)
            await reloadSessions()
            if deleted == ids.count {
                ToastManager.shared.success(deleted == 1 ? String(localized: "Session deleted")
                                                         : String(localized: "\(deleted) sessions deleted"))
            } else {
                await reportFailure(String(localized: "Not every session could be deleted"))
            }
        }
    }

    /// Starts a history task; while another one runs (export, backup,
    /// optimize) the request is not dropped silently.
    private func startActivity(_ title: String, cancellable: Bool = false,
                               _ work: @escaping @MainActor (HistoryActivity) async -> Void) {
        if !activity.run(title, cancellable: cancellable, work) { _ = reportBusy() }
    }

    /// True (with a notice) while another history task runs.
    private func reportBusy() -> Bool {
        guard activity.isRunning else { return false }
        ToastManager.shared.info(String(localized: "Another history task is running"),
                                 message: String(localized: "Try again when \"\(activity.title)\" has finished."))
        return true
    }

    private func reportFailure(_ title: String) async {
        let health = await database.currentHealth()
        ToastManager.shared.error(title, message: health.lastError?.localizedDescription)
    }

    /// Asks for the file first, then streams the export with progress and
    /// cancel; the session is never held in memory as a whole.
    private func export(_ session: StoredSession, format: SessionExportFormat, excel: Bool = false) {
        guard !reportBusy() else { return }
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Session")
        panel.allowedContentTypes = [format == .csv ? .commaSeparatedText : .json]
        panel.nameFieldStringValue = "iOPCPlayer-Session-\(session.id)-\(session.startedAt.formatted(.iso8601.year().month().day()))"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let db = database
        startActivity(String(localized: "Exporting session…"), cancellable: true) { running in
            do {
                let count = try await db.exportSession(session.id, format: format, excelCompatible: excel, to: url) { written, total in
                    Task { @MainActor in
                        running.update(fraction: total > 0 ? Double(written) / Double(total) : nil,
                                       detail: "\(written.formatted()) / \(total.formatted())")
                    }
                }
                ToastManager.shared.success(String(localized: "Session exported"),
                                            message: String(localized: "\(count) entries in \(url.lastPathComponent)"))
            } catch is CancellationError {
                ToastManager.shared.info(String(localized: "Export cancelled"))
            } catch {
                ToastManager.shared.error(String(localized: "Export failed"), message: error.localizedDescription)
            }
        }
    }

    // Backups

    private func openArchive() {
        guard let url = SessionDatabaseBackup.chooseBackup(title: String(localized: "Open Backup"),
                                                           prompt: String(localized: "Open")) else { return }
        startActivity(String(localized: "Opening backup…")) { _ in
            do {
                let opened = try await DatabaseManager.openArchive(at: url)
                if let previous = archive { await previous.discardArchive() }
                archive = opened
                archiveName = url.lastPathComponent
                selection = []
                sessionLimit = Self.sessionPageSize
                await reloadSessions()
            } catch {
                ToastManager.shared.error(String(localized: "Backup could not be opened"), message: error.localizedDescription)
            }
        }
    }

    private func closeArchive() {
        guard let archive else { return }
        self.archive = nil
        archiveName = ""
        selection = []
        Task {
            await archive.discardArchive()
            await reloadSessions()
        }
    }

    private func restore(from url: URL) {
        startActivity(String(localized: "Restoring history…")) { _ in
            do {
                let result = try await DatabaseManager.shared.restore(from: url)
                var message = String(localized: "The previous history was saved as \(result.safetyCopy.lastPathComponent).")
                if result.automaticCleanupTurnedOff {
                    message += " " + String(localized: "Automatic cleanup was turned off to keep the restored history.")
                }
                ToastManager.shared.success(String(localized: "History restored"), message: message)
                selection = []
                await reloadSessions()
            } catch {
                ToastManager.shared.error(String(localized: "Restore failed"), message: error.localizedDescription)
            }
        }
    }
}
// Rows

private struct SessionRow: View {
    let session: StoredSession

    static func title(of session: StoredSession) -> String {
        session.hasCustomName ? (session.name ?? "") : session.endpointUrl
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: DesignTokens.Spacing.xs + 2) {
                Text(verbatim: Self.title(of: session))
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if session.isActive {
                    Badge(text: "Recording", color: .green)
                } else if session.wasInterrupted {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .help("The app ended while this session was recorded.")
                        .accessibilityLabel(Text("Interrupted"))
                }
            }
            if session.hasCustomName {
                Text(verbatim: session.endpointUrl)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack(spacing: DesignTokens.Spacing.xs) {
                Text(session.startedAt, format: .dateTime.year().month(.abbreviated).day().hour().minute())
                Text(verbatim: "·")
                    .accessibilityHidden(true)
                SessionDurationText(session: session)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            SessionCountsView(session: session)
        }
        .padding(.vertical, DesignTokens.Spacing.xxs)
    }
}

private struct SessionDurationText: View {
    let session: StoredSession

    var body: some View {
        if session.isActive {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(verbatim: Self.format(context.date.timeIntervalSince(session.startedAt)))
                    .monospacedDigit()
            }
        } else if let end = session.endedAt {
            Text(verbatim: Self.format(end.timeIntervalSince(session.startedAt)))
                .monospacedDigit()
        } else {
            Text("Not closed")
                .help("The app ended before this session was closed.")
        }
    }

    static func format(_ seconds: TimeInterval) -> String {
        Duration.seconds(max(0, seconds.rounded()))
            .formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    }
}

private struct SessionCountsView: View {
    let session: StoredSession

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            count(session.dataChangeCount, icon: "waveform.path.ecg", label: "Data changes")
            count(session.eventCount, icon: "bell", label: "Events")
            count(session.methodCallCount, icon: "function", label: "Method calls")
            count(session.writeCount, icon: "square.and.pencil", label: "Writes")
            count(session.logCount, icon: "text.bubble", label: "Log entries")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private func count(_ value: Int, icon: String, label: LocalizedStringKey) -> some View {
        HStack(spacing: DesignTokens.Spacing.xxs) {
            Image(systemName: icon)
            Text(value, format: .number)
                .monospacedDigit()
        }
        .help(Text(label))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(value, format: .number))
    }
}

// Entry detail

private struct SessionEntryDetailView: View {
    let entry: SessionEntry

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Label(SessionKindStyle.entryTitle(entry.kind), systemImage: SessionKindStyle.icon(entry.kind))
                        .foregroundStyle(SessionKindStyle.color(entry.kind))
                        .font(.headline)
                    Text(entry.timestamp, format: .dateTime.year().month(.abbreviated).day().hour().minute().second().secondFraction(.fractional(3)))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(copyText, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("Copy entry")
                    .accessibilityLabel(Text("Copy entry"))
                }

                Grid(alignment: .leading, horizontalSpacing: DesignTokens.Spacing.md, verticalSpacing: DesignTokens.Spacing.xs) {
                    if !entry.nodeId.isEmpty {
                        row(SessionKindStyle.nodeLabel(entry.kind), entry.nodeId, monospaced: true)
                    }
                    if !entry.title.isEmpty {
                        row(SessionKindStyle.titleLabel(entry.kind), entry.title)
                    }
                    if !entry.value.isEmpty {
                        row(SessionKindStyle.valueLabel(entry.kind), entry.value)
                    }
                    let status = SessionKindStyle.statusText(entry)
                    if !status.isEmpty {
                        row(SessionKindStyle.statusLabel(entry.kind), status)
                    }
                    // The timeline shows when the client received the entry;
                    // the server's own time can differ (clock offset, buffering).
                    if let source = entry.sourceTimestamp, abs(source.timeIntervalSince(entry.timestamp)) >= 0.001 {
                        row("Server time", source.formatted(.dateTime.year().month(.abbreviated).day().hour().minute().second().secondFraction(.fractional(3))))
                    }
                }
                .font(.callout)

                if !entry.extra.isEmpty {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        Text(SessionKindStyle.extraLabel(entry.kind))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(verbatim: Self.prettyJSON(entry.extra))
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(DesignTokens.Spacing.sm)
                            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.sm))
                    }
                }
            }
            .padding(DesignTokens.Spacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ label: LocalizedStringKey, _ value: String, monospaced: Bool = false) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            Text(verbatim: value)
                .font(monospaced ? .callout.monospaced() : .callout)
                .textSelection(.enabled)
        }
    }

    private var copyText: String {
        var fields: [String: String] = [
            "timestamp": HistoryTimestamp.string(from: entry.timestamp), "kind": entry.kind.rawValue,
            "nodeId": entry.nodeId, "title": entry.title, "value": entry.value,
            "status": entry.status, "extra": entry.extra
        ]
        if let source = entry.sourceTimestamp { fields["sourceTimestamp"] = HistoryTimestamp.string(from: source) }
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys]) else {
            return entry.value
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Pretty-prints JSON (event fields, arguments); other text stays as is.
    static func prettyJSON(_ text: String) -> String {
        guard let first = text.first, first == "{" || first == "[",
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return text }
        return String(decoding: data, as: UTF8.self)
    }
}

// Sheets

private struct SessionRenameSheet: View {
    let session: StoredSession
    let onSave: (String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var notes: String

    init(session: StoredSession, onSave: @escaping (String, String) -> Void) {
        self.session = session
        self.onSave = onSave
        _name = State(initialValue: session.name ?? "")
        _notes = State(initialValue: session.notes ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            Text("Rename Session")
                .font(.title3.weight(.semibold))
            Text(verbatim: session.endpointUrl)
                .font(.callout)
                .foregroundStyle(.secondary)
            Form {
                TextField("Name", text: $name, prompt: Text("e.g. Commissioning line 2"))
                LabeledContent("Notes") {
                    TextEditor(text: $notes)
                        .font(.body)
                        .frame(minHeight: 90)
                        .accessibilityLabel(Text("Notes"))
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(name.trimmingCharacters(in: .whitespacesAndNewlines),
                           notes.trimmingCharacters(in: .whitespacesAndNewlines))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(DesignTokens.Spacing.xl)
        .frame(width: 460)
    }
}

private struct SessionNoteSheet: View {
    let onAdd: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    private var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            Text("Add Note")
                .font(.title3.weight(.semibold))
            Text("The note is stored with a timestamp in the session being recorded.")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 120)
                .scrollContentBackground(.hidden)
                .padding(DesignTokens.Spacing.xs)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.sm))
                .accessibilityLabel(Text("Note"))
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add Note") {
                    onAdd(text)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(isEmpty)
            }
        }
        .padding(DesignTokens.Spacing.xl)
        .frame(width: 440)
    }
}

// Presentation of entry kinds

enum SessionKindStyle {
    /// Plural names of the filter chips.
    static func title(_ kind: SessionEntry.Kind) -> LocalizedStringKey {
        switch kind {
        case .dataChange: return "Data Changes"
        case .event: return "Events"
        case .methodCall: return "Method Calls"
        case .write: return "Writes"
        case .connection: return "Connection"
        case .subscription: return "Subscriptions"
        case .error: return "Errors"
        case .note: return "Notes"
        }
    }

    /// Name of one entry (Kind column, entry detail).
    static func entryTitle(_ kind: SessionEntry.Kind) -> LocalizedStringKey {
        switch kind {
        case .dataChange: return "Data Change"
        case .event: return "Event"
        case .methodCall: return "Method Call"
        case .write: return "Write Operation"
        case .connection: return "Connection"
        case .subscription: return "Subscription"
        case .error: return "Error"
        case .note: return "Note"
        }
    }

    static func icon(_ kind: SessionEntry.Kind) -> String {
        switch kind {
        case .dataChange: return "waveform.path.ecg"
        case .event: return "bell"
        case .methodCall: return "function"
        case .write: return "square.and.pencil"
        case .connection: return "network"
        case .subscription: return "antenna.radiowaves.left.and.right"
        case .error: return "exclamationmark.triangle"
        case .note: return "note.text"
        }
    }

    static func color(_ kind: SessionEntry.Kind) -> Color {
        switch kind {
        case .dataChange: return .green
        case .event: return .orange
        case .methodCall: return .purple
        case .write: return .blue
        case .connection: return .teal
        case .subscription: return .indigo
        case .error: return .red
        case .note: return .secondary
        }
    }

    static func nodeLabel(_ kind: SessionEntry.Kind) -> LocalizedStringKey {
        switch kind {
        case .event: return "Source"
        case .methodCall: return "Method"
        default: return "Node"
        }
    }

    static func titleLabel(_ kind: SessionEntry.Kind) -> LocalizedStringKey {
        switch kind {
        case .event: return "Event Type"
        case .methodCall: return "Method Name"
        case .dataChange, .write: return "Name"
        default: return "Message"
        }
    }

    static func valueLabel(_ kind: SessionEntry.Kind) -> LocalizedStringKey {
        switch kind {
        case .event: return "Message"
        case .methodCall: return "Inputs"
        case .dataChange, .write: return "Value"
        default: return "Details"
        }
    }

    static func statusLabel(_ kind: SessionEntry.Kind) -> LocalizedStringKey {
        kind == .event ? "Severity" : "Status"
    }

    static func extraLabel(_ kind: SessionEntry.Kind) -> LocalizedStringKey {
        switch kind {
        case .event: return "Event Fields"
        case .methodCall: return "Outputs"
        case .dataChange, .write: return "Data Type"
        default: return "Details"
        }
    }

    /// Values of data changes and writes in the user's number and date
    /// format (their data type is in `extra`); the raw text stays in the
    /// tooltip, the entry detail and the export.
    static func valueText(_ entry: SessionEntry) -> String {
        switch entry.kind {
        case .dataChange, .write: return HistoryValueText.display(entry.value, dataType: entry.extra)
        default: return entry.value
        }
    }

    /// Data changes store the numeric status code.
    static func statusText(_ entry: SessionEntry) -> String {
        guard entry.kind == .dataChange, let code = UInt32(entry.status) else { return entry.status }
        return code == 0 ? String(localized: "Good") : String(format: "0x%08X", code)
    }
}

private extension StoredSession {
    var hasCustomName: Bool {
        !(name ?? "").trimmingCharacters(in: .whitespaces).isEmpty
    }
}
