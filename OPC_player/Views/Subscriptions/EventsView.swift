//
//  EventsView.swift
//  OPC_player
//
//  Event log and alarm summary with filters and a detail inspector
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// One table row: an event (Event Log) or the latest event of a condition (Alarms).
nonisolated struct EventRow: Identifiable {
    let id: String
    let event: OPCUAEvent
    let time: Date
    let severity: Int
    let source: String
    let message: String
    let typeName: String
    let conditionName: String
    let stateRank: Int
    let isCleared: Bool
    /// Position in the event log (trimmed rows are found by it).
    var sequence = 0
    /// False when the server sent no Time field: `time` is only when the
    /// event was received. Shown as "(no time)" and sorted last by time.
    var hasTime = true

    /// Time column and export text of an event without a Time field.
    static var noTimeText: String { String(localized: "(no time)") }

    /// Message column of an event the server sent without a Message.
    static var noMessageText: String { String(localized: "(no message)") }
}

struct EventsView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState

    // Persisted so switching tabs (or relaunching) keeps the choices.
    @AppStorage("events.viewMode") private var mode: EventViewMode = .log
    @AppStorage("events.stateFilter") private var stateFilter: EventStateFilter = .all
    @AppStorage("events.severityFilter") private var severityFilterRaw = ""
    @AppStorage("events.showClearedAlarms") private var showClearedAlarms = false
    @AppStorage("events.showInspector") private var showInspector = true
    @AppStorage("events.showEmptyFields") private var showEmptyFields = false
    @AppStorage("events.refreshConditionsOnStart") private var refreshOnStart = true
    @AppStorage(EventLogStore.sizeKey) private var logSize = EventLogStore.defaultSize
    @AppStorage(EventLogStore.attentionSeverityKey) private var attentionSeverity = 0

    @State private var sortOrder = [KeyPathComparator(\EventRow.time, order: .reverse)]
    @State private var commentRequest: EventCommentRequest?
    @State private var bulkRequest: BulkConditionRequest?
    @State private var bulkProgress: (done: Int, total: Int)?
    @State private var stateRequest: ConditionStateRequest?
    @State private var confirmClear = false
    @State private var confirmAcknowledgeVisible = false
    @State private var showMonitorSettings = false
    @State private var isNotifierDropTargeted = false
    /// Column order and visibility per mode (header context menu).
    @State private var logColumns = TableColumnCustomization<EventRow>()
    @State private var alarmColumns = TableColumnCustomization<EventRow>()

    private static let conditionPrefix = "c:"
    /// Below this width the inspector floats over the list instead of
    /// taking a split pane of its own.
    private static let sideInspectorMinWidth: CGFloat = 640

    private var monitor: SubscriptionViewModel { viewModel.subscriptionViewModel }
    /// Event log and view state of this connection; kept when the view is rebuilt.
    private var log: EventLogStore { viewModel.monitorStore.eventLog }

    private var severityFilter: OPCUAEvent.SeverityLevel? {
        OPCUAEvent.SeverityLevel(rawValue: severityFilterRaw)
    }

    private var selection: Set<EventRow.ID> {
        get { log.selection }
        nonmutating set { log.selection = newValue }
    }

    private var selectionBinding: Binding<Set<EventRow.ID>> {
        Binding(get: { log.selection }, set: { log.selection = $0 })
    }

    var body: some View {
        let rows = makeRows()
        VStack(spacing: 0) {
            toolbar(rows: rows)

            Divider()

            if monitor.eventMonitor == nil && !monitor.conditionStates.isEmpty {
                staleAlarmBanner
            }
            if monitor.eventOverflowCount > 0 {
                overflowBanner
            }

            GeometryReader { proxy in
                let sideBySide = proxy.size.width >= Self.sideInspectorMinWidth
                if sideBySide {
                    HSplitView {
                        listArea(rows)
                            .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)

                        // Only with a selected event: two empty panes side by side read
                        // as the same view twice.
                        if showInspector, !selectedEvents.isEmpty {
                            inspector
                                .frame(minWidth: 240, idealWidth: 320, maxWidth: 560, maxHeight: .infinity)
                        }
                    }
                } else {
                    listArea(rows)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(alignment: .trailing) {
                            if showInspector, !selectedEvents.isEmpty {
                                inspector
                                    .frame(width: min(320, proxy.size.width * 0.85))
                                    .frame(maxHeight: .infinity)
                                    .background(.regularMaterial)
                                    .overlay(alignment: .leading) { Divider() }
                                    .shadow(color: .black.opacity(0.15), radius: 8, x: -2)
                                    .transition(.move(edge: .trailing))
                            }
                        }
                }
            }
        }
        .sheet(item: $commentRequest) { request in
            ConditionCommentSheet(action: request.action, eventTitle: request.event.displayTitle) { comment in
                perform(request, comment: comment)
            }
        }
        .sheet(item: $bulkRequest) { request in
            ConditionCommentSheet(action: request.action,
                                  eventTitle: String(localized: "\(request.events.count) alarms")) { comment in
                performBulk(request, comment: comment)
            }
        }
        .confirmationDialog(stateRequest?.action.title ?? "",
                            isPresented: Binding(get: { stateRequest != nil },
                                                 set: { if !$0 { stateRequest = nil } }),
                            presenting: stateRequest) { request in
            Button(request.action.confirmLabel, role: .destructive) {
                Task { await viewModel.perform(request) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(verbatim: request.action.message(for: request.event))
        }
        .onChange(of: mode) { _, newMode in
            remapSelection(to: newMode)
        }
        // "Monitor Source Variables" shows its progress here.
        .monitorAddFlow(.events)
    }

    // Toolbar

    private func toolbar(rows: [EventRow]) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.md) {
                modePicker
                rowCountBadge(rowCount: rows.count)
                unacknowledgedBadge
                Spacer(minLength: DesignTokens.Spacing.sm)
                SearchField(text: Binding(get: { log.searchText }, set: { log.searchText = $0 }),
                            placeholder: "Search events…")
                    // Wide enough for the German placeholder.
                    .frame(minWidth: 140, maxWidth: 220)
                inspectorButton
            }

            HStack(spacing: DesignTokens.Spacing.md) {
                ViewThatFits(in: .horizontal) {
                    filterControls(compact: false)
                    filterControls(compact: true)
                }
                .layoutPriority(1)
                if let bulkProgress {
                    ProgressView(value: Double(bulkProgress.done), total: Double(max(bulkProgress.total, 1)))
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                    Text("\(bulkProgress.done) of \(bulkProgress.total)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: DesignTokens.Spacing.sm)
                monitorStatusButton
                ViewThatFits(in: .horizontal) {
                    refreshConditionsButton
                        .labelStyle(.titleAndIcon)
                    refreshConditionsButton
                        .labelStyle(.iconOnly)
                }
                moreMenu(rows: rows)
                clearButton
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.md)
        .background(.bar)
    }

    /// Shown and total rows. The window title already names the view, so
    /// the bar does not repeat it.
    @ViewBuilder
    private func rowCountBadge(rowCount: Int) -> some View {
        let total = mode == .log ? log.count : monitor.conditionStates.count
        if total > 0 {
            Badge(verbatim: rowCount == total ? "\(total)" : "\(rowCount)/\(total)",
                  color: .orange, style: .subtle)
                .fixedSize()
                .accessibilityLabel(Text("\(rowCount) of \(total) shown"))
        }
    }

    private var modePicker: some View {
        Picker("View Mode", selection: $mode) {
            ForEach(EventViewMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("Event Log lists every notification; Alarms shows the current state of each condition")
    }

    /// Unacknowledged alarms; a click lists them.
    @ViewBuilder
    private var unacknowledgedBadge: some View {
        let count = EventAlarmSummary.unacknowledgedCount(in: monitor.conditionStates.values)
        if count > 0 {
            Button {
                mode = .alarms
                stateFilter = .unacknowledged
            } label: {
                Label {
                    Text("\(count) unacknowledged")
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "bell.badge.fill")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.statusConnecting)
            }
            .buttonStyle(.borderless)
            .fixedSize()
            .help("Show the alarms nobody has acknowledged yet")
            .accessibilityLabel(Text("\(count) unacknowledged alarms"))
        }
    }

    private var inspectorButton: some View {
        Button {
            showInspector.toggle()
        } label: {
            Image(systemName: "list.bullet.rectangle")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .keyboardShortcut("i", modifiers: [.command, .option])
        .help(showInspector ? Text("Hide Details") : Text("Show Details"))
        .accessibilityLabel(showInspector ? Text("Hide Details") : Text("Show Details"))
    }

    private var clearButton: some View {
        Button {
            confirmClear = true
        } label: {
            Image(systemName: "trash")
                .font(.caption)
        }
        .confirmationDialog("Clear all events and alarm states?", isPresented: $confirmClear,
                            titleVisibility: .visible) {
            Button("Clear", role: .destructive) {
                viewModel.clearEvents()
                log.clear()
                selection = []
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The event log and the alarm list are emptied. Use Refresh Conditions to request the current alarm states again; recorded sessions stay unchanged.")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(log.isEmpty && monitor.conditionStates.isEmpty)
        .help("Clear all events and alarm states")
        .accessibilityLabel(Text("Clear all events"))
    }

    /// Export, bulk acknowledge and the log size.
    private func moreMenu(rows: [EventRow]) -> some View {
        Menu {
            Button("Export Shown Events as CSV…") { exportCSV(rows) }
                .disabled(rows.isEmpty)
            Button("Export Shown Events as JSON…") { exportJSON(rows) }
                .disabled(rows.isEmpty)
            Divider()
            Button("Acknowledge All Shown Alarms…") {
                let events = uniqueConditions(rows.map(\.event)).filter(Self.needsAcknowledge)
                if !events.isEmpty { bulkRequest = BulkConditionRequest(action: .acknowledge, events: events) }
            }
            .disabled(!rows.contains { Self.needsAcknowledge(currentState(of: $0.event)) } || bulkProgress != nil
                      || viewModel.isReadOnly)
            .help(viewModel.isReadOnly ? Text("Read-only connection: acknowledging is turned off") : Text(""))
            Divider()
            Picker("Event Log Size", selection: $logSize) {
                ForEach(EventLogStore.sizeChoices, id: \.self) { size in
                    Text("\(size) events").tag(size)
                }
            }
            .help("How many events the Event Log keeps for this session; older ones are dropped")
            Picker("Bounce Dock Icon for New Events", selection: $attentionSeverity) {
                ForEach(EventLogStore.attentionChoices, id: \.self) { severity in
                    if severity == 0 {
                        Text("Off").tag(severity)
                    } else {
                        Text("Severity \(severity) or Higher").tag(severity)
                    }
                }
            }
            .help("While the app is in the background, a new event of this severity bounces the Dock icon")
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Export, acknowledge all and log size")
        .accessibilityLabel(Text("More Actions"))
    }

    private var refreshConditionsButton: some View {
        Button {
            Task { await monitor.refreshConditions() }
        } label: {
            Label("Refresh Conditions", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(monitor.eventMonitor == nil || monitor.isRefreshingConditions)
        .help("ConditionRefresh: the server re-sends the current state of all alarms to the event monitor")
    }

    private var staleAlarmBanner: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text("No event monitor is running: the alarm states may be out of date.")
                .font(.callout)
                .lineLimit(2)
            Spacer(minLength: DesignTokens.Spacing.sm)
            Button("Start Event Monitoring") {
                Task { await monitor.applyEventMonitor(refreshConditions: true) }
            }
            .controlSize(.small)
            .disabled(!viewModel.isConnected || monitor.isUpdatingEventMonitor)
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .background(Color.orange.opacity(0.1))
        .accessibilityElement(children: .combine)
    }

    /// The server's event queue overflowed (EventQueueOverflowEventType):
    /// events were lost between two publishes.
    private var overflowBanner: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.statusConnecting)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let last = monitor.lastEventOverflow {
                    Text("The server dropped events \(monitor.eventOverflowCount) times (queue overflow), last at \(last.formatted(date: .omitted, time: .standard)).")
                } else {
                    Text("The server dropped events \(monitor.eventOverflowCount) times (queue overflow).")
                }
                if let queue = monitor.eventMonitor?.revisedQueueSize {
                    Text("Server queue: \(String(queue)) events per publish. A severity filter or a narrower event type sends fewer events.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DesignTokens.Spacing.sm)
            Button("Event Monitor Settings…") { showMonitorSettings = true }
                .controlSize(.small)
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .background(Color.statusConnecting.opacity(0.1))
        .accessibilityElement(children: .combine)
    }

    // Filters

    private func filterControls(compact: Bool) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Menu {
                Picker("Severity", selection: severityBinding) {
                    Text("All Severities").tag(OPCUAEvent.SeverityLevel?.none)
                    Divider()
                    ForEach(OPCUAEvent.SeverityLevel.allCases, id: \.self) { level in
                        Text(level.label).tag(Optional(level))
                    }
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: severityFilter == nil ? "line.3.horizontal.decrease.circle"
                                                            : "line.3.horizontal.decrease.circle.fill")
                    if !compact {
                        Text(severityFilter?.label ?? "All Severities")
                            .font(.caption)
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Filter the list by severity")
            .accessibilityLabel(Text("Severity Filter"))

            Menu {
                Picker("State", selection: $stateFilter) {
                    ForEach(EventStateFilter.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: stateFilter == .all ? "bolt.horizontal.circle" : "bolt.horizontal.circle.fill")
                    if !compact {
                        Text(stateFilter.title)
                            .font(.caption)
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Filter conditions by state: active, inactive or unacknowledged")
            .accessibilityLabel(Text("State Filter"))

            if mode == .alarms {
                Toggle("Show Cleared", isOn: $showClearedAlarms)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Also show alarms that are inactive and acknowledged or no longer retained (greyed out)")
            }
        }
    }

    private var severityBinding: Binding<OPCUAEvent.SeverityLevel?> {
        Binding(get: { severityFilter },
                set: { severityFilterRaw = $0?.rawValue ?? "" })
    }

    // Event monitor status

    private var monitorStatusText: Text {
        guard let active = monitor.eventMonitor else { return Text("Not Monitoring") }
        if !active.isLive { return Text("Event monitor waiting to be re-created") }
        if active.config.ofType == nil { return Text("Monitoring all events") }
        return Text("Monitoring \(active.config.eventType.name)")
    }

    private var monitorStatusColor: Color {
        guard let active = monitor.eventMonitor else { return .secondary }
        return active.isLive ? .statusConnected : .statusConnecting
    }

    private var monitorStatusButton: some View {
        Button {
            showMonitorSettings.toggle()
        } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Circle()
                    .fill(monitorStatusColor)
                    .frame(width: 7, height: 7)
                monitorStatusText
                    .lineLimit(1)
                    .truncationMode(.middle)
                if monitor.hasPendingEventMonitorChanges || monitor.eventOverflowCount > 0 {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(Color.statusConnecting)
                }
                Image(systemName: "slider.horizontal.3")
            }
            .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help(monitor.eventMonitor?.lastError.map { Text(verbatim: $0) }
              ?? Text("Event monitor: event type, fields and server-side filter. Changes take effect when applied."))
        .accessibilityLabel(Text("Event Monitor Settings"))
        .accessibilityValue(monitor.hasPendingEventMonitorChanges
                            ? Text("Changes not applied") : monitorStatusText)
        // The settings popover closes as soon as a drag starts elsewhere, so the
        // notifier is dropped here: it goes into the draft and the popover opens
        // for review and Apply.
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.sm)
                .strokeBorder(Color.accentColor, lineWidth: 2)
                .opacity(isNotifierDropTargeted ? 1 : 0)
                .allowsHitTesting(false)
        }
        .onDrop(of: NodeDragPayload.types, isTargeted: $isNotifierDropTargeted) { providers in
            NodeDragPayload.load(providers) { nodes in
                guard let node = nodes.first, !node.nodeId.isNull else { return }
                monitor.eventMonitorDraft.notifier = node.nodeId
                monitor.eventMonitorDraft.notifierName = node.displayName.isEmpty
                    ? node.nodeId.toString() : node.displayName
                showMonitorSettings = true
            }
        }
        .popover(isPresented: $showMonitorSettings, arrowEdge: .bottom) {
            EventMonitorSettingsView()
                .environment(viewModel)
        }
    }

    // List

    @ViewBuilder
    private func listArea(_ rows: [EventRow]) -> some View {
        if rows.isEmpty {
            emptyState
        } else {
            eventTable(rows)
        }
    }

    private func eventTable(_ rows: [EventRow]) -> some View {
        Group {
            if mode == .alarms {
                // State right after Severity: it decides what to do with an
                // alarm and must stay visible at the minimum window size.
                // Event Type starts hidden (header menu shows it again).
                Table(rows, selection: selectionBinding, sortOrder: $sortOrder,
                      columnCustomization: $alarmColumns) {
                    timeColumn
                    severityColumn
                    stateColumn
                    sourceColumn
                    messageColumn
                    conditionColumn
                    eventTypeColumn
                        .defaultVisibility(.hidden)
                }
            } else {
                Table(rows, selection: selectionBinding, sortOrder: $sortOrder,
                      columnCustomization: $logColumns) {
                    timeColumn
                    severityColumn
                    sourceColumn
                    messageColumn
                    eventTypeColumn
                    conditionColumn
                    stateColumn
                }
            }
        }
        .contextMenu(forSelectionType: EventRow.ID.self) { ids in
            rowMenu(ids)
        } primaryAction: { ids in
            guard let id = ids.first else { return }
            selection = [id]
            showInspector = true
        }
        .onCopyCommand {
            let events = selectedEvents
            guard !events.isEmpty else { return [] }
            return [NSItemProvider(object: events.map(plainText).joined(separator: "\n\n") as NSString)]
        }
    }

    // Columns (shared by the Event Log and Alarms tables)

    private typealias EventColumn = TableColumnContent<EventRow, KeyPathComparator<EventRow>>

    private var timeColumn: some EventColumn {
        TableColumn("Time", value: \.time) { row in
            Group {
                if row.hasTime {
                    Text(row.time, format: EventFieldFormatter.listTimeFormat)
                        .monospacedDigit()
                        .help(Text(row.time, format: EventFieldFormatter.detailTimeFormat))
                } else {
                    Text(verbatim: EventRow.noTimeText)
                        .foregroundStyle(.secondary)
                        .help(Text("The server sent no time for this event; received \(row.time.formatted(EventFieldFormatter.detailTimeFormat))"))
                }
            }
            .eventRowDimmed(row.isCleared)
        }
        .width(min: 110, ideal: 150)
        .customizationID("time")
    }

    /// Wide enough for the German header "Schweregrad".
    private var severityColumn: some EventColumn {
        TableColumn("Severity", value: \.severity) { row in
            EventSeverityLabel(severity: row.severity)
                .eventRowDimmed(row.isCleared)
        }
        .width(min: 64, ideal: 92, max: 120)
        .customizationID("severity")
    }

    private var sourceColumn: some EventColumn {
        TableColumn("Source", value: \.source) { row in
            Text(verbatim: row.source)
                .lineLimit(1)
                .help(Text(verbatim: row.event.sourceNode.toString()))
                .eventRowDimmed(row.isCleared)
        }
        .width(min: 80, ideal: 130)
        .customizationID("source")
    }

    /// An event without a Message shows a placeholder (the event type is
    /// in its own column and in the tooltip).
    private var messageColumn: some EventColumn {
        TableColumn("Message", value: \.message) { row in
            Group {
                if row.message.isEmpty {
                    Text(verbatim: EventRow.noMessageText)
                        .foregroundStyle(.tertiary)
                        .help(Text(verbatim: row.typeName))
                } else {
                    Text(verbatim: row.message)
                        .help(Text(verbatim: row.message))
                }
            }
            .lineLimit(1)
            .eventRowDimmed(row.isCleared)
        }
        .width(min: 120, ideal: 220)
        .customizationID("message")
    }

    private var eventTypeColumn: some EventColumn {
        TableColumn("Event Type", value: \.typeName) { row in
            Text(verbatim: row.typeName)
                .lineLimit(1)
                .foregroundStyle(.secondary)
                .help(Text(verbatim: row.event.eventType))
                .eventRowDimmed(row.isCleared)
        }
        .width(min: 80, ideal: 150)
        .customizationID("eventType")
    }

    private var conditionColumn: some EventColumn {
        TableColumn("Condition", value: \.conditionName) { row in
            Text(verbatim: row.conditionName)
                .lineLimit(1)
                .eventRowDimmed(row.isCleared)
        }
        .width(min: 60, ideal: 120)
        .customizationID("condition")
    }

    private var stateColumn: some EventColumn {
        TableColumn("State", value: \.stateRank) { row in
            EventStateBadges(event: row.event)
                .eventRowDimmed(row.isCleared)
        }
        .width(min: 80, ideal: 190)
        .customizationID("state")
    }

    @ViewBuilder
    private func rowMenu(_ ids: Set<EventRow.ID>) -> some View {
        let events = ids.compactMap(event(for:))
        if events.count > 1 {
            let current = uniqueConditions(events)
            let toAcknowledge = current.filter(Self.needsAcknowledge)
            let toConfirm = current.filter(Self.needsConfirm)
            Button("Acknowledge \(toAcknowledge.count) Alarms…") {
                bulkRequest = BulkConditionRequest(action: .acknowledge, events: toAcknowledge)
            }
            .disabled(toAcknowledge.isEmpty || bulkProgress != nil || viewModel.isReadOnly)
            Button("Confirm \(toConfirm.count) Alarms…") {
                bulkRequest = BulkConditionRequest(action: .confirm, events: toConfirm)
            }
            .disabled(toConfirm.isEmpty || bulkProgress != nil || viewModel.isReadOnly)
            Divider()
            sourceItems(events)
            Divider()
            Button("Copy \(events.count) Events as Text") {
                EventFieldFormatter.copy(events.map(plainText).joined(separator: "\n\n"))
            }
        } else if let id = ids.first, let event = event(for: id) {
            if event.isCondition {
                // Actions act on the condition's latest notification: servers
                // reject an outdated EventId (BadEventIdUnknown).
                let current = currentState(of: event)
                EventConditionActionItems(
                    event: current,
                    requestComment: { commentRequest = EventCommentRequest(action: $0, event: current) },
                    requestStateChange: { stateRequest = ConditionStateRequest(action: $0, event: current) })
                Divider()
            }
            sourceItems([event])
            Divider()
            Button("Copy as Text") {
                EventFieldFormatter.copy(plainText(event))
            }
            Button("Copy as JSON") {
                EventFieldFormatter.copy(EventFieldFormatter.json(of: event, includeEmpty: showEmptyFields))
            }
            Divider()
            if mode == .alarms {
                Button("Show in Event Log") { show(event, in: .log) }
                    .disabled(!log.contains(event.id))
            } else if event.conditionKey != nil {
                Button("Show in Alarms") { show(event, in: .alarms) }
            }
            Button("Show Details") {
                selection = [id]
                showInspector = true
            }
        }
    }

    /// "Show Source in Browser" (one source) and "Monitor Source Variables".
    @ViewBuilder
    private func sourceItems(_ events: [OPCUAEvent]) -> some View {
        let sources = Self.uniqueSources(events)
        if sources.count == 1, let source = sources.first {
            Button("Show Source in Browser") {
                navigationState.selectedTab = .browser
                Task { await viewModel.navigateToNode(source.nodeId) }
            }
            .disabled(!viewModel.isConnected)
        }
        Button {
            // Sources are objects (or the Server object): their variables are
            // collected the same way as for a dropped object.
            let nodes = sources.map { DraggableNodeInfo(nodeId: $0.nodeId, displayName: $0.name, nodeClass: .object) }
            viewModel.monitorStore.addCoordinator.add(nodes, from: .events, using: viewModel)
        } label: {
            if sources.count > 1 {
                Text("Monitor Variables of \(sources.count) Sources")
            } else {
                Text("Monitor Source Variables")
            }
        }
        .disabled(sources.isEmpty || !viewModel.isConnected)
        .help("Adds the variables of the event source to the Data Monitor")
    }

    /// Source nodes of `events`, first occurrence order, without duplicates.
    static func uniqueSources(_ events: [OPCUAEvent]) -> [(nodeId: OPCUANodeId, name: String)] {
        var seen: Set<OPCUANodeId> = []
        var result: [(nodeId: OPCUANodeId, name: String)] = []
        for event in events where !event.sourceNode.isNull && seen.insert(event.sourceNode).inserted {
            result.append((event.sourceNode, event.sourceName ?? event.sourceNode.toString()))
        }
        return result
    }

    // Empty states

    @ViewBuilder
    private var emptyState: some View {
        if monitor.eventMonitor == nil && log.isEmpty {
            EmptyStateView(
                icon: "bell.slash",
                title: "No Event Monitor",
                message: "Start an event monitor to receive events and alarms from the server.",
                actionTitle: "Start Event Monitoring"
            ) {
                Task { await monitor.applyEventMonitor(refreshConditions: refreshOnStart) }
            }
        } else if mode == .alarms && monitor.conditionStates.isEmpty {
            EmptyStateView(
                icon: "bell",
                title: "No Alarms",
                message: "Alarm conditions appear here once the server reports them. Use Refresh Conditions to request the current alarm states."
            )
        } else if mode == .log && log.isEmpty {
            EmptyStateView(
                icon: "exclamationmark.triangle",
                title: "No Events",
                message: "Events will appear here when they are received from the server."
            )
        } else {
            EmptyStateView(
                icon: "line.3.horizontal.decrease.circle",
                title: "No Matching Events",
                message: "No events match the current filters."
            )
        }
    }

    // Inspector

    /// Selected events that still exist.
    private var selectedEvents: [OPCUAEvent] {
        selection.compactMap(event(for:))
    }

    @ViewBuilder
    private var inspector: some View {
        let events = selectedEvents
        if events.count > 1 {
            multiSelectionSummary(events)
        } else if let event = events.first {
            let current = event.conditionKey.flatMap { monitor.conditionStates[$0] }
            EventDetailView(
                event: event,
                currentState: current,
                typeName: typeName(of: event),
                history: history(of: event),
                typeNameLookup: { monitor.eventTypeName(for: $0) },
                requestComment: { action, target in
                    commentRequest = EventCommentRequest(action: action, event: currentState(of: target))
                },
                requestStateChange: { action, target in
                    stateRequest = ConditionStateRequest(action: action, event: currentState(of: target))
                },
                showInLog: { show($0, in: .log) },
                showInAlarms: mode == .log && event.conditionKey != nil ? { show($0, in: .alarms) } : nil
            )
            .id(event.id)
        } else {
            EmptyStateView(
                icon: "sidebar.trailing",
                title: "No Event Selected",
                message: "Select an event to see all of its fields."
            )
        }
    }

    private func multiSelectionSummary(_ events: [OPCUAEvent]) -> some View {
        let current = uniqueConditions(events)
        let toAcknowledge = current.filter(Self.needsAcknowledge)
        let toConfirm = current.filter(Self.needsConfirm)
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            Text("\(events.count) events selected")
                .font(.headline)
            Text("\(toAcknowledge.count) of them wait for acknowledgement, \(toConfirm.count) for confirmation.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: DesignTokens.Spacing.sm) {
                Button("Acknowledge Selected…") {
                    bulkRequest = BulkConditionRequest(action: .acknowledge, events: toAcknowledge)
                }
                .disabled(toAcknowledge.isEmpty || bulkProgress != nil || viewModel.isReadOnly)
                Button("Confirm…") {
                    bulkRequest = BulkConditionRequest(action: .confirm, events: toConfirm)
                }
                .disabled(toConfirm.isEmpty || bulkProgress != nil || viewModel.isReadOnly)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            if viewModel.isReadOnly {
                Label("Read-only connection: acknowledging and confirming are turned off.", systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // Rows

    private func makeRows() -> [EventRow] {
        let severity = severityFilter
        let search = log.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let state = stateFilter
        switch mode {
        case .log:
            // Cached; only new events are filtered and merged in.
            let query = EventLogStore.RowQuery(severity: severity, state: state, search: search,
                                               sortOrder: sortOrder, typeNameToken: monitor.serverEventTypes.count)
            _ = log.revision
            return log.rows(for: query) { event, sequence in
                makeRow(event, sequence: sequence, severity: severity, state: state, search: search, cleared: false)
            }
        case .alarms:
            var rows: [EventRow] = []
            for event in monitor.conditionStates.values {
                let cleared = event.isClearedAlarm
                if cleared && !showClearedAlarms { continue }
                if let row = makeRow(event, sequence: 0, severity: severity, state: state, search: search, cleared: cleared) {
                    rows.append(row)
                }
            }
            return EventRow.sorted(rows, using: sortOrder)
        }
    }

    private func makeRow(_ event: OPCUAEvent, sequence: Int, severity: OPCUAEvent.SeverityLevel?,
                         state: EventStateFilter, search: String, cleared: Bool) -> EventRow? {
        if let severity, event.severityLevel != severity { return nil }
        guard state.matches(event) else { return nil }
        let row = EventRow(
            id: rowID(for: event),
            event: event,
            time: event.timestamp,
            severity: Int(event.severity),
            source: event.sourceName ?? event.sourceNode.toString(),
            message: event.message,
            typeName: typeName(of: event),
            conditionName: event.conditionName ?? "",
            stateRank: event.attentionRank,
            isCleared: cleared,
            sequence: sequence,
            hasTime: event.hasTimestamp)
        if !search.isEmpty && !matches(row, search) { return nil }
        return row
    }

    private func matches(_ row: EventRow, _ search: String) -> Bool {
        [row.message, row.source, row.typeName, row.conditionName,
         row.event.eventType, row.event.sourceNode.toString()]
            .contains { $0.localizedCaseInsensitiveContains(search) }
    }

    private func rowID(for event: OPCUAEvent) -> String {
        if mode == .alarms, let key = event.conditionKey { return Self.conditionPrefix + key }
        return event.id.uuidString
    }

    /// Event for a row id, also when the row is currently filtered out.
    private func event(for id: EventRow.ID) -> OPCUAEvent? {
        if id.hasPrefix(Self.conditionPrefix) {
            return monitor.conditionStates[String(id.dropFirst(Self.conditionPrefix.count))]
        }
        guard let uuid = UUID(uuidString: id) else { return nil }
        return log.event(id: uuid)
    }

    /// The condition's latest notification (current EventId and state), or
    /// the event itself when it is no condition or no longer tracked.
    private func currentState(of event: OPCUAEvent) -> OPCUAEvent {
        event.conditionKey.flatMap { monitor.conditionStates[$0] } ?? event
    }

    /// One entry per condition, in its latest state: Event Log rows of the
    /// same alarm would otherwise each send a call that the server rejects
    /// after the first (BadConditionBranchAlreadyAcked, BadEventIdUnknown).
    private func uniqueConditions(_ events: [OPCUAEvent]) -> [OPCUAEvent] {
        Self.uniqueConditions(events, resolve: currentState(of:))
    }

    /// Resolves each event with `resolve` and keeps the first per condition
    /// key (events without a key by id), in input order.
    static func uniqueConditions(_ events: [OPCUAEvent],
                                 resolve: (OPCUAEvent) -> OPCUAEvent) -> [OPCUAEvent] {
        var seen: Set<String> = []
        var result: [OPCUAEvent] = []
        for event in events {
            let current = resolve(event)
            let key = current.conditionKey ?? event.conditionKey ?? event.id.uuidString
            if seen.insert(key).inserted { result.append(current) }
        }
        return result
    }

    static func needsAcknowledge(_ event: OPCUAEvent) -> Bool {
        event.isAcknowledgeable && event.isAcknowledged == false
    }

    static func needsConfirm(_ event: OPCUAEvent) -> Bool {
        event.isAcknowledgeable && event.isAcknowledged == true && event.isConfirmed == false
    }

    private func typeName(of event: OPCUAEvent) -> String {
        monitor.eventTypeName(for: event.eventType) ?? event.eventType
    }

    private func history(of event: OPCUAEvent) -> [OPCUAEvent] {
        guard let key = event.conditionKey else { return [] }
        return log.history(conditionKey: key)
    }

    private func plainText(_ event: OPCUAEvent) -> String {
        EventFieldFormatter.plainText(of: event, includeEmpty: showEmptyFields,
                                      typeName: { monitor.eventTypeName(for: $0) })
    }

    // Selection across modes

    /// Keeps the same events/conditions selected when the mode changes.
    private func remapSelection(to newMode: EventViewMode) {
        let current = selection
        guard !current.isEmpty else { return }
        var mapped: Set<EventRow.ID> = []
        for id in current {
            let isConditionID = id.hasPrefix(Self.conditionPrefix)
            switch newMode {
            case .alarms where !isConditionID:
                if let key = event(for: id)?.conditionKey { mapped.insert(Self.conditionPrefix + key) }
            case .log where isConditionID:
                if let event = event(for: id), log.contains(event.id) { mapped.insert(event.id.uuidString) }
            default:
                mapped.insert(id)
            }
        }
        selection = mapped
    }

    private func show(_ event: OPCUAEvent, in newMode: EventViewMode) {
        let id = newMode == .alarms
            ? event.conditionKey.map { Self.conditionPrefix + $0 }
            : event.id.uuidString
        mode = newMode
        selection = id.map { [$0] } ?? []
        showInspector = true
    }

    // Export

    private func exportCSV(_ rows: [EventRow]) {
        let header = ["Time", "Severity", "Source", "SourceNode", "Message", "EventType", "Condition", "State"]
        var lines = [MonitorExport.line(header, separator: ",")]
        for row in rows {
            lines.append(MonitorExport.line([
                row.hasTime ? MonitorExport.timestamp(row.time) : EventRow.noTimeText, String(row.severity), row.source,
                row.event.sourceNode.toString(), row.message, row.typeName, row.conditionName,
                EventConditionBadge.stateText(for: row.event),
            ], separator: ","))
        }
        MonitorExport.save(Data((lines.joined(separator: "\n") + "\n").utf8),
                           suggestedName: "Events \(MonitorExport.fileStamp()).csv", type: .commaSeparatedText)
    }

    private func exportJSON(_ rows: [EventRow]) {
        let objects = rows.map { EventFieldFormatter.json(of: $0.event, includeEmpty: showEmptyFields) }
        let text = "[\n" + objects.joined(separator: ",\n") + "\n]\n"
        MonitorExport.save(Data(text.utf8), suggestedName: "Events \(MonitorExport.fileStamp()).json", type: .json)
    }

    // Actions

    private func perform(_ request: EventCommentRequest, comment: String) {
        // A newer notification may have arrived while the comment was typed:
        // the server only accepts the condition's latest EventId.
        let event = currentState(of: request.event)
        Task {
            switch request.action {
            case .acknowledge: await viewModel.acknowledgeEvent(event, comment: comment)
            case .confirm:     await viewModel.confirmEvent(event, comment: comment)
            case .addComment:  await viewModel.addEventComment(event, comment: comment)
            }
        }
    }

    /// One call per alarm, one after the other, with progress and a single
    /// summary instead of an alert per failure.
    private func performBulk(_ request: BulkConditionRequest, comment: String) {
        let service = viewModel.opcuaService
        let confirm = request.action == .confirm
        // The latest EventId of each condition, taken when the user submits;
        // alarms someone else handled meanwhile are skipped.
        let events = uniqueConditions(request.events)
            .filter(confirm ? Self.needsConfirm : Self.needsAcknowledge)
        guard !events.isEmpty else {
            ToastManager.shared.info(String(localized: "The selected alarms need no action any more"))
            return
        }
        bulkProgress = (0, events.count)
        Task {
            var failures: [String] = []
            for (index, event) in events.enumerated() {
                do {
                    try await service.acknowledgeCondition(event, comment: comment, confirm: confirm)
                } catch {
                    failures.append("\(event.displayTitle): \(OPCUAError.describe(error))")
                }
                bulkProgress = (index + 1, events.count)
            }
            bulkProgress = nil
            let done = events.count - failures.count
            if failures.isEmpty {
                ToastManager.shared.success(confirm ? String(localized: "\(done) alarms confirmed")
                                                    : String(localized: "\(done) alarms acknowledged"))
            } else {
                let details = failures.prefix(5).joined(separator: "\n")
                    + (failures.count > 5 ? "\n…" : "")
                ToastManager.shared.warning(String(localized: "\(done) of \(events.count) alarms done, \(failures.count) failed"),
                                            message: details)
            }
        }
    }
}

/// Acknowledge or confirm several alarms with one comment.
struct BulkConditionRequest: Identifiable {
    let id = UUID()
    let action: ConditionCommentAction
    let events: [OPCUAEvent]
}

private extension View {
    /// Cleared alarms stay visible but recede.
    func eventRowDimmed(_ dimmed: Bool) -> some View {
        opacity(dimmed ? 0.5 : 1)
    }
}

// Condition comment input

/// Alarms & Conditions actions that carry a comment.
enum ConditionCommentAction: Identifiable {
    case acknowledge, confirm, addComment

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .acknowledge: return "Acknowledge Event"
        case .confirm:     return "Confirm Event"
        case .addComment:  return "Add Comment"
        }
    }

    var submitTitle: LocalizedStringKey {
        switch self {
        case .acknowledge: return "Acknowledge"
        case .confirm:     return "Confirm"
        case .addComment:  return "Add Comment"
        }
    }

    /// AddComment needs text; Acknowledge/Confirm accept an empty comment.
    var requiresComment: Bool { self == .addComment }
}

/// Comment entry for Acknowledge / Confirm (optional) and Add Comment (required).
struct ConditionCommentSheet: View {
    let action: ConditionCommentAction
    let eventTitle: String
    let onSubmit: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var comment = ""

    private var trimmedComment: String {
        comment.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        !action.requiresComment || !trimmedComment.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(action.title)
                .font(.headline)

            Text(verbatim: eventTitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            TextField("Comment", text: $comment,
                      prompt: action.requiresComment ? Text("Comment (required)") : Text("Comment (optional)"),
                      axis: .vertical)
                .labelsHidden()
                .lineLimit(3...6)
                .textFieldStyle(.roundedBorder)

            if action.requiresComment && trimmedComment.isEmpty {
                Text("Enter a comment to add it to the condition.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(action.submitTitle) {
                    onSubmit(trimmedComment)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

#Preview {
    EventsView()
        .environment(MainViewModel())
        .environment(NavigationState())
}
