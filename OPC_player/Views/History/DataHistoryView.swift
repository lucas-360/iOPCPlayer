//
//  DataHistoryView.swift
//  OPC_player
//
//  View for browsing historical data from the local database
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DataHistoryView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState
    @Environment(ConnectionPool.self) private var pool
    @State private var selectedTab = 0
    @State private var events: [StoredEvent] = []
    @State private var dataChanges: [StoredDataChange] = []
    @State private var connections: [StoredConnection] = []
    @State private var methodCalls: [StoredMethodCall] = []
    @State private var searchText = ""
    @State private var serverFilter: String?
    @State private var recordedServers: [String] = []
    @State private var isLoading = false
    @State private var hasMoreRows = false
    @State private var loadRequest = 0
    /// The Local DB load started last; a new filter or search cancels it,
    /// which also stops its query in the database.
    @State private var loadTask: Task<Void, Never>?
    /// Height of the request form's content; its pane is never taller.
    @State private var requestFormHeight: CGFloat = 220
    @State private var selectedDataChanges: Set<StoredDataChange.ID> = []
    @State private var nodeHistory: NodeHistoryRequest?
    /// Mirror of OPCUAService.persistToDatabase (not observable on its own).
    @State private var isRecording = true
    @State private var sessionsReloadToken = 0

    // OPC UA Server History (HistoryRead raw / processed / events)
    @State private var historySource: HistorySource = .localDB
    @State private var serverHistory: [OPCUADataValue] = []
    /// Sorted for display: by time, events without a Time field last.
    @State private var serverHistoryEvents: [OPCUAEvent] = []
    @State private var historyMode: HistoryMode = .raw
    @State private var historyNodeId: String = ""
    @State private var historyAggregate: HistoryAggregate = .average
    @State private var historyInterval: ServerHistoryInterval = .automatic
    /// Nodes handed over together (e.g. several monitored items); a picker
    /// switches between them.
    @State private var requestedNodes: [RequestedNode] = []
    @State private var pendingDeleteValue: HistoryDeleteValueRequest?
    @State private var historyPreset: HistoryPreset = .hour
    /// The window ends at the moment of reading (default), so a view opened
    /// hours ago never misses the newest values.
    @State private var historyEndIsNow = true
    @State private var historyStart: Date = Calendar.current.date(byAdding: .hour, value: -1, to: Date()) ?? Date()
    @State private var historyEnd: Date = Date()
    @State private var historyError: String?
    /// True once a server history read ran, to tell "no data" from "not read yet".
    @State private var didReadServerHistory = false
    @State private var pendingDeleteRange = false
    @State private var showChart = false
    @State private var selectedHistoryRow: Int?
    @State private var historyEdit: HistoryEditRequest?
    @State private var isNodeDropTargeted = false
    @State private var historyReadTask: Task<Void, Never>?
    @State private var isReadingHistory = false
    /// The running read was cancelled by the user (it returns what it has).
    @State private var historyReadCancelled = false
    /// The last read stopped at the per-read limit or was cancelled.
    @State private var serverHistoryMayHaveMore = false
    /// Parameters of the read whose results are shown; "Load More" continues
    /// these, not whatever the form holds at click time.
    @State private var lastServerRead: ServerReadParameters?
    /// Identifies the newest read; a replaced read must not write its results.
    @State private var currentReadToken: UUID?
    /// The read whose results are shown (node, mode, aggregate, range).
    @State private var shownRead: ServerReadParameters?
    /// Bumped on every change of serverHistory (OPCUADataValue is not
    /// Equatable): the chart curve is recomputed only then, not per redraw.
    @State private var serverHistoryRevision = 0
    /// Chart curve of serverHistory at `chartRevision`.
    @State private var chartData: HistoryChartData?
    @State private var chartRevision = -1

    private static let pageSize = 500
    /// Values per HistoryRead; "Load More" continues after the last one.
    private static let maxServerValues: UInt32 = 1000
    /// Values kept in the table at most (memory of a long session).
    private static let maxLoadedServerValues = 100_000

    /// Node + server whose recorded values are shown.
    struct NodeHistoryRequest: Identifiable {
        let nodeId: String
        let displayName: String?
        let endpointUrl: String?
        var id: String { "\(endpointUrl ?? "")|\(nodeId)" }
    }

    struct ServerReadParameters: Equatable {
        let nodeId: OPCUANodeId
        let mode: HistoryMode
        let start: Date
        let end: Date
        /// Processed reads only.
        var aggregate: HistoryAggregate?
        /// Seconds per value of a processed read (0 = whole range).
        var processingInterval: TimeInterval = 0
    }

    /// One node of a hand-over (NavigationState.HistoryRequest).
    struct RequestedNode: Identifiable, Hashable {
        let nodeId: OPCUANodeId
        let displayName: String
        var id: String { nodeId.toString() }
    }

    /// "Delete Value…" waiting for its confirmation.
    struct HistoryDeleteValueRequest: Identifiable {
        let id = UUID()
        let nodeId: OPCUANodeId
        let time: Date
        let valueText: String
    }

    struct HistoryEditRequest: Identifiable {
        let id = UUID()
        let nodeId: OPCUANodeId
        let mode: HistoryValueEditSheet.Mode
        let value: OPCUAVariant?
    }

    enum HistorySource: String, CaseIterable, Identifiable {
        case localDB = "Local DB"
        case sessions = "Sessions"
        case serverHistory = "Server History"
        var id: String { rawValue }

        /// Localized segment label (rawValue stays the English key/id).
        var label: LocalizedStringKey {
            switch self {
            case .localDB:        return "Local DB"
            case .sessions:       return "Sessions"
            case .serverHistory:  return "Server History"
            }
        }
    }

    enum HistoryMode: String, CaseIterable, Identifiable {
        case raw = "Raw Values"
        case processed = "Aggregated"
        case events = "Events"
        var id: String { rawValue }

        /// Localized segment label (rawValue stays the English key/id).
        var label: LocalizedStringKey {
            switch self {
            case .raw:        return "Raw Values"
            case .processed:  return "Aggregated"
            case .events:     return "Events"
            }
        }

        /// Name in the export files.
        var exportName: String {
            switch self {
            case .raw: return "raw"
            case .processed: return "processed"
            case .events: return "events"
            }
        }
    }

    enum HistoryPreset: String, CaseIterable, Identifiable {
        case minutes15, hour, hours8, day, week, custom
        var id: Self { self }

        var label: LocalizedStringKey {
            switch self {
            case .minutes15: return "Last 15 Minutes"
            case .hour: return "Last Hour"
            case .hours8: return "Last 8 Hours"
            case .day: return "Last 24 Hours"
            case .week: return "Last 7 Days"
            case .custom: return "Custom Range"
            }
        }

        var duration: TimeInterval? {
            switch self {
            case .minutes15: return 15 * 60
            case .hour: return 3600
            case .hours8: return 8 * 3600
            case .day: return 86_400
            case .week: return 7 * 86_400
            case .custom: return nil
            }
        }
    }

    private var localFilter: LocalHistoryFilter {
        LocalHistoryFilter(search: searchText, endpointUrl: serverFilter)
    }

    private var localTablePicker: some View {
        Picker("View", selection: $selectedTab) {
            Text("Events").tag(0)
            Text("Data Changes").tag(1)
            Text("Connections").tag(2)
            Text("Method Calls").tag(3)
        }
        .pickerStyle(.segmented)
        .fixedSize()
        .labelsHidden()
    }

    private var serverFilterPicker: some View {
        Picker("Server", selection: $serverFilter) {
            Text("All Servers").tag(String?.none)
            ForEach(recordedServers, id: \.self) { server in
                Text(verbatim: server).tag(String?.some(server))
            }
        }
        .fixedSize()
        .help("Show entries of one server only")
    }

    private var localSearchField: some View {
        SearchField(text: $searchText, placeholder: "Search all entries…")
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: DesignTokens.Spacing.sm) {
                // The window title already names the view, so the bar starts
                // with the source picker instead of repeating "History".
                HStack(spacing: DesignTokens.Spacing.md) {
                    Picker("Source", selection: $historySource) {
                        ForEach(HistorySource.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .help("Local DB shows app-recorded events; Sessions groups everything recorded per connection; Server History calls OPC UA HistoryReadRaw on the connected server.")

                    Spacer(minLength: DesignTokens.Spacing.md)

                    // The Sessions pane has its own labeled recording switch.
                    if historySource != .sessions {
                        Toggle(isOn: Binding(
                            get: { isRecording },
                            set: { viewModel.opcuaService.persistToDatabase = $0 }
                        )) {
                            Image(systemName: "externaldrive.badge.timemachine")
                        }
                        .toggleStyle(.button)
                        .help("Record data changes, events, connections and method calls to the local history")
                        .accessibilityLabel(Text("Record data changes, events, connections and method calls to the local history"))
                    }

                    Button {
                        if historySource == .sessions {
                            sessionsReloadToken += 1
                        } else {
                            reloadData()
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isLoading)
                    .help("Reload history")
                    .accessibilityLabel(Text("Reload history"))
                }

                if historySource == .localDB {
                    // One row when it fits; at the minimum window size (and
                    // with German labels) the search field moves to a row of
                    // its own, and with the Data Monitor panel open the server
                    // picker joins it.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: DesignTokens.Spacing.md) {
                            localTablePicker
                            serverFilterPicker
                            Spacer(minLength: DesignTokens.Spacing.md)
                            localSearchField
                                .frame(minWidth: 160, idealWidth: 200, maxWidth: 260)
                        }
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                            HStack(spacing: DesignTokens.Spacing.md) {
                                localTablePicker
                                serverFilterPicker
                                Spacer(minLength: 0)
                            }
                            localSearchField
                        }
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                            localTablePicker
                            HStack(spacing: DesignTokens.Spacing.md) {
                                serverFilterPicker
                                localSearchField
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.md)
            .background(.bar)

            Divider()

            Group {
                if historySource == .serverHistory {
                    serverHistorySection
                } else if historySource == .sessions {
                    SessionHistoryView(reloadToken: sessionsReloadToken)
                } else {
                    VStack(spacing: 0) {
                        switch selectedTab {
                        case 0: eventsTable
                        case 1: dataChangesTable
                        case 2: connectionsTable
                        case 3: methodCallsTable
                        default: EmptyView()
                        }
                        localFooter
                    }
                    .overlay {
                        if isLoading && currentRowCount == 0 { ProgressView() }
                    }
                }
            }
        }
        .task {
            await loadData()
        }
        .onChange(of: selectedTab) { reloadData() }
        .onChange(of: serverFilter) { reloadData() }
        .onChange(of: searchText) { reloadData(after: .milliseconds(300)) }
        // The loaded list belongs to one node and mode; continuing it with
        // another would mix them in the table, the chart and the export.
        .onChange(of: historyNodeId) { forgetServerReadContinuation() }
        .onChange(of: historyMode) { forgetServerReadContinuation() }
        .onChange(of: historyAggregate) { forgetServerReadContinuation() }
        .onChange(of: historyInterval) { forgetServerReadContinuation() }
        // Hand-overs from the browser, the Data Monitor and other panes.
        .onAppear { applyHistoryRequest() }
        .onChange(of: navigationState.historyRequest) { applyHistoryRequest() }
        .onReceive(viewModel.opcuaService.$persistToDatabase) { isRecording = $0 }
        // Tab or connection switch: hand-overs start reads on their own, and
        // nobody sees the result of one that keeps paging in the background.
        .onDisappear {
            cancelServerHistoryRead()
            loadTask?.cancel()
        }
        .sheet(item: $nodeHistory) { request in
            RecordedNodeHistoryView(nodeId: request.nodeId, displayName: request.displayName,
                                    endpointUrl: request.endpointUrl)
        }
        .sheet(item: $historyEdit) { request in
            HistoryValueEditSheet(nodeId: request.nodeId, mode: request.mode, initialValue: request.value,
                                  service: viewModel.opcuaService) {
                startServerHistoryRead()
            }
        }
    }

    private var currentRowCount: Int {
        switch selectedTab {
        case 0: return events.count
        case 1: return dataChanges.count
        case 2: return connections.count
        default: return methodCalls.count
        }
    }

    @ViewBuilder
    private var localFooter: some View {
        if hasMoreRows {
            HStack {
                Text("\(currentRowCount) entries loaded")
                    .monospacedDigit()
                Spacer()
                Button("Load More") { Task { await loadMore() } }
                    .disabled(isLoading)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .controlSize(.small)
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.xs)
        }
    }

    // Server History

    private var historyNodeIsValid: Bool { OPCUANodeId.parse(historyNodeId) != nil }

    /// History updates need a writable session.
    private var canUpdateHistory: Bool { viewModel.isConnected && !viewModel.isReadOnly }

    private var readOnlyHelp: String {
        String(localized: "Read-only connection: inserting, replacing and deleting history is turned off.")
    }

    /// What the result area shows: the last read's kind (the form may
    /// already be set up for the next one).
    private var resultMode: HistoryMode { shownRead?.mode ?? historyMode }

    /// Length of the form's range (presets end now).
    private var formSpan: TimeInterval {
        if let duration = historyPreset.duration, historyEndIsNow { return duration }
        return abs(historyEnd.timeIntervalSince(historyStart))
    }

    private var currentEndpointUrl: String? {
        viewModel.opcuaService.endpointUrl ?? (viewModel.serverUrl.isEmpty ? nil : viewModel.serverUrl)
    }

    /// Request form above, results below in a split: at the minimum window
    /// height both stay usable. The form scrolls when its pane is smaller
    /// than its content (a split doesn't grow the pane when Aggregated adds
    /// rows), while Read History stays pinned below it, always visible.
    private var serverHistorySection: some View {
        VSplitView {
            VStack(spacing: 0) {
                ScrollView(.vertical) {
                    serverRequestForm
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                        .padding(.top, DesignTokens.Spacing.md)
                        .padding(.bottom, DesignTokens.Spacing.sm)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { requestFormHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(minHeight: 56, idealHeight: requestFormHeight, maxHeight: max(requestFormHeight, 56))

                serverRequestActions
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .padding(.bottom, DesignTokens.Spacing.md)
                    .fixedSize(horizontal: false, vertical: true)
            }

            serverResults
                .padding(.top, DesignTokens.Spacing.sm)
                .frame(minHeight: 160, maxHeight: .infinity, alignment: .top)
        }
        .confirmationDialog("Delete history on the server?", isPresented: $pendingDeleteRange, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Task { await deleteHistoryRange() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All raw history of \(historyNodeId) from \(historyStart.formatted(date: .abbreviated, time: .standard)) to \(historyEnd.formatted(date: .abbreviated, time: .standard)) is deleted on the server. This can't be undone.")
        }
        .confirmationDialog("Delete this history value on the server?",
                            isPresented: Binding(get: { pendingDeleteValue != nil },
                                                 set: { if !$0 { pendingDeleteValue = nil } }),
                            titleVisibility: .visible, presenting: pendingDeleteValue) { request in
            Button("Delete Value", role: .destructive) {
                Task { await deleteHistoryValue(request) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text("The value \(request.valueText) of \(request.nodeId.toString()) at \(Self.preciseTime(request.time)) is deleted on the server. This can't be undone.")
        }
    }

    /// The request as label/control rows. A plain grid sized to its content
    /// (a grouped Form scrolls inside itself and draws a second card).
    private var serverRequestForm: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Text("Request")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: DesignTokens.Spacing.md,
                 verticalSpacing: DesignTokens.Spacing.sm) {
                GridRow {
                    formLabel("Mode")
                    Picker("Mode", selection: $historyMode) {
                        ForEach(HistoryMode.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .help("Raw Values reads the stored values; Aggregated lets the server compute one value per interval (HistoryReadProcessed); Events reads the stored events of an event notifier.")
                }

                if requestedNodes.count > 1 {
                    GridRow {
                        formLabel("Opened Nodes")
                        Picker("Opened Nodes", selection: requestedNodeSelection) {
                            ForEach(requestedNodes) { node in
                                Text(verbatim: node.displayName == node.id ? node.id : "\(node.displayName) (\(node.id))")
                                    .tag(node.id)
                            }
                        }
                        .labelsHidden()
                        .help("Nodes opened together; choose the one to read")
                    }
                }

                GridRow {
                    formLabel("NodeId")
                    HStack {
                        TextField("NodeId", text: $historyNodeId,
                                  prompt: Text("e.g. ns=2;s=Demo.Static.Scalar.Double, or drop a node here"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .overlay {
                                if isNodeDropTargeted {
                                    RoundedRectangle(cornerRadius: DesignTokens.Radius.sm)
                                        .stroke(Color.accentColor, lineWidth: 2)
                                }
                            }
                            .onDrop(of: NodeDragPayload.types, isTargeted: $isNodeDropTargeted) { providers in
                                NodeDragPayload.load(providers) { nodes in
                                    if let node = nodes.first { historyNodeId = node.nodeId.toString() }
                                }
                            }
                        // Short label at its full width: the NodeId field gives
                        // way, the button text (long in German) never truncates.
                        Button("Use Selected") {
                            if let node = viewModel.selectedNode { historyNodeId = node.nodeId.toString() }
                        }
                        .fixedSize()
                        .disabled(viewModel.selectedNode == nil)
                        .help("Take the node selected in the address space")
                    }
                }
                if !historyNodeId.isEmpty && !historyNodeIsValid {
                    GridRow {
                        formSpacer
                        Text("This is not a valid NodeId.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                if historyMode == .processed {
                    GridRow {
                        formLabel("Aggregate")
                        // Aggregate names get long (German "Zeitgewichteter
                        // Mittelwert"): stacked, and truncating, when narrow.
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                aggregatePicker.fixedSize()
                                intervalPicker.fixedSize()
                            }
                            VStack(alignment: .leading) {
                                aggregatePicker
                                intervalPicker
                            }
                        }
                    }
                    GridRow {
                        formSpacer
                        Text(verbatim: aggregateSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                GridRow {
                    formLabel("Time Range")
                    HStack {
                        Picker("Time Range", selection: $historyPreset) {
                            ForEach(HistoryPreset.allCases) { Text($0.label).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        if historyPreset != .custom {
                            Toggle("Until now", isOn: $historyEndIsNow)
                                .fixedSize()
                                .help("The range ends at the moment of reading")
                        }
                    }
                }
                if historyPreset == .custom || !historyEndIsNow {
                    GridRow {
                        formLabel("Start")
                        DatePicker("Start", selection: $historyStart)
                            .labelsHidden()
                            .fixedSize()
                    }
                    GridRow {
                        formLabel("End")
                        DatePicker("End", selection: $historyEnd)
                            .labelsHidden()
                            .fixedSize()
                    }
                }
                if historyStart >= historyEnd && (historyPreset == .custom || !historyEndIsNow) {
                    GridRow {
                        formSpacer
                        Text("Start is after End: the server returns the values in reverse order, and the range can't be deleted.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if historyMode == .raw {
                    GridRow {
                        formLabel("Change History", labelsControl: false)
                        changeHistoryControls
                    }
                    if viewModel.isReadOnly {
                        GridRow {
                            formSpacer
                            Label(readOnlyHelp, systemImage: "lock.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Below the scrolling form, so it never scrolls out of sight.
    private var serverRequestActions: some View {
        HStack {
            Spacer()
            if isReadingHistory {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(Text("Reading history"))
                Button("Cancel") { cancelServerHistoryRead() }
                    .help("Stop the read; the values received so far are kept")
            }
            Button("Read History") { startServerHistoryRead() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canStartServerRead)
        }
    }

    /// `labelsControl`: the control beside it carries the same label, so
    /// VoiceOver reads it there only once.
    private func formLabel(_ title: LocalizedStringKey, labelsControl: Bool = true) -> some View {
        Text(title)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.trailing)
            .accessibilityHidden(labelsControl)
    }

    /// Empty label cell of a row that only has a note.
    private var formSpacer: some View {
        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
    }

    private var canStartServerRead: Bool {
        historyNodeIsValid && viewModel.isConnected && !isReadingHistory
    }

    private var serverResults: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            if let err = historyError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .padding(.horizontal, DesignTokens.Spacing.lg)
            }

            if resultMode == .events {
                serverResultsToolbar
                serverEventsTable
                serverHistoryMoreFooter
            } else {
                serverResultsToolbar
                if showChart {
                    // The values' node, not whatever the form holds now.
                    ServerHistoryChart(data: chartRevision == serverHistoryRevision ? chartData : nil,
                                       name: shownNodeName ?? shownRead?.nodeId.toString() ?? historyNodeId)
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                        .padding(.bottom, DesignTokens.Spacing.md)
                } else {
                    serverValuesTable
                }
                serverHistoryMoreFooter
            }
        }
    }

    private var aggregatePicker: some View {
        Picker("Aggregate", selection: $historyAggregate) {
            ForEach(HistoryAggregate.common) { Text(verbatim: $0.name).tag($0) }
        }
        .labelsHidden()
        .help("Function the server applies to the raw values of each interval")
    }

    private var intervalPicker: some View {
        Picker("Interval", selection: $historyInterval) {
            ForEach(ServerHistoryInterval.allCases) { Text($0.label).tag($0) }
        }
        .labelsHidden()
        .help("Length of one interval; Automatic aims at about 300 values for the range")
        .accessibilityLabel(Text("Interval"))
    }

    /// Insert / Replace / Delete for raw history (HistoryUpdate).
    private var changeHistoryControls: some View {
        // Four buttons don't fit a narrow pane (inspector open) or German
        // labels: the row actions move into a menu, then wrap.
        ViewThatFits(in: .horizontal) {
            HStack {
                insertValueButton
                replaceSelectedButton
                deleteSelectedButton
                Spacer()
                deleteRangeButton
            }
            HStack {
                insertValueButton
                selectedRowMenu
                Spacer()
                deleteRangeButton
            }
            VStack(alignment: .leading) {
                HStack {
                    insertValueButton
                    selectedRowMenu
                }
                deleteRangeButton
            }
        }
    }

    private var insertValueButton: some View {
        Button("Insert Value…") {
            if let node = OPCUANodeId.parse(historyNodeId) {
                historyEdit = HistoryEditRequest(nodeId: node, mode: .insert, value: nil)
            }
        }
        .fixedSize()
        .disabled(!historyNodeIsValid || !canUpdateHistory)
        .help(viewModel.isReadOnly ? readOnlyHelp : String(localized: "Insert one value with its data type and source time"))
    }

    private var replaceSelectedButton: some View {
        Button("Replace Selected…") { replaceSelectedValue() }
            .fixedSize()
            .disabled(!canEditSelectedRow)
            .help(viewModel.isReadOnly ? readOnlyHelp : String(localized: "Replace the value stored at the timestamp of the selected row"))
    }

    private var deleteSelectedButton: some View {
        Button("Delete Selected…") { requestDeleteSelectedValue() }
            .fixedSize()
            .disabled(!canEditSelectedRow)
            .help(viewModel.isReadOnly ? readOnlyHelp : String(localized: "Delete the value stored at the timestamp of the selected row"))
    }

    /// Replace and Delete of the selected row, for narrow panes.
    private var selectedRowMenu: some View {
        Menu("Selected Row") {
            Button("Replace Value…") { replaceSelectedValue() }
            Button("Delete Value…", role: .destructive) { requestDeleteSelectedValue() }
        }
        .fixedSize()
        .disabled(!canEditSelectedRow)
        .help(viewModel.isReadOnly ? readOnlyHelp : String(localized: "Replace or delete the value stored at the timestamp of the selected row"))
    }

    private var deleteRangeButton: some View {
        Button("Delete Range…", role: .destructive) {
            applyTimeWindow()
            pendingDeleteRange = true
        }
        .fixedSize()
        .disabled(!historyNodeIsValid || !canUpdateHistory
                  || ((historyPreset == .custom || !historyEndIsNow) && historyStart >= historyEnd))
        .help(viewModel.isReadOnly ? readOnlyHelp : String(localized: "Delete all raw values of the node in the time range"))
    }

    /// A raw value row is selected and the session may change history.
    private var canEditSelectedRow: Bool {
        selectedHistoryRow != nil && resultMode == .raw && canUpdateHistory
    }

    private var aggregateSummary: String {
        let interval = historyInterval.seconds(forSpan: formSpan)
        guard interval > 0 else {
            return String(localized: "One \(historyAggregate.name) value for the whole range.")
        }
        let count = ServerHistoryFormat.intervalCount(span: formSpan, interval: interval)
        let length = Duration.seconds(interval)
            .formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
        return Self.singleFinalPeriod(String(localized: "About \(count) values, one \(historyAggregate.name) per \(length)."))
    }

    /// An abbreviated unit at the end of a sentence ("15 Sek.") already ends
    /// it; the sentence's own period would double it.
    static func singleFinalPeriod(_ sentence: String) -> String {
        sentence.hasSuffix("..") ? String(sentence.dropLast()) : sentence
    }

    /// Picker over the opened nodes; choosing one reads it at once.
    private var requestedNodeSelection: Binding<String> {
        Binding(
            get: { historyNodeId },
            set: { id in
                guard id != historyNodeId else { return }
                historyNodeId = id
                if viewModel.isConnected { startServerHistoryRead() }
            })
    }

    /// Display name of the node whose results are shown, when it was handed over.
    private var shownNodeName: String? {
        guard let node = shownRead?.nodeId else { return nil }
        return requestedNodes.first { $0.nodeId == node }?.displayName
    }

    private var loadedServerHistoryCount: Int {
        resultMode == .events ? serverHistoryEvents.count : serverHistory.count
    }

    /// Shown when the server reported more data in the range (or the read
    /// was cancelled): "Load More" continues at the last timestamp received.
    @ViewBuilder
    private var serverHistoryMoreFooter: some View {
        if serverHistoryMayHaveMore && loadedServerHistoryCount > 0 {
            let atLimit = loadedServerHistoryCount >= Self.maxLoadedServerValues
            // Reverse ranges and whole-range aggregates have no next start.
            let canContinue = lastServerRead.flatMap(continuationStart(of:)) != nil
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "ellipsis.circle")
                    .accessibilityHidden(true)
                if atLimit {
                    Text("\(loadedServerHistoryCount) entries loaded, the maximum. Narrow the time range to see the rest.")
                } else if !canContinue {
                    Text("\(loadedServerHistoryCount) entries loaded; the server has more in this range. Narrow the time range to see the rest.")
                } else if historyReadCancelled {
                    Text("Read cancelled after \(loadedServerHistoryCount) entries; the range contains more.")
                } else {
                    Text("\(loadedServerHistoryCount) entries loaded; the server has more in this range.")
                }
                Spacer(minLength: DesignTokens.Spacing.sm)
                if canContinue {
                    Button("Load More") { startServerHistoryRead(appending: true) }
                        .disabled(atLimit || isReadingHistory || !viewModel.isConnected)
                        .help("Read the next values after the last timestamp shown")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .controlSize(.small)
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.bottom, DesignTokens.Spacing.sm)
        }
    }

    private var serverResultsToolbar: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if resultMode != .events {
                Picker("Display", selection: Binding(
                    get: { showChart },
                    set: { show in
                        showChart = show
                        if show { refreshChartData() }
                    })) {
                    Label("Table", systemImage: "tablecells").tag(false)
                    Label("Chart", systemImage: "chart.xyaxis.line").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            if loadedServerHistoryCount > 0 {
                (resultMode == .events ? Text("\(loadedServerHistoryCount) events") : Text("\(loadedServerHistoryCount) values"))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if let shown = shownRead, shown.mode == .processed, let aggregate = shown.aggregate {
                Text(verbatim: Self.processedCaption(aggregate: aggregate, interval: shown.processingInterval))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: DesignTokens.Spacing.sm)
            Menu {
                Button("Export CSV…") { exportServerHistory(.csv) }
                Button("Export JSON…") { exportServerHistory(.json) }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .fixedSize()
            .disabled(loadedServerHistoryCount == 0 || shownRead == nil)
            .help("Save the entries shown with source and server timestamps and status")
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, DesignTokens.Spacing.lg)
    }

    private static func processedCaption(aggregate: HistoryAggregate, interval: TimeInterval) -> String {
        guard interval > 0 else { return String(localized: "\(aggregate.name) over the whole range") }
        let length = Duration.seconds(interval)
            .formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
        return String(localized: "\(aggregate.name) per \(length)")
    }

    private var serverEventsTable: some View {
        Table(serverHistoryEvents) {
            TableColumn("Time") { event in
                Text(verbatim: ServerHistoryFormat.eventTimeText(event, format: Self.preciseTime))
                    .monospacedDigit()
                    .foregroundStyle(event.hasTimestamp ? Color.primary : Color.secondary)
                    .help(event.hasTimestamp ? HistoryTimestamp.string(from: event.timestamp)
                                             : String(localized: "The server sent this event without a Time field"))
            }
            .width(min: 170, ideal: 200)
            TableColumn("Severity") { event in
                Text(verbatim: "\(event.severity)")
                    .monospacedDigit()
            }
            // Wide enough for the German header "Schweregrad".
            .width(min: 60, ideal: 92)
            TableColumn("Source") { event in
                Text(verbatim: event.sourceName ?? event.sourceNode.toString())
                    .lineLimit(1)
                    .help(event.sourceNode.toString())
            }
            .width(min: 80, ideal: 150)
            TableColumn("Message") { event in
                Text(verbatim: event.message.isEmpty ? event.eventType : event.message)
                    .lineLimit(2)
                    .help(event.eventType)
            }
        }
        .overlay {
            if serverHistoryEvents.isEmpty { serverHistoryEmptyState }
        }
    }

    /// Row wrapper: OPCUADataValue is not Identifiable.
    private struct ServerValueRow: Identifiable {
        let id: Int
        let value: OPCUADataValue
    }

    private var serverValuesTable: some View {
        Table(serverHistory.enumerated().map { ServerValueRow(id: $0.offset, value: $0.element) },
              selection: $selectedHistoryRow) {
            TableColumn("Source Time") { row in
                Text(verbatim: row.value.sourceTimestamp.map(Self.preciseTime) ?? "—")
                    .monospacedDigit()
                    .help(row.value.sourceTimestamp.map(HistoryTimestamp.string(from:)) ?? "")
            }
            .width(min: 170, ideal: 200)
            TableColumn("Value") { row in
                Text(verbatim: HistoryValueText.display(row.value.value.typedValue))
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(row.value.value.typedValue.description)
            }
            TableColumn("Status") { row in
                Text(verbatim: row.value.status.name)
                    .foregroundStyle(row.value.status.isGood ? Color.green : (row.value.status.isBad ? Color.red : Color.orange))
                    .help(row.value.status.explained)
            }
            .width(min: 90, ideal: 140)
            TableColumn("Server Time") { row in
                Text(verbatim: row.value.serverTimestamp.map(Self.preciseTime) ?? "—")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 150, ideal: 190)
        }
        .contextMenu(forSelectionType: Int.self) { ids in
            if let id = ids.first, ids.count == 1 {
                // Aggregates are computed by the server: nothing to replace or delete.
                if resultMode == .raw {
                    Button("Replace Value…") {
                        selectedHistoryRow = id
                        replaceSelectedValue()
                    }
                    .disabled(!canUpdateHistory)
                    Button("Delete Value…", role: .destructive) {
                        selectedHistoryRow = id
                        requestDeleteSelectedValue()
                    }
                    .disabled(!canUpdateHistory)
                    if viewModel.isReadOnly {
                        Text(verbatim: readOnlyHelp)
                    }
                    Divider()
                }
                Button("Copy") {
                    guard serverHistory.indices.contains(id) else { return }
                    let dv = serverHistory[id]
                    let line = "\(dv.sourceTimestamp.map(HistoryTimestamp.string(from:)) ?? "")\t\(ServerHistoryFormat.persistText(dv))\t\(dv.status.name)"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(line, forType: .string)
                }
            }
        }
        .overlay {
            if serverHistory.isEmpty { serverHistoryEmptyState }
        }
    }

    private static func preciseTime(_ date: Date) -> String {
        date.formatted(.dateTime.year().month().day().hour().minute().second().secondFraction(.fractional(3)))
    }

    @ViewBuilder
    private var serverHistoryEmptyState: some View {
        if didReadServerHistory && historyError == nil && !isReadingHistory {
            ContentUnavailableView(
                "No History Data",
                systemImage: "clock.badge.questionmark",
                description: Text("The server returned no values for this NodeId and time range.")
            )
        } else if historyError == nil && !isReadingHistory {
            ContentUnavailableView(
                "Read Server History",
                systemImage: "clock.arrow.circlepath",
                description: Text("Enter a NodeId and a time range, then choose Read History.")
            )
        }
    }

    /// Shared empty state for the local-history tables.
    @ViewBuilder
    private func localHistoryEmptyState(isEmpty: Bool, title: LocalizedStringKey) -> some View {
        if isEmpty && !isLoading {
            if searchText.isEmpty {
                ContentUnavailableView(
                    title,
                    systemImage: "tray",
                    description: Text("Turn on recording in the toolbar to store new entries in the local history.")
                )
            } else {
                ContentUnavailableView.search(text: searchText)
            }
        }
    }

    /// Presets move with the clock: the window is recomputed right before a request.
    private func applyTimeWindow() {
        guard let duration = historyPreset.duration, historyEndIsNow else { return }
        historyEnd = Date()
        historyStart = historyEnd.addingTimeInterval(-duration)
    }

    /// The node of the raw values shown (not what the form holds now).
    private var shownRawNodeId: OPCUANodeId? {
        guard let shown = shownRead, shown.mode == .raw else { return nil }
        return shown.nodeId
    }

    private func replaceSelectedValue() {
        guard let row = selectedHistoryRow, serverHistory.indices.contains(row),
              let node = shownRawNodeId else { return }
        let dv = serverHistory[row]
        guard let time = dv.sourceTimestamp else {
            historyError = String(localized: "The selected value has no source timestamp and can't be replaced.")
            return
        }
        historyEdit = HistoryEditRequest(nodeId: node, mode: .replace(time), value: dv.value)
    }

    private func requestDeleteSelectedValue() {
        guard let row = selectedHistoryRow, serverHistory.indices.contains(row),
              let node = shownRawNodeId else { return }
        let dv = serverHistory[row]
        guard let time = dv.sourceTimestamp else {
            historyError = String(localized: "The selected value has no source timestamp and can't be deleted.")
            return
        }
        pendingDeleteValue = HistoryDeleteValueRequest(nodeId: node, time: time,
                                                       valueText: dv.value.typedValue.description)
    }

    /// HistoryUpdate DeleteAtTime for one source timestamp; the row goes
    /// away locally, so the loaded pages stay.
    private func deleteHistoryValue(_ request: HistoryDeleteValueRequest) async {
        historyError = nil
        do {
            let statuses = try await viewModel.opcuaService.deleteHistoryAtTime(nodeId: request.nodeId,
                                                                               times: [request.time])
            if let status = statuses.first, !status.isGood {
                historyError = String(localized: "The server did not delete the value: \(status.explained)")
                return
            }
            if shownRawNodeId == request.nodeId {
                setServerHistory(serverHistory.filter { $0.sourceTimestamp != request.time })
                selectedHistoryRow = nil
            }
            ToastManager.shared.success(String(localized: "History value deleted"))
        } catch {
            historyError = error.localizedDescription
        }
    }

    private func deleteHistoryRange() async {
        historyError = nil
        guard let nodeId = OPCUANodeId.parse(historyNodeId) else {
            historyError = String(localized: "Invalid NodeId")
            return
        }
        guard historyStart < historyEnd else {
            historyError = String(localized: "Start must be before End to delete a range.")
            return
        }
        do {
            try await viewModel.opcuaService.historyDeleteRaw(
                nodeId: nodeId, startTime: historyStart, endTime: historyEnd)
            ToastManager.shared.success(String(localized: "History range deleted"))
            startServerHistoryRead()
        } catch {
            historyError = error.localizedDescription
        }
    }

    // Hand-overs

    /// The request's nodes with their names (the NodeId text when no name
    /// was given), each node once.
    static func requestedNodes(of request: NavigationState.HistoryRequest) -> [RequestedNode] {
        var seen = Set<OPCUANodeId>()
        var nodes: [RequestedNode] = []
        for (index, nodeId) in request.nodeIds.enumerated() where seen.insert(nodeId).inserted {
            let name = request.displayNames.indices.contains(index) ? request.displayNames[index] : ""
            nodes.append(RequestedNode(nodeId: nodeId, displayName: name.isEmpty ? nodeId.toString() : name))
        }
        return nodes
    }

    /// Takes a waiting NavigationState.historyRequest: local requests open
    /// the node's recorded history, server requests fill the form and read
    /// at once while connected.
    private func applyHistoryRequest() {
        guard let request = navigationState.takeHistoryRequest() else { return }
        let nodes = Self.requestedNodes(of: request)
        guard let first = nodes.first else { return }
        switch request.source {
        case .local:
            historySource = .localDB
            nodeHistory = NodeHistoryRequest(nodeId: first.id, displayName: first.displayName,
                                             endpointUrl: currentEndpointUrl)
        case .server:
            requestedNodes = nodes
            if let range = request.range {
                historyPreset = .custom
                historyStart = range.lowerBound
                historyEnd = range.upperBound
            } else if historyPreset == .custom {
                // A custom window (usually an earlier hand-over's) rarely
                // fits another node; reading it would quietly show nothing.
                historyPreset = .hour
                historyEndIsNow = true
            }
            openServerHistory(of: first.nodeId)
        }
    }

    private func openServerHistory(of nodeId: OPCUANodeId) {
        historySource = .serverHistory
        // A handed-over node is a variable: its values, not events.
        if historyMode == .events { historyMode = .raw }
        historyNodeId = nodeId.toString()
        if viewModel.isConnected { startServerHistoryRead() }
    }

    // Reading

    /// One read at a time; a new one replaces (cancels) a running one.
    private func startServerHistoryRead(appending: Bool = false) {
        historyReadTask?.cancel()
        historyReadTask = Task { await fetchServerHistory(appending: appending) }
    }

    /// Cancelling the task stops only this read (other windows keep
    /// reading); the service returns the values received so far.
    private func cancelServerHistoryRead() {
        guard isReadingHistory else { return }
        historyReadCancelled = true
        historyReadTask?.cancel()
    }

    private func fetchServerHistory(appending: Bool = false) async {
        historyError = nil
        let parameters: ServerReadParameters
        let start: Date
        if appending {
            // Continue the read on screen at its last timestamp (values
            // sharing it are skipped below). Only forward ranges can be continued.
            guard let previous = lastServerRead, let next = continuationStart(of: previous) else {
                serverHistoryMayHaveMore = false
                return
            }
            parameters = previous
            start = next
        } else {
            // Reading i=0 for an unparsable id hid the typo behind a server error.
            guard let nodeId = OPCUANodeId.parse(historyNodeId) else {
                historyError = String(localized: "Invalid NodeId")
                return
            }
            applyTimeWindow()
            parameters = formParameters(nodeId: nodeId)
            start = historyStart
            selectedHistoryRow = nil
        }
        // A replaced read still returns its partial values; the token keeps
        // them (and its end of reading) from overwriting the newer read.
        let token = UUID()
        currentReadToken = token
        didReadServerHistory = true
        isReadingHistory = true
        historyReadCancelled = false
        defer {
            if currentReadToken == token { isReadingHistory = false }
        }
        let service = viewModel.opcuaService
        do {
            let moreAvailable: Bool
            let freshCount: Int
            switch parameters.mode {
            case .events:
                let result = try await service.readHistoryEventsResult(
                    nodeId: parameters.nodeId, startTime: start, endTime: parameters.end,
                    maxEvents: Self.maxServerValues)
                guard currentReadToken == token else { return }
                let ascending = parameters.start <= parameters.end
                if appending {
                    let timed = ServerHistoryFormat.timedPrefix(serverHistoryEvents)
                    let repeatedSkipped = Self.droppingRepeated(result.events, after: timed) {
                        $0.hasTimestamp ? $0.timestamp : nil
                    }
                    let fresh = ServerHistoryFormat.droppingKnownUntimed(repeatedSkipped, loaded: serverHistoryEvents)
                    serverHistoryEvents = ServerHistoryFormat.sortedEvents(serverHistoryEvents + fresh, ascending: ascending)
                    freshCount = fresh.count
                } else {
                    serverHistoryEvents = ServerHistoryFormat.sortedEvents(result.events, ascending: ascending)
                    setServerHistory([])
                    freshCount = result.events.count
                }
                moreAvailable = result.moreDataAvailable
            case .raw:
                let result = try await service.readHistoryRawResult(
                    nodeId: parameters.nodeId, startTime: start, endTime: parameters.end,
                    maxValues: Self.maxServerValues)
                guard currentReadToken == token else { return }
                let fresh = appending ? Self.droppingRepeated(result.values, after: serverHistory, time: Self.historyTime)
                                      : result.values
                setServerHistory(appending ? serverHistory + fresh : fresh)
                if !appending { serverHistoryEvents = [] }
                (moreAvailable, freshCount) = (result.moreDataAvailable, fresh.count)
            case .processed:
                let result = try await service.readHistoryProcessed(
                    nodeId: parameters.nodeId, startTime: start, endTime: parameters.end,
                    processingInterval: parameters.processingInterval,
                    aggregate: parameters.aggregate ?? historyAggregate, maxValues: Self.maxServerValues)
                guard currentReadToken == token else { return }
                setServerHistory(appending ? serverHistory + result.values : result.values)
                if !appending { serverHistoryEvents = [] }
                (moreAvailable, freshCount) = (result.moreDataAvailable, result.values.count)
            }
            if !appending {
                shownRead = parameters
                // The form may have moved to another node or mode meanwhile
                // (that cleared the continuation); then this list stays final.
                lastServerRead = formMatches(parameters) ? parameters : nil
            }
            // A batch that brought nothing new ends it, so it can't loop forever.
            serverHistoryMayHaveMore = (moreAvailable || historyReadCancelled) && freshCount > 0
            if lastServerRead != parameters { serverHistoryMayHaveMore = false }
        } catch {
            guard currentReadToken == token else { return }
            historyError = Self.readErrorText(error, mode: parameters.mode)
            serverHistoryMayHaveMore = false
            if !appending {
                lastServerRead = nil
                shownRead = nil
                setServerHistory([])
                serverHistoryEvents = []
            }
        }
    }

    /// Every change of the values goes through here, so the chart curve
    /// follows them (computed now only while the chart is shown).
    private func setServerHistory(_ values: [OPCUADataValue]) {
        serverHistory = values
        serverHistoryRevision &+= 1
        if showChart { refreshChartData() }
    }

    private func refreshChartData() {
        guard chartRevision != serverHistoryRevision else { return }
        chartData = HistoryChartData(values: serverHistory)
        chartRevision = serverHistoryRevision
    }

    /// The error, with a hint for the statuses whose name says little.
    static func readErrorText(_ error: Error, mode: HistoryMode) -> String {
        let text = error.localizedDescription
        // Raw and aggregated reads already retried with source timestamps
        // only, so the server refused both variants (event reads don't retry).
        if mode != .events, text.contains("BadTimestampNotSupported") {
            return text + "\n" + String(localized: "The server refuses this node's history with source and server timestamps and with source timestamps only. Check the node's history settings on the server.")
        }
        let unsupported = ["BadAggregateNotSupported", "BadNotSupported", "BadHistoryOperationUnsupported"]
        if mode == .processed, unsupported.contains(where: text.contains) {
            return text + "\n" + String(localized: "The server doesn't compute this aggregate; try another one or read the raw values.")
        }
        return text
    }

    /// The read the form describes now.
    private func formParameters(nodeId: OPCUANodeId) -> ServerReadParameters {
        let processed = historyMode == .processed
        let span = abs(historyEnd.timeIntervalSince(historyStart))
        return ServerReadParameters(nodeId: nodeId, mode: historyMode, start: historyStart, end: historyEnd,
                                    aggregate: processed ? historyAggregate : nil,
                                    processingInterval: processed ? historyInterval.seconds(forSpan: span) : 0)
    }

    /// Node, mode and aggregate settings of the form still describe `parameters`.
    private func formMatches(_ parameters: ServerReadParameters) -> Bool {
        guard OPCUANodeId.parse(historyNodeId) == parameters.nodeId, historyMode == parameters.mode else { return false }
        guard parameters.mode == .processed else { return true }
        let span = abs(parameters.end.timeIntervalSince(parameters.start))
        return historyAggregate == parameters.aggregate
            && historyInterval.seconds(forSpan: span) == parameters.processingInterval
    }

    /// Where "Load More" starts: after the last value shown (raw, events)
    /// or at the next interval (aggregates). Nil when nothing can follow.
    private func continuationStart(of previous: ServerReadParameters) -> Date? {
        let last: Date?
        switch previous.mode {
        case .raw:
            last = serverHistory.last.flatMap(Self.historyTime)
        case .events:
            last = ServerHistoryFormat.timedPrefix(serverHistoryEvents).last?.timestamp
        case .processed:
            guard previous.processingInterval > 0 else { return nil }
            last = serverHistory.last.flatMap(Self.historyTime)?.addingTimeInterval(previous.processingInterval)
        }
        guard let last, previous.start < previous.end, last < previous.end else { return nil }
        return last
    }

    /// The node or mode in the form changed: "Load More" must not append
    /// that node's (or mode's) values to the list on screen.
    private func forgetServerReadContinuation() {
        lastServerRead = nil
        serverHistoryMayHaveMore = false
    }

    /// Timestamp the server orders raw history by.
    static func historyTime(_ value: OPCUADataValue) -> Date? {
        value.sourceTimestamp ?? value.serverTimestamp
    }

    /// A follow-up read starts at the last timestamp already loaded, so the
    /// values sharing that timestamp arrive again: skip as many of them as
    /// were already loaded.
    static func droppingRepeated<Element>(_ batch: [Element], after loaded: [Element],
                                          time: (Element) -> Date?) -> [Element] {
        guard let last = loaded.last.flatMap(time) else { return batch }
        let alreadyLoaded = loaded.reversed().prefix { time($0) == last }.count
        let repeated = batch.prefix { time($0) == last }.count
        return Array(batch.dropFirst(min(alreadyLoaded, repeated)))
    }

    // Export

    private enum ExportFormat { case csv, json }

    private func exportServerHistory(_ format: ExportFormat) {
        guard let shown = shownRead else { return }
        let context = ServerHistoryExportContext(
            nodeId: shown.nodeId.toString(), displayName: shownNodeName,
            server: ServerNaming.displayName(for: viewModel, in: pool), endpointUrl: currentEndpointUrl,
            mode: shown.mode.exportName, aggregate: shown.aggregate?.name,
            processingInterval: shown.mode == .processed ? shown.processingInterval : nil,
            start: shown.start, end: shown.end)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format == .csv ? .commaSeparatedText : .json]
        let safeName = shown.nodeId.toString().map { "/:;\\".contains($0) ? "_" : $0 }
        panel.nameFieldStringValue = "iOPCPlayer-ServerHistory-\(String(safeName))"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data: Data
            switch (format, shown.mode == .events) {
            case (.csv, true): data = Data(ServerHistoryFormat.eventsCSV(serverHistoryEvents, context: context).utf8)
            case (.csv, false): data = Data(ServerHistoryFormat.valuesCSV(serverHistory, context: context).utf8)
            case (.json, true): data = try ServerHistoryFormat.eventsJSON(serverHistoryEvents, context: context)
            case (.json, false): data = try ServerHistoryFormat.valuesJSON(serverHistory, context: context)
            }
            try data.write(to: url, options: .atomic)
            ToastManager.shared.success(String(localized: "History exported"), message: url.lastPathComponent)
        } catch {
            ToastManager.shared.error(String(localized: "Export failed"), message: error.localizedDescription)
        }
    }

    // Events Table

    /// The server column only tells rows apart when several servers are
    /// listed; with one server every row would repeat its URL.
    private var showsServerColumn: Bool {
        serverFilter == nil && recordedServers.count > 1
    }

    private var eventsTable: some View {
        Table(events) {
            TableColumn("Timestamp") { event in
                Text(Self.compactTimestamp(event.timestamp))
                    .font(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(Self.timestampHelp(event.timestamp, receivedAt: event.receivedAt))
            }
            .width(min: 90, ideal: 150)

            TableColumn("Severity") { event in
                HStack {
                    Circle()
                        .fill(Color.eventSeverity(event.severity))
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)  // severity number beside it conveys this
                    Text("\(event.severity)")
                        .font(.caption)
                }
            }
            // Wide enough for the German header "Schweregrad".
            .width(min: 60, ideal: 92)

            if showsServerColumn {
                TableColumn("Server") { event in
                    Text(verbatim: event.endpointUrl ?? "—")
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(event.endpointUrl ?? "")
                }
                .width(min: 80, ideal: 150)
            }

            TableColumn("Source") { event in
                Text(event.sourceNodeId)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(event.sourceNodeId)
            }
            .width(min: 70, ideal: 140)

            TableColumn("Message") { event in
                Text(event.message ?? "-")
                    .font(.caption)
                    .lineLimit(2)
                    .help(event.message ?? "")
            }
            .width(min: 160, ideal: 300)

            TableColumn("Type") { event in
                Text(event.eventType ?? "-")
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(event.eventType ?? "")
            }
            .width(min: 60, ideal: 100)
        }
        .overlay {
            localHistoryEmptyState(isEmpty: events.isEmpty, title: "No Recorded Events")
        }
    }

    // Data Changes Table

    private var dataChangesTable: some View {
        Table(dataChanges, selection: $selectedDataChanges) {
            TableColumn("Timestamp") { change in
                Text(Self.compactTimestamp(change.timestamp))
                    .font(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(Self.timestampHelp(change.timestamp, receivedAt: change.receivedAt))
            }
            .width(min: 90, ideal: 150)

            if showsServerColumn {
                TableColumn("Server") { change in
                    Text(verbatim: change.endpointUrl ?? "—")
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(change.endpointUrl ?? "")
                }
                .width(min: 80, ideal: 150)
            }

            TableColumn("Node") { change in
                VStack(alignment: .leading, spacing: 2) {
                    Text(change.displayName ?? "-")
                        .font(.caption)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Text(change.nodeId)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .help(change.nodeId)
            }
            .width(min: 100, ideal: 200)

            TableColumn("Value") { change in
                Text(change.value.map { HistoryValueText.display($0, dataType: change.dataType) } ?? "-")
                    .font(.caption)
                    .fontWeight(.medium)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(change.value ?? "")
            }
            .width(min: 60, ideal: 120)

            TableColumn("Type") { change in
                Text(change.dataType ?? "-")
                    .font(.caption)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.blue.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .width(min: 50, ideal: 80)

            TableColumn("Status") { change in
                HStack {
                    Circle()
                        .fill(change.statusCode == 0 ? Color.statusConnected : Color.statusError)
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)  // status text beside it conveys this
                    Text(verbatim: OPCUAStatusCode(code: change.statusCode).name)
                        .font(.caption)
                        .lineLimit(1)
                        .help(OPCUAStatusCode(code: change.statusCode).explained)
                }
            }
            .width(min: 60, ideal: 110)
        }
        .contextMenu(forSelectionType: StoredDataChange.ID.self) { ids in
            if let id = ids.first, let change = dataChanges.first(where: { $0.id == id }) {
                Button("Show Recorded History of This Node…", systemImage: "chart.xyaxis.line") {
                    nodeHistory = NodeHistoryRequest(nodeId: change.nodeId, displayName: change.displayName,
                                                     endpointUrl: change.endpointUrl)
                }
                Button("Read Server History of This Node", systemImage: "clock.arrow.circlepath") {
                    if let node = OPCUANodeId.parse(change.nodeId) {
                        requestedNodes = [RequestedNode(nodeId: node, displayName: change.displayName ?? change.nodeId)]
                        openServerHistory(of: node)
                    } else {
                        historyNodeId = change.nodeId
                        historySource = .serverHistory
                    }
                }
                .disabled(!viewModel.isConnected)
            }
        } primaryAction: { ids in
            if let id = ids.first, let change = dataChanges.first(where: { $0.id == id }) {
                nodeHistory = NodeHistoryRequest(nodeId: change.nodeId, displayName: change.displayName,
                                                 endpointUrl: change.endpointUrl)
            }
        }
        .overlay {
            localHistoryEmptyState(isEmpty: dataChanges.isEmpty, title: "No Recorded Data Changes")
        }
    }

    // Connections Table

    private var connectionsTable: some View {
        Table(connections) {
            TableColumn("Connected At") { conn in
                Text(Self.formatTimestamp(conn.connectedAt ?? ""))
                    .font(.caption)
                    .monospacedDigit()
            }
            .width(min: 140, ideal: 160)

            TableColumn("Disconnected At") { conn in
                Text(conn.disconnectedAt.map(Self.formatTimestamp) ?? "—")
                    .font(.caption)
                    .monospacedDigit()
            }
            .width(min: 140, ideal: 160)

            TableColumn("Duration") { conn in
                Text(verbatim: Self.duration(of: conn))
                    .font(.caption)
                    .monospacedDigit()
            }
            .width(ideal: 90)

            TableColumn("Endpoint") { conn in
                Text(conn.endpointUrl)
                    .font(.caption)
                    .lineLimit(1)
            }
            .width(min: 200, ideal: 300)

            TableColumn("Security Mode") { conn in
                Text(conn.securityMode ?? "-")
                    .font(.caption)
            }
            // Wide enough for the German header ("Sicherheitsmodus").
            .width(ideal: 120)

            TableColumn("Security Policy") { conn in
                Text(conn.securityPolicy ?? "-")
                    .font(.caption)
                    .lineLimit(1)
            }
            // Wide enough for the German header ("Sicherheitsrichtlinie").
            .width(min: 100, ideal: 150)

            TableColumn("Status") { conn in
                HStack {
                    Circle()
                        .fill(conn.status == "connected" && conn.disconnectedAt == nil
                              ? Color.statusConnected : Color.statusDisconnected)
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)  // status text beside it conveys this
                    Text(connectionStatusText(conn.status))
                        .font(.caption)
                }
            }
            .width(ideal: 110)
        }
        .overlay {
            localHistoryEmptyState(isEmpty: connections.isEmpty, title: "No Recorded Connections")
        }
    }

    private static func duration(of connection: StoredConnection) -> String {
        guard let start = connection.connectedDate else { return "—" }
        guard let end = connection.disconnectedDate else {
            return connection.status == "connected" ? String(localized: "running") : "—"
        }
        return Duration.seconds(max(0, end.timeIntervalSince(start).rounded()))
            .formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    }

    /// Localized label for the raw status stored in connection_history.
    private func connectionStatusText(_ raw: String?) -> String {
        switch raw {
        case "connected":         return String(localized: "Connected")
        case "disconnected":      return String(localized: "Disconnected")
        case "recording_stopped": return String(localized: "Recording stopped")
        case "lost":              return String(localized: "Connection lost")
        case "ended":             return String(localized: "Ended")
        case "interrupted":       return String(localized: "Interrupted (app ended)")
        // Records of 1.x whose end was never stored.
        case "unknown":           return String(localized: "Unknown")
        case nil:                 return "-"
        case let other?:          return other
        }
    }

    // Method Calls Table

    private var methodCallsTable: some View {
        Table(methodCalls) {
            TableColumn("Timestamp") { call in
                Text(Self.compactTimestamp(call.timestamp))
                    .font(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(Self.formatTimestamp(call.timestamp))
            }
            .width(min: 90, ideal: 150)

            TableColumn("Result") { call in
                HStack {
                    Image(systemName: call.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(call.succeeded ? Color.statusConnected : Color.statusError)
                        .font(.caption)
                        .accessibilityLabel(call.succeeded ? Text("Succeeded") : Text("Failed"))
                    Text(call.statusCode ?? "-")
                        .font(.caption2)
                        .lineLimit(1)
                }
            }
            .width(min: 80, ideal: 140)

            if showsServerColumn {
                TableColumn("Server") { call in
                    Text(verbatim: call.endpointUrl ?? "—")
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(call.endpointUrl ?? "")
                }
                .width(min: 80, ideal: 140)
            }

            TableColumn("Method") { call in
                Text(call.methodNodeId)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(call.methodNodeId)
            }
            .width(min: 80, ideal: 170)

            TableColumn("Object") { call in
                Text(call.objectNodeId ?? "-")
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(call.objectNodeId ?? "")
            }
            .width(min: 70, ideal: 140)

            TableColumn("Inputs") { call in
                Text(nonEmpty(call.inputArguments) ?? "—")
                    .font(.caption)
                    .lineLimit(2)
                    .help(call.inputArguments ?? "")
            }
            .width(min: 60, ideal: 160)

            TableColumn("Outputs") { call in
                Text(nonEmpty(call.outputArguments) ?? "—")
                    .font(.caption)
                    .lineLimit(2)
                    .help(call.outputArguments ?? "")
            }
            .width(min: 60, ideal: 160)
        }
        .overlay {
            localHistoryEmptyState(isEmpty: methodCalls.isEmpty, title: "No Recorded Method Calls")
        }
    }

    private func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }

    // Helpers

    /// Loads the first page of the visible table; search and server filter
    /// run in SQL over the whole history, not only the loaded rows.
    private func loadData() async {
        loadRequest += 1
        let request = loadRequest
        isLoading = true
        let filter = localFilter
        let tab = selectedTab
        let database = DatabaseManager.shared
        recordedServers = await database.recordedEndpoints()
        // A superseded load returns early (its query was stopped, the rows
        // may be cut short); the load that replaced it fills the table.
        switch tab {
        case 0:
            let rows = await database.getEvents(filter: filter, before: nil, limit: Self.pageSize)
            guard !Task.isCancelled, request == loadRequest else { return }
            events = rows
            hasMoreRows = rows.count >= Self.pageSize
        case 1:
            let rows = await database.getDataChanges(filter: filter, before: nil, limit: Self.pageSize)
            guard !Task.isCancelled, request == loadRequest else { return }
            dataChanges = rows
            hasMoreRows = rows.count >= Self.pageSize
        case 2:
            let rows = await database.getConnectionHistory(search: filter.search, endpointUrl: filter.endpointUrl,
                                                           limit: Self.pageSize)
            guard !Task.isCancelled, request == loadRequest else { return }
            connections = rows
            hasMoreRows = false
        default:
            let rows = await database.getMethodCalls(filter: filter, before: nil, limit: Self.pageSize)
            guard !Task.isCancelled, request == loadRequest else { return }
            methodCalls = rows
            hasMoreRows = rows.count >= Self.pageSize
        }
        isLoading = false
    }

    /// Starts a load of the visible table and cancels the one still
    /// running, so a search that was typed over stops in the database
    /// instead of keeping recording waiting. `delay` debounces typing.
    private func reloadData(after delay: Duration? = nil) {
        loadTask?.cancel()
        loadTask = Task {
            if let delay {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            await loadData()
        }
    }

    /// Next page after the last loaded row (keyset, stable while recording).
    private func loadMore() async {
        loadRequest += 1
        let request = loadRequest
        isLoading = true
        let filter = localFilter
        let database = DatabaseManager.shared
        switch selectedTab {
        case 0:
            let rows = await database.getEvents(filter: filter, before: events.last?.cursor, limit: Self.pageSize)
            guard request == loadRequest else { return }
            events += rows
            hasMoreRows = rows.count >= Self.pageSize
        case 1:
            let rows = await database.getDataChanges(filter: filter, before: dataChanges.last?.cursor, limit: Self.pageSize)
            guard request == loadRequest else { return }
            dataChanges += rows
            hasMoreRows = rows.count >= Self.pageSize
        case 3:
            let rows = await database.getMethodCalls(filter: filter, before: methodCalls.last?.cursor, limit: Self.pageSize)
            guard request == loadRequest else { return }
            methodCalls += rows
            hasMoreRows = rows.count >= Self.pageSize
        default:
            hasMoreRows = false
        }
        isLoading = false
    }

    /// The tables list rows in the order they arrived; the timestamp column
    /// is the server's, so the receive time is offered as a tooltip.
    private static func receivedHelp(_ receivedAt: String?) -> String {
        guard let receivedAt else { return String(localized: "Server timestamp") }
        return String(localized: "Server timestamp; received \(formatTimestamp(receivedAt))")
    }

    /// Full date and time of a compact timestamp cell, plus the receive time.
    private static func timestampHelp(_ timestamp: String, receivedAt: String?) -> String {
        formatTimestamp(timestamp) + "\n" + receivedHelp(receivedAt)
    }

    /// Local time with milliseconds; the date only when it isn't today and
    /// the year only when it isn't this year, so the column stays narrow.
    /// The full form is in the tooltip.
    static func compactTimestamp(_ timestamp: String, now: Date = Date(), calendar: Calendar = .current,
                                 locale: Locale = .current) -> String {
        guard let date = HistoryTimestamp.date(from: timestamp) else { return timestamp }
        var style = Date.FormatStyle.dateTime.hour().minute().second().secondFraction(.fractional(3))
        if !calendar.isDate(date, inSameDayAs: now) {
            style = style.day().month(.twoDigits)
            if calendar.component(.year, from: date) != calendar.component(.year, from: now) {
                style = style.year()
            }
        }
        style.locale = locale
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }

    /// Local time with milliseconds; no formatter is created per cell.
    private static func formatTimestamp(_ timestamp: String) -> String {
        guard let date = HistoryTimestamp.date(from: timestamp) else { return timestamp }
        return date.formatted(.dateTime.year().month(.abbreviated).day().hour().minute().second().secondFraction(.fractional(3)))
    }
}

#Preview {
    DataHistoryView()
        .environment(MainViewModel())
        .environment(NavigationState())
        .environment(ConnectionPool())
}
