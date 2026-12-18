//
//  EnhancedDataMonitorView.swift
//  OPC_player
//
//  Enhanced real-time data monitoring view with sparklines and trend indicators
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import UniformTypeIdentifiers

struct EnhancedDataMonitorView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.defaultMinListRowHeight) private var defaultRowHeight
    /// Several items to stop; asked first.
    @State private var pendingStop: [OPCUAMonitoredItem] = []
    @State private var confirmResetTrends = false
    @State private var writeItem: OPCUAMonitoredItem?
    @State private var settingsItem: OPCUAMonitoredItem?
    /// Boolean value to flip; asked first (it writes to the plant).
    @State private var pendingToggle: MonitorToggleRequest?
    @State private var columnCustomization = TableColumnCustomization<OPCUAMonitoredItem>()
    @State private var columnsLoaded = false

    /// Where this monitor is shown: main tab, own window or side panel.
    var placement: MonitorPlacement = .tab
    private var isInSeparateWindow: Bool { placement == .window }
    private var isPanel: Bool { placement == .panel || placement == .topPanel }
    @AppStorage(MonitorPanelPosition.storageKey) private var panelPosition: MonitorPanelPosition = .trailing
    private var addOrigin: MonitorAddCoordinator.Origin { isPanel ? .panel : .monitor }

    // Preferences persist; search, selection and timestamps live in
    // NavigationState and trends/pause in MonitorSessionStore, so all of
    // it survives tab switches, moving between windows and reconnects.
    @AppStorage("monitorDisplayMode") private var displayMode: DisplayMode = .cards
    @AppStorage(MonitorDensity.storageKey) private var density: MonitorDensity = .standard
    @AppStorage(MonitorDensity.hidesSparklinesKey) private var compactHidesSparklines = false
    @AppStorage(MonitorSortKey.storageKey) private var sortKey: MonitorSortKey = .added
    @AppStorage(MonitorSortKey.ascendingKey) private var sortAscending = true
    @AppStorage("monitorTableColumns") private var storedColumns = Data()

    private var store: MonitorSessionStore { viewModel.monitorStore }
    private var nav: Bindable<NavigationState> { Bindable(navigationState) }
    private var isPaused: Bool { store.isPaused }
    // The side panel is narrow, so it always uses the compact layout.
    private var isCompact: Bool { density.isCompact || isPanel }
    private var showsSparklines: Bool { !(isCompact && compactHidesSparklines) }
    /// Values are the last ones received before the connection dropped.
    private var isStale: Bool { !viewModel.isConnected }

    /// Samples per sparkline.
    static let sparklinePoints = 60

    private var showTimestamps: Bool {
        navigationState.monitorShowTimestamps ?? AppSettings.showTimestamps
    }

    private var selectedItemID: OPCUAMonitoredItem.ID? {
        get { navigationState.monitorSelectedItemID }
        nonmutating set { navigationState.monitorSelectedItemID = newValue }
    }

    enum DisplayMode: String, CaseIterable {
        case table = "Table"
        case cards = "Cards"
        case dashboard = "Dashboard"

        var icon: String {
            switch self {
            case .table: return "tablecells"
            case .cards: return "square.grid.2x2"
            case .dashboard: return "chart.bar.xaxis"
            }
        }

        /// Localized picker label (rawValue stays the English key for tags).
        var label: LocalizedStringKey {
            switch self {
            case .table:     return "Table"
            case .cards:     return "Cards"
            case .dashboard: return "Dashboard"
            }
        }

        var shortcut: KeyEquivalent {
            switch self {
            case .table:     return "1"
            case .cards:     return "2"
            case .dashboard: return "3"
            }
        }
    }

    var body: some View {
        let items = store.displayItems(search: navigationState.monitorSearchText,
                                       sortKey: sortKey, ascending: sortAscending)
        return VStack(spacing: 0) {
            if placement == .panel {
                panelToolbar(itemCount: items.count)
            } else {
                toolbar(itemCount: items.count)
            }

            Divider()

            connectionBanner

            ZStack {
                if store.currentItems.isEmpty {
                    emptyState
                } else {
                    monitorContent(items)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Nodes dragged from the browser (objects add all their variables).
        // On the whole view, toolbar included, so a table that takes drags
        // itself still leaves a drop area.
        .monitorNodeDropTarget(viewModel: viewModel, origin: addOrigin)
        .monitorAddFlow(addOrigin)
        .background { shortcutButtons }
        // The chart and scrolling follow one item; keep it inside the selection.
        .onChange(of: navigationState.monitorSelection) { _, selection in
            if selection.count == 1 {
                selectedItemID = selection.first
            } else if let current = selectedItemID, !selection.contains(current) {
                selectedItemID = selection.first
            }
        }
        // ⌫ removes the selected items (asks first for more than one).
        .onDeleteCommand {
            let selected = selectedItems
            guard !selected.isEmpty else { return }
            if selected.count == 1 { stopMonitoring(selected) } else { pendingStop = selected }
        }
        .confirmationDialog(Text("Stop monitoring \(pendingStop.count) items?"),
                            isPresented: Binding(get: { !pendingStop.isEmpty },
                                                 set: { if !$0 { pendingStop = [] } }),
                            titleVisibility: .visible) {
            Button("Stop Monitoring", role: .destructive) {
                stopMonitoring(pendingStop)
                pendingStop = []
            }
            Button("Cancel", role: .cancel) { pendingStop = [] }
        } message: {
            Text("The monitored items are deleted on the server. Their sparklines are discarded.")
        }
        .confirmationDialog(Text("Reset all trends and statistics?"), isPresented: $confirmResetTrends,
                            titleVisibility: .visible) {
            Button("Reset Trends", role: .destructive) { store.clearHistories() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Sparklines, charts and the minimum and maximum since added start over. The monitored items stay.")
        }
        .sheet(item: $writeItem) { item in
            MonitorWriteValueSheet(item: item, onShowAttributes: { show(item, in: .attributes) })
                .environment(viewModel)
        }
        .sheet(item: $settingsItem) { item in
            MonitorItemSettingsSheet(item: item)
                .environment(viewModel)
        }
        .confirmationDialog(Text(verbatim: pendingToggle?.title ?? ""),
                            isPresented: Binding(get: { pendingToggle != nil }, set: { if !$0 { pendingToggle = nil } }),
                            titleVisibility: .visible, presenting: pendingToggle) { request in
            Button(request.newValue ? "Set to True" : "Set to False") {
                write(request)
                pendingToggle = nil
            }
            Button("Cancel", role: .cancel) { pendingToggle = nil }
        } message: { _ in
            Text("The value is written to the server at once.")
        }
        .onAppear(perform: loadColumns)
        .onChange(of: columnCustomization) { _, customization in
            guard columnsLoaded, let data = try? JSONEncoder().encode(customization) else { return }
            storedColumns = data
        }
    }

    // Toolbar

    private func toolbar(itemCount: Int) -> some View {
        HStack(spacing: isCompact ? DesignTokens.Spacing.sm : DesignTokens.Spacing.md) {
            // Stats only: the window title (tab, separate window) or the
            // panel's place already names the monitor. The badge gives way
            // to the symbol alone as the space shrinks.
            ViewThatFits(in: .horizontal) {
                titleBlock(itemCount: itemCount, showsBadge: true)
                titleBlock(itemCount: itemCount, showsBadge: false)
            }
            .layoutPriority(1)

            Spacer(minLength: DesignTokens.Spacing.sm)

            // Wide enough for the German placeholder.
            MonitorSearchField(text: nav.monitorSearchText)
                .frame(minWidth: 130, maxWidth: 200)

            ToolbarDivider()

            // Labels collapse to icons when the window is narrow.
            ViewThatFits(in: .horizontal) {
                displayModePicker(iconsOnly: isCompact)
                displayModePicker(iconsOnly: true)
            }

            ToolbarDivider()

            HStack(spacing: DesignTokens.Spacing.sm) {
                MonitorLayoutMenu()

                MonitorTargetSubscriptionPicker()

                Toggle(isOn: Binding(get: { showTimestamps },
                                     set: { navigationState.monitorShowTimestamps = $0 })) {
                    Image(systemName: "clock")
                }
                .toggleStyle(.button)
                .help("Show timestamps")
                .accessibilityLabel(Text("Show timestamps"))

                pauseButton
                    .buttonStyle(.bordered)

                actionsMenu
            }
            .controlSize(isCompact ? .small : .regular)

            ToolbarDivider()

            windowButton
                .controlSize(isCompact ? .small : .regular)
        }
        .padding(.horizontal, isCompact ? DesignTokens.Spacing.sm : DesignTokens.Spacing.md)
        .padding(.vertical, isCompact ? DesignTokens.Spacing.xs : DesignTokens.Spacing.sm)
        .background(.bar)
    }

    private func titleBlock(itemCount: Int, showsBadge: Bool) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "chart.line.uptrend.xyaxis")
                .font(isCompact ? .body : .title3)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)

            if showsBadge, itemCount > 0 {
                Badge(
                    verbatim: String(localized: "\(itemCount) items"),
                    color: .accentColor,
                    style: .subtle
                )
            }

            if isPaused {
                if showsBadge {
                    Label("Paused", systemImage: "pause.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                } else {
                    Image(systemName: "pause.circle.fill")
                        .foregroundStyle(.secondary)
                        .help("Paused")
                        .accessibilityLabel(Text("Paused"))
                }
            }
        }
        // The count stays available to VoiceOver when the badge is hidden.
        .accessibilityElement(children: .combine)
        .accessibilityValue(itemCount > 0 && !showsBadge ? Text("\(itemCount) items") : Text(verbatim: ""))
    }

    private var pauseButton: some View {
        Button {
            store.togglePause(currentItems: store.items)
        } label: {
            Image(systemName: isPaused ? "play.fill" : "pause.fill")
        }
        .help(isPaused ? "Resume updates" : "Pause updates (values keep being recorded)")
        .accessibilityLabel(Text(isPaused ? "Resume updates" : "Pause updates"))
    }

    /// Export, copy, reset and remove-all; replaces single-purpose buttons.
    private var actionsMenu: some View {
        Menu {
            Button("Export Items as CSV…") { export(store.currentItems) }
                .disabled(store.currentItems.isEmpty)
            Button("Copy Items as Text") { copy(store.currentItems) }
                .disabled(store.currentItems.isEmpty)
            Divider()
            Button("Reset Trends and Statistics…") { confirmResetTrends = true }
            Divider()
            Button("Stop Monitoring All Items…", role: .destructive) { pendingStop = store.currentItems }
                .disabled(store.currentItems.isEmpty || !viewModel.isConnected)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Export, copy and reset")
        .accessibilityLabel(Text("More Actions"))
    }

    /// Panel position switch (right ↔ top) and close button.
    private var panelControls: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Button {
                panelPosition = panelPosition == .top ? .trailing : .top
            } label: {
                Image(systemName: panelPosition == .top ? "rectangle.split.2x1" : "rectangle.split.1x2")
            }
            .buttonStyle(.borderless)
            .help(panelPosition == .top ? "Show the panel at the right" : "Show the panel at the top")
            .accessibilityLabel(Text(panelPosition == .top ? "Show the panel at the right" : "Show the panel at the top"))

            Button {
                navigationState.showMonitorPanel = false
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Hide Data Monitor Panel")
            .accessibilityLabel(Text("Hide Data Monitor Panel"))
        }
    }

    /// Two short rows that fit the narrow side panel.
    private func panelToolbar(itemCount: Int) -> some View {
        VStack(spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "chart.line.uptrend.xyaxis")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text("Data Monitor")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if itemCount > 0 {
                    // In a narrow panel the title shortens before the count.
                    Badge(verbatim: String(localized: "\(itemCount) items"),
                          color: .accentColor, style: .subtle)
                        .layoutPriority(1)
                }
                if isPaused {
                    Image(systemName: "pause.circle.fill")
                        .foregroundStyle(.secondary)
                        .help("Paused")
                        .accessibilityLabel(Text("Paused"))
                }
                Spacer(minLength: DesignTokens.Spacing.xs)
                panelControls
            }
            // One row when the search field keeps a usable width, otherwise
            // the search field gets its own row so no control is cut off in
            // a narrow panel.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    MonitorSearchField(text: nav.monitorSearchText)
                        .frame(minWidth: 100, idealWidth: 100, maxWidth: .infinity)
                    panelToolbarButtons
                }
                VStack(spacing: DesignTokens.Spacing.xs) {
                    MonitorSearchField(text: nav.monitorSearchText)
                        .frame(maxWidth: .infinity)
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Spacer(minLength: 0)
                        panelToolbarButtons
                    }
                }
            }
            .controlSize(.small)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .background(.bar)
    }

    private var panelToolbarButtons: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            displayModePicker(iconsOnly: true)
            MonitorLayoutMenu()
            pauseButton
            actionsMenu
        }
        .fixedSize()
    }

    private func displayModePicker(iconsOnly: Bool) -> some View {
        Picker("Display", selection: $displayMode) {
            ForEach(DisplayMode.allCases, id: \.self) { mode in
                Group {
                    if iconsOnly {
                        Label(mode.label, systemImage: mode.icon)
                            .labelStyle(.iconOnly)
                    } else {
                        Label(mode.label, systemImage: mode.icon)
                    }
                }
                .help(Text(mode.label))
                .tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    /// ⌃⌘1–3 switch the display mode, ⌃⌘P pauses (⌘1–6 select tabs).
    private var shortcutButtons: some View {
        Group {
            ForEach(DisplayMode.allCases, id: \.self) { mode in
                Button(mode.label) { displayMode = mode }
                    .keyboardShortcut(mode.shortcut, modifiers: [.command, .control])
            }
            Button(isPaused ? "Resume updates" : "Pause updates") {
                store.togglePause(currentItems: store.items)
            }
            .keyboardShortcut("p", modifiers: [.command, .control])
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var windowButton: some View {
        if isPanel {
            panelControls
        } else if isInSeparateWindow {
            Button {
                MonitorWindowDocking.moveBack(navigationState, openWindow: openWindow, dismissWindow: dismissWindow)
            } label: {
                Image(systemName: "pip.enter")
            }
            .buttonStyle(.bordered)
            .help("Move Back to Main Window")
            .accessibilityLabel(Text("Move Back to Main Window"))
        } else {
            Button {
                MonitorWindowDocking.popOut(navigationState, openWindow: openWindow)
            } label: {
                Image(systemName: "macwindow.badge.plus")
            }
            .buttonStyle(.bordered)
            .help("Open in Separate Window")
            .accessibilityLabel(Text("Open in Separate Window"))
        }
    }

    // Connection state

    /// Reconnecting, or the automatic reconnect stopped: the hosting window
    /// shows ReconnectBanner (main window and monitor window alike).
    private var isInterrupted: Bool {
        viewModel.isReconnecting || AttentionRules.reconnectStopped(viewModel)
    }

    @ViewBuilder
    private var connectionBanner: some View {
        if !viewModel.isConnected, !store.currentItems.isEmpty {
            if !isInterrupted {
                MonitorBanner(icon: "bolt.horizontal.circle", tint: .orange) {
                    Text("Not connected. The values are the last ones received.")
                } action: {
                    EmptyView()
                }
            }
        } else if store.isRestoring {
            MonitorBanner(icon: nil, tint: .accentColor) {
                Text("Restoring monitored items…")
            } action: {
                EmptyView()
            }
        } else if store.pendingItemCount > 0 {
            MonitorBanner(icon: "exclamationmark.triangle", tint: .orange) {
                Text("\(store.pendingItemCount) monitored items could not be re-created yet. They are retried automatically.")
            } action: {
                Button("Retry Now") { viewModel.opcuaService.retryPendingRestore() }
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if store.isRestoring || store.pendingItemCount > 0 || viewModel.isReconnecting {
            // Not empty, only in flux: no "drag nodes here" while items come back.
            VStack(spacing: DesignTokens.Spacing.md) {
                ProgressView()
                if viewModel.isReconnecting {
                    Text("Waiting for the connection…")
                        .font(.headline)
                } else if store.pendingItemCount > 0 {
                    Text("Restoring \(store.pendingItemCount) monitored items…")
                        .font(.headline)
                } else {
                    Text("Restoring monitored items…")
                        .font(.headline)
                }
                Text("The monitored items are re-created on the server.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .padding()
        } else {
            let canAddSelected = viewModel.isConnected && viewModel.selectedNode?.isMonitorable == true
            EmptyStateView(
                icon: "tray.and.arrow.down",
                title: "No Monitored Items",
                message: "Drag nodes here from the Node Browser. Objects and folders add all of their variables.",
                actionTitle: canAddSelected ? "Monitor Selected Node" : nil,
                action: canAddSelected ? { addSelectedToMonitor() } : nil
            )
        }
    }

    // Monitor Content

    @ViewBuilder
    private func monitorContent(_ items: [OPCUAMonitoredItem]) -> some View {
        switch displayMode {
        case .table:
            tableView(items)
        case .cards:
            cardsView(items)
        case .dashboard:
            dashboardView(items)
        }
    }

    // Table View

    private func tableView(_ items: [OPCUAMonitoredItem]) -> some View {
        Table(items, selection: nav.monitorSelection, sortOrder: tableSortOrder,
              columnCustomization: $columnCustomization) {
            // At most ten columns per builder: status code and quality share one.
            TableColumn("Status") { item in
                statusCell(item)
            }
            // Narrow: quality mark and status name need little room, and
            // the value must stay visible at the minimum window size.
            .width(min: isCompact ? 38 : 50, ideal: isCompact ? 80 : 100, max: 160)
            .customizationID("status")

            TableColumn("Node", value: \.monitorSortName) { item in
                nodeCell(item)
            }
            .width(min: isCompact ? 110 : 150, ideal: isCompact ? 170 : 200, max: 280)
            .customizationID("node")

            TableColumn("Node ID") { item in
                Text(verbatim: item.monitorNodeIdKey)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(Text(verbatim: item.monitorNodeIdKey))
            }
            .width(min: 90, ideal: 160)
            .customizationID("nodeId")
            .defaultVisibility(isCompact ? .visible : .hidden)

            TableColumn("Value") { item in
                valueCell(item)
            }
            .width(min: 100, ideal: isCompact ? 170 : 180)
            .customizationID("value")

            if showsSparklines {
                TableColumn("Trend") { item in
                    trendCell(item)
                }
                .width(isCompact ? 70 : 100)
                .customizationID("trend")
            }

            TableColumn("Type") { item in
                if let value = item.lastValue {
                    Badge(verbatim: Self.typeName(of: value.value), color: .blue, style: .subtle)
                }
            }
            // Resizable: badges like "DateTime" or "LocalizedText" need more.
            .width(min: 64, ideal: isCompact ? 72 : 84)
            .customizationID("type")

            TableColumn("Source Time") { item in
                timeCell(item.lastValue?.sourceTimestamp)
            }
            .width(min: 80, ideal: 110)
            .customizationID("sourceTime")
            .defaultVisibility(.hidden)

            TableColumn("Server Time") { item in
                timeCell(item.lastValue?.serverTimestamp)
            }
            .width(min: 80, ideal: 110)
            .customizationID("serverTime")
            .defaultVisibility(.hidden)

            if showTimestamps {
                TableColumn("Updated", value: \.monitorSortDate) { item in
                    timeCell(item.lastUpdateTime)
                }
                .width(80)
                .customizationID("updated")
            }

            TableColumn("Subscription") { item in
                Text("#\(String(item.subscriptionId)) · \(item.samplingInterval.formatted(.number.precision(.fractionLength(0...1)))) ms")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(Text("Subscription \(String(item.subscriptionId)), sampling interval, \(MonitoringModeDot.name(for: item.monitoringMode))"))
            }
            .width(min: 70, ideal: 110)
            .customizationID("subscription")
            .defaultVisibility(.hidden)
        }
        .contextMenu(forSelectionType: OPCUAMonitoredItem.ID.self) { ids in
            itemContextMenu(for: ids)
        } primaryAction: { ids in
            // Double-click: the item's attributes.
            if ids.count == 1, let id = ids.first, let item = store.item(for: id) {
                show(item, in: .attributes)
            }
        }
        .onCopyCommand { copyProviders() }
        .environment(\.defaultMinListRowHeight, isCompact ? 18 : defaultRowHeight)
        .font(isCompact ? .caption : .body)
    }

    /// Monitoring mode, quality and the status code name (explained on hover).
    private func statusCell(_ item: OPCUAMonitoredItem) -> some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            // Reporting is the normal case; a green dot next to the green
            // quality mark would be two marks for one state.
            if item.monitoringMode != .reporting {
                MonitoringModeDot(mode: item.monitoringMode, size: isCompact ? 6 : 8)
            }
            if let status = item.lastValue?.status {
                DataQualityIndicator(quality: status.monitorQuality)
                Text(verbatim: status.name)
                    .font(isCompact ? .caption2 : .caption)
                    .foregroundStyle(status.isGood ? Color.secondary : status.monitorValueColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .help(Text(verbatim: item.lastValue?.status.explained ?? ""))
    }

    @ViewBuilder
    private func nodeCell(_ item: OPCUAMonitoredItem) -> some View {
        if isCompact {
            // Single line; the node id has its own column.
            Text(item.displayName)
                .fontWeight(.medium)
                .lineLimit(1)
                .help(item.monitorNodeIdKey)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayName)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text(item.monitorNodeIdKey)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    @ViewBuilder
    private func valueCell(_ item: OPCUAMonitoredItem) -> some View {
        if let value = item.lastValue {
            HStack(spacing: DesignTokens.Spacing.sm) {
                MonitorValueLabel(value: value.value.typedValue,
                                  font: (isCompact ? Font.caption : Font.body).weight(.medium))
                    .foregroundStyle(isStale ? Color.secondary : value.status.monitorValueColor)
                    .monospacedDigit()

                if let trend = store.trend(for: item), !trend.isEmpty {
                    TrendIndicatorView(trend: trend.trend().indicatorTrend, size: isCompact ? 8 : 10)
                }
            }
        } else {
            Text(verbatim: "-")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func trendCell(_ item: OPCUAMonitoredItem) -> some View {
        let height: CGFloat = isCompact ? 14 : 24
        if let trend = store.trend(for: item), trend.count >= 2 {
            let values = trend.recentValues(Self.sparklinePoints)
            MonitorSparkline(values: values, color: isStale ? .secondary : .accentColor, height: height)
                .frame(width: isCompact ? 60 : 80)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: MonitorTrendSummary.text(values: values, direction: trend.trend())))
        } else {
            Rectangle()
                .fill(.thinMaterial)
                .frame(width: isCompact ? 60 : 80, height: height)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .accessibilityLabel(Text("No trend data"))
        }
    }

    @ViewBuilder
    private func timeCell(_ date: Date?) -> some View {
        if let date {
            Text(date.formatted(date: .omitted, time: .standard))
                .font(isCompact ? .caption2 : .caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .help(Text(date, format: EventFieldFormatter.detailTimeFormat))
        } else {
            Text(verbatim: "-")
                .foregroundStyle(.tertiary)
        }
    }

    /// Table header sort state mapped onto the persisted sort key.
    private var tableSortOrder: Binding<[KeyPathComparator<OPCUAMonitoredItem>]> {
        Binding(
            get: {
                let order: SortOrder = sortAscending ? .forward : .reverse
                switch sortKey {
                case .name: return [KeyPathComparator(\OPCUAMonitoredItem.monitorSortName, order: order)]
                case .updated: return [KeyPathComparator(\OPCUAMonitoredItem.monitorSortDate, order: order)]
                case .added, .nodeId: return []
                }
            },
            set: { comparators in
                guard let first = comparators.first else { return }
                if first.keyPath == \OPCUAMonitoredItem.monitorSortName {
                    sortKey = .name
                } else if first.keyPath == \OPCUAMonitoredItem.monitorSortDate {
                    sortKey = .updated
                }
                sortAscending = first.order == .forward
            }
        )
    }

    private func loadColumns() {
        defer { columnsLoaded = true }
        guard !columnsLoaded, !storedColumns.isEmpty,
              let decoded = try? JSONDecoder().decode(TableColumnCustomization<OPCUAMonitoredItem>.self, from: storedColumns)
        else { return }
        columnCustomization = decoded
    }

    // Cards View

    private func cardsView(_ items: [OPCUAMonitoredItem]) -> some View {
        let spacing = isCompact ? DesignTokens.Spacing.sm : DesignTokens.Spacing.md
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [
                    // Top aligned: cards without a sparkline are shorter
                    // and would otherwise float to the middle of the row.
                    GridItem(.adaptive(minimum: isCompact ? 170 : 260, maximum: isCompact ? 280 : 400),
                             spacing: spacing, alignment: .top)
                ], spacing: spacing) {
                    ForEach(items) { item in
                        let isSelected = navigationState.monitorSelection.contains(item.id)
                        let trend = store.trend(for: item)
                        Button {
                            selectCard(item, in: items)
                        } label: {
                            EnhancedDataCard(
                                item: item,
                                trend: trend,
                                showTimestamp: showTimestamps,
                                isSelected: isSelected,
                                isCompact: isCompact,
                                showsSparkline: showsSparklines,
                                isStale: isStale
                            )
                            .contentShape(.rect(cornerRadius: isCompact ? DesignTokens.Radius.md : DesignTokens.Radius.lg))
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(verbatim: EnhancedDataCard.accessibilitySummary(item: item, trend: trend)))
                        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : [.isButton])
                        .accessibilityHint(Text("⌘-click adds to the selection, ⇧-click selects a range"))
                        // Double-click: the item's attributes (as in the table).
                        .simultaneousGesture(TapGesture(count: 2).onEnded { show(item, in: .attributes) })
                        .contextMenu { itemContextMenu(contextItems(for: item, in: items)) }
                        .id(item.id)
                    }
                }
                .padding(spacing)
            }
            .onAppear {
                // Back from another tab: keep the selected card in view.
                if let selectedItemID { proxy.scrollTo(selectedItemID, anchor: .center) }
            }
            .onCopyCommand { copyProviders() }
        }
    }

    /// Click selects one card; ⌘-click toggles it; ⇧-click selects the range
    /// from the primary card (same as a table).
    private func selectCard(_ item: OPCUAMonitoredItem, in items: [OPCUAMonitoredItem]) {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        var selection = navigationState.monitorSelection
        if flags.contains(.shift), let anchor = selectedItemID,
           let from = items.firstIndex(where: { $0.id == anchor }),
           let to = items.firstIndex(where: { $0.id == item.id }) {
            selection = Set(items[min(from, to)...max(from, to)].map(\.id))
        } else if flags.contains(.command) {
            if selection.contains(item.id) { selection.remove(item.id) } else { selection.insert(item.id) }
        } else {
            selection = [item.id]
        }
        navigationState.monitorSelection = selection
        if selection.contains(item.id) { selectedItemID = item.id }
    }

    /// A right-click on a selected card acts on the whole selection.
    private func contextItems(for item: OPCUAMonitoredItem, in items: [OPCUAMonitoredItem]) -> [OPCUAMonitoredItem] {
        let selection = navigationState.monitorSelection
        guard selection.count > 1, selection.contains(item.id) else { return [item] }
        return items.filter { selection.contains($0.id) }
    }

    // Dashboard View

    /// Chart beside the list; stacked in the narrow side panel.
    @ViewBuilder
    private func dashboardView(_ items: [OPCUAMonitoredItem]) -> some View {
        if placement == .panel {
            VSplitView {
                dashboardChart(items)
                    .frame(minHeight: 200, idealHeight: 280)
                dashboardList(items)
                    .frame(minHeight: 120, maxHeight: .infinity)
            }
        } else {
            HSplitView {
                dashboardChart(items)
                    .frame(minWidth: isCompact ? 260 : 300)
                dashboardList(items)
                    .frame(minWidth: 180, idealWidth: isCompact ? 220 : 260, maxWidth: 380)
            }
        }
    }

    /// Several selected items share one chart; otherwise the focused item.
    private func chartItems(_ items: [OPCUAMonitoredItem]) -> [OPCUAMonitoredItem] {
        let selection = navigationState.monitorSelection
        if selection.count > 1 {
            let selected = items.filter { selection.contains($0.id) }
            if !selected.isEmpty { return Array(selected.prefix(MonitorTrendPanel.maxSeries)) }
        }
        if let focused = selectedItem(in: items) ?? items.first { return [focused] }
        return []
    }

    @ViewBuilder
    private func dashboardChart(_ items: [OPCUAMonitoredItem]) -> some View {
        let shown = chartItems(items)
        if shown.isEmpty {
            EmptyStateView(
                icon: "chart.xyaxis.line",
                title: "Select an Item",
                message: "Choose a monitored item to view detailed charts"
            )
        } else {
            MonitorTrendPanel(items: shown, store: store, isCompact: isCompact, showTimestamp: showTimestamps)
        }
    }

    private func dashboardList(_ items: [OPCUAMonitoredItem]) -> some View {
        List(selection: nav.monitorSelection) {
            ForEach(items) { item in
                DashboardItemRow(
                    item: item,
                    trend: store.trend(for: item),
                    isCompact: isCompact,
                    showsSparkline: showsSparklines,
                    isStale: isStale
                )
                .tag(item.id)
            }
        }
        .listStyle(.sidebar)
        .contextMenu(forSelectionType: OPCUAMonitoredItem.ID.self) { ids in
            itemContextMenu(for: ids)
        } primaryAction: { ids in
            if ids.count == 1, let id = ids.first, let item = store.item(for: id) {
                show(item, in: .attributes)
            }
        }
        .onCopyCommand { copyProviders() }
        .environment(\.defaultMinListRowHeight, isCompact ? 18 : defaultRowHeight)
    }

    // Item actions

    private func itemContextMenu(for ids: Set<OPCUAMonitoredItem.ID>) -> some View {
        itemContextMenu(store.currentItems.filter { ids.contains($0.id) })
    }

    @ViewBuilder
    private func itemContextMenu(_ items: [OPCUAMonitoredItem]) -> some View {
        let readOnly = viewModel.isReadOnly
        if items.count == 1, let item = items.first {
            Button {
                show(item, in: .browser)
            } label: {
                Label("Show in Node Browser", systemImage: "folder")
            }
            Button {
                show(item, in: .attributes)
            } label: {
                Label("Show Attributes", systemImage: "list.bullet.rectangle")
            }
            Button {
                openHistory([item])
            } label: {
                Label("Open History", systemImage: "clock.arrow.circlepath")
            }
            .help("Opens History with this node, to read its stored values (HistoryRead)")
            if readOnly {
                Text("Read-only connection: writing is turned off")
            }
            Button {
                writeItem = item
            } label: {
                Label("Write Value…", systemImage: "square.and.pencil")
            }
            .disabled(!viewModel.isConnected || readOnly)
            // The live value, not the frozen one shown while paused: the
            // toggle must flip what the server holds now.
            let live = store.liveItem(for: item.id) ?? item
            if case .boolean(let current)? = live.lastValue?.value.typedValue {
                Button {
                    pendingToggle = MonitorToggleRequest(item: live, newValue: !current)
                } label: {
                    Label(current ? "Toggle to False…" : "Toggle to True…", systemImage: "switch.2")
                }
                .disabled(!viewModel.isConnected || readOnly)
            }
            Button {
                settingsItem = store.liveItem(for: item.id) ?? item
            } label: {
                Label("Monitoring Settings…", systemImage: "slider.horizontal.3")
            }
            .disabled(!viewModel.isConnected)
            Divider()
            Button {
                MonitorExport.copy(item.monitorNodeIdKey)
            } label: {
                Label("Copy Node ID", systemImage: "doc.on.doc")
            }
            if let value = item.lastValue {
                Button {
                    MonitorExport.copy(value.value.description)
                } label: {
                    Label("Copy Value", systemImage: "doc.on.clipboard")
                }
            }
        }
        if !items.isEmpty {
            if items.count > 1 {
                Button {
                    openHistory(items)
                } label: {
                    Label("Open History for \(items.count) Items", systemImage: "clock.arrow.circlepath")
                }
                Button {
                    MonitorExport.copy(MonitorExport.nodeIdList(items))
                } label: {
                    Label("Copy \(items.count) Node IDs", systemImage: "doc.on.doc")
                }
            }
            Button {
                copy(items)
            } label: {
                if items.count == 1 {
                    Label("Copy as Text", systemImage: "tablecells")
                } else {
                    Label("Copy \(items.count) Items as Text", systemImage: "tablecells")
                }
            }
            Button {
                export(items)
            } label: {
                Label("Export as CSV…", systemImage: "square.and.arrow.up")
            }
            Divider()
            MoveToSubscriptionMenu(items: items)
            Button(role: .destructive) {
                if items.count == 1 { stopMonitoring(items) } else { pendingStop = items }
            } label: {
                if items.count == 1 {
                    Label("Stop Monitoring", systemImage: "eye.slash")
                } else {
                    Label("Stop Monitoring \(items.count) Items", systemImage: "eye.slash")
                }
            }
            .disabled(!viewModel.isConnected)
        }
    }

    /// Selected items in display order.
    private var selectedItems: [OPCUAMonitoredItem] {
        let selection = navigationState.monitorSelection
        return store.currentItems.filter { selection.contains($0.id) }
    }

    private func copy(_ items: [OPCUAMonitoredItem]) {
        MonitorExport.copy(MonitorExport.table(items, namespaces: viewModel.namespaceArray, separator: "\t"))
    }

    /// ⌘C: the selected NodeIds, one per line; spreadsheets get the rows.
    private func copyProviders() -> [NSItemProvider] {
        let items = selectedItems
        guard !items.isEmpty else { return [] }
        return [MonitorExport.copyProvider(items, namespaces: viewModel.namespaceArray)]
    }

    private func export(_ items: [OPCUAMonitoredItem]) {
        let text = MonitorExport.table(items, namespaces: viewModel.namespaceArray, separator: ",")
        MonitorExport.save(Data(text.utf8), suggestedName: "Data Monitor \(MonitorExport.fileStamp()).csv",
                           type: .commaSeparatedText)
    }

    /// Selects the node in the main window's browser and switches to `tab`.
    private func show(_ item: OPCUAMonitoredItem, in tab: NavigationTab) {
        if isInSeparateWindow { MainWindow.show(using: openWindow) }
        navigationState.selectedTab = tab
        Task { await viewModel.navigateToNode(item.nodeId) }
    }

    /// History of the items (server HistoryRead) in the main window.
    private func openHistory(_ items: [OPCUAMonitoredItem]) {
        guard !items.isEmpty else { return }
        if isInSeparateWindow { MainWindow.show(using: openWindow) }
        navigationState.openHistory(MonitorHistoryHandoff.request(for: items))
    }

    /// Writes the confirmed Boolean.
    private func write(_ request: MonitorToggleRequest) {
        let service = viewModel.opcuaService
        Task {
            do {
                try await service.writeValue(OPCUAVariant(value: request.newValue, type: .boolean), to: request.item.nodeId)
                ToastManager.shared.success(String(localized: "Value written"), message: request.item.displayName)
            } catch {
                ToastManager.shared.error(String(localized: "Could not write the value"),
                                          message: OPCUAError.describe(error))
            }
        }
    }

    /// One DeleteMonitoredItems request per subscription and one summary,
    /// instead of a call and an alert per item.
    private func stopMonitoring(_ items: [OPCUAMonitoredItem]) {
        if let selectedItemID, items.contains(where: { $0.id == selectedItemID }) {
            self.selectedItemID = nil
        }
        navigationState.monitorSelection.subtract(items.map(\.id))
        let keys = items.map(\.id)
        let service = viewModel.opcuaService
        Task {
            do {
                try await service.deleteMonitoredItems(keys)
                if keys.count > 1 {
                    ToastManager.shared.success(String(localized: "Stopped monitoring \(keys.count) items"))
                }
            } catch {
                ToastManager.shared.error(String(localized: "Some monitored items could not be removed"),
                                          message: OPCUAError.describe(error))
            }
        }
    }

    // Data

    /// Live item for the selected id (nil if it was removed or filtered out).
    private func selectedItem(in items: [OPCUAMonitoredItem]) -> OPCUAMonitoredItem? {
        guard let selectedItemID else { return nil }
        return items.first { $0.id == selectedItemID }
    }

    // Helpers

    /// Type shown in badges; structures show their DataType name.
    static func typeName(of variant: OPCUAVariant) -> String {
        // The encoding id names the type without decoding the body.
        if case .extensionObject(let object) = variant.typedValue,
           let name = CustomTypeRegistry.shared.typeName(forEncoding: object.encodingId) {
            return variant.isArray ? "\(name)[]" : name
        }
        if variant.typedValue.isStructured, case .structure(let structure) = variant.typedValue.resolved {
            return structure.typeName
        }
        if case .enumeration = variant.typedValue {
            return variant.typedValue.typeLabel
        }
        return variant.isArray ? "\(variant.builtinType.displayName)[]" : variant.builtinType.displayName
    }

    private func addSelectedToMonitor() {
        guard let node = viewModel.selectedNode else { return }
        store.addCoordinator.add([node.draggableInfo], from: addOrigin, using: viewModel)
    }
}

/// Thin full-width notice under the toolbar (connection, restore).
private struct MonitorBanner<Message: View, Action: View>: View {
    let icon: String?
    let tint: Color
    @ViewBuilder let message: Message
    @ViewBuilder let action: Action

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if let icon {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
            } else {
                ProgressView().controlSize(.small)
            }
            message
                .font(.callout)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DesignTokens.Spacing.sm)
            action
                .controlSize(.small)
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .background(tint.opacity(0.1))
        .accessibilityElement(children: .combine)
    }
}

// Enhanced Data Card

struct EnhancedDataCard: View {
    let item: OPCUAMonitoredItem
    let trend: MonitorTrendBuffer?
    let showTimestamp: Bool
    var isSelected: Bool = false
    var isCompact: Bool = false
    var showsSparkline: Bool = true
    var isStale: Bool = false

    /// Float and Double values in the same locale format as Min/Max (decimal
    /// comma in German), with up to four decimals; very large or very small
    /// magnitudes in scientific notation. nil for every other type, which
    /// keeps its own rendering. The raw value stays in the tooltip.
    static func formattedFloatingPoint(_ value: VariantValue, locale: Locale = .current) -> String? {
        MonitorNumberFormat.floatingPoint(value, locale: locale)
    }

    private var cornerRadius: CGFloat { isCompact ? DesignTokens.Radius.md : DesignTokens.Radius.lg }

    /// One VoiceOver phrase: name, value, quality, trend.
    static func accessibilitySummary(item: OPCUAMonitoredItem, trend: MonitorTrendBuffer?) -> String {
        var parts = [item.displayName]
        if let value = item.lastValue {
            parts.append(formattedFloatingPoint(value.value.typedValue) ?? value.value.description)
            switch value.status.monitorQuality {
            case .good: parts.append(String(localized: "Good"))
            case .uncertain: parts.append(String(localized: "Uncertain") + " (\(value.status.name))")
            case .bad: parts.append(String(localized: "Bad") + " (\(value.status.name))")
            }
        } else {
            parts.append(String(localized: "No value"))
        }
        if let trend, trend.count >= 2 {
            parts.append(MonitorTrendSummary.text(values: trend.recentValues(EnhancedDataMonitorView.sparklinePoints),
                                                  direction: trend.trend()))
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isCompact ? DesignTokens.Spacing.xs : DesignTokens.Spacing.md) {
            header

            // Value with trend
            if let value = item.lastValue {
                valueRow(value)
                if !value.status.isGood {
                    Text(verbatim: value.status.name)
                        .font(.caption2)
                        .foregroundStyle(value.status.monitorValueColor)
                        .lineLimit(1)
                        .help(Text(verbatim: value.status.explained))
                }
            } else {
                Text("No value")
                    .font(isCompact ? .callout : .title2)
                    .foregroundStyle(.secondary)
            }

            if showsSparkline {
                sparkline
            }

            footer
        }
        .padding(isCompact ? DesignTokens.Spacing.sm : DesignTokens.Spacing.md)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: isSelected ? 2 : 1)
        )
        .shadow(color: .black.opacity(0.05), radius: isCompact ? 2 : 4, y: isCompact ? 1 : 2)
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: isCompact ? 0 : DesignTokens.Spacing.xxs) {
                Text(item.displayName)
                    .font(isCompact ? .subheadline.weight(.semibold) : .headline)
                    .lineLimit(1)

                Text(item.monitorNodeIdKey)
                    .font(isCompact ? .system(size: 9.5, design: .monospaced) : .caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: DesignTokens.Spacing.xs)

            HStack(spacing: DesignTokens.Spacing.xs) {
                if let value = item.lastValue {
                    DataQualityIndicator(quality: value.status.monitorQuality)
                }
                // Only the exceptions (sampling, disabled) get a dot.
                if item.monitoringMode != .reporting {
                    MonitoringModeDot(mode: item.monitoringMode, size: isCompact ? 6 : 8)
                }
            }
        }
    }

    private func valueRow(_ value: OPCUADataValue) -> some View {
        let typed = value.value.typedValue
        // Structures and arrays read better in a smaller monospaced font.
        let isComplex = typed.isStructured || value.value.isArray
        let font: Font = isComplex
            ? (isCompact ? .callout.monospaced() : .title3.monospaced())
            : .system(size: isCompact ? 18 : 28, weight: .bold, design: .rounded)
        return HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.sm) {
            Group {
                if let formatted = Self.formattedFloatingPoint(typed) {
                    Text(verbatim: formatted)
                        .font(font)
                        .lineLimit(1)
                        .help(Text(verbatim: typed.description))
                } else {
                    StructuredValueLabel(value: typed, font: font)
                }
            }
            .foregroundStyle(isStale ? Color.secondary : value.status.monitorValueColor)
            .monospacedDigit()
            .minimumScaleFactor(0.5)

            if let trend, !trend.isEmpty {
                TrendIndicatorView(trend: trend.trend().indicatorTrend, size: isCompact ? 9 : 12)
            }

            Spacer(minLength: 0)

            Badge(
                verbatim: EnhancedDataMonitorView.typeName(of: value.value),
                color: .blue,
                style: .subtle
            )
        }
    }

    @ViewBuilder
    private var sparkline: some View {
        let height: CGFloat = isCompact ? 22 : 40
        if let trend, trend.count >= 2 {
            MonitorSparkline(
                values: trend.recentValues(EnhancedDataMonitorView.sparklinePoints),
                color: isStale ? .secondary : (item.lastValue?.status.isBad == true ? .red : .accentColor),
                height: height
            )
        } else if item.lastValue.map({ MonitorSessionStore.chartValue(of: $0.value) == nil }) == true {
            // Text, structures, arrays: nothing to chart.
            EmptyView()
        } else {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.sm)
                .fill(.thinMaterial)
                .frame(height: height)
                .overlay(
                    Text("Collecting data…")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                )
        }
    }

    @ViewBuilder
    private var footer: some View {
        let hasStats = trend?.sessionMin != nil && showsStatistics
        let hasTimestamp = showTimestamp && item.lastUpdateTime != nil
        if hasStats || hasTimestamp {
            if isCompact {
                compactFooter
            } else {
                HStack {
                    if showsStatistics, let trend, let min = trend.sessionMin, let max = trend.sessionMax {
                        StatisticsMiniCard(title: "Min", value: statistic(min.value), icon: "arrow.down")
                        Spacer()
                        StatisticsMiniCard(title: "Max", value: statistic(max.value), icon: "arrow.up")
                    }

                    Spacer()

                    timestampText
                }
                .help(Text("Minimum and maximum since the item was added or the trends were reset"))
            }
        }
    }

    /// Min/Max only for numbers (not for a Boolean or text).
    private var showsStatistics: Bool {
        MonitorNumberFormat.showsStatistics(for: item.lastValue?.value.typedValue)
    }

    /// Whole numbers for integer types, the value format otherwise.
    private func statistic(_ number: Double) -> String {
        MonitorNumberFormat.statistic(number, integer: MonitorNumberFormat.isInteger(item.lastValue?.value.typedValue))
    }

    /// Statistics on one caption line.
    private var compactFooter: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if showsStatistics, let trend, let min = trend.sessionMin, let max = trend.sessionMax {
                Text("Min \(statistic(min.value))")
                Text("Max \(statistic(max.value))")
            }
            Spacer(minLength: 0)
            timestampText
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(1)
        .help(Text("Minimum and maximum since the item was added or the trends were reset"))
    }

    @ViewBuilder
    private var timestampText: some View {
        if showTimestamp, let timestamp = item.lastUpdateTime {
            Text(timestamp.formatted(date: .omitted, time: .standard))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
    }
}

// Dashboard Item Row

struct DashboardItemRow: View {
    let item: OPCUAMonitoredItem
    let trend: MonitorTrendBuffer?
    var isCompact: Bool = false
    var showsSparkline: Bool = true
    var isStale: Bool = false

    var body: some View {
        HStack(spacing: isCompact ? DesignTokens.Spacing.xs + 2 : DesignTokens.Spacing.sm) {
            MonitoringModeDot(mode: item.monitoringMode, size: isCompact ? 6 : 8)

            if isCompact {
                // Name and value on one line.
                Text(item.displayName)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: DesignTokens.Spacing.xs)
                valueText
            } else {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                    Text(item.displayName)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .lineLimit(1)

                    valueText
                }
                Spacer()
            }

            if showsSparkline, let trend, trend.count >= 2 {
                MonitorSparkline(
                    values: trend.recentValues(EnhancedDataMonitorView.sparklinePoints),
                    color: isStale ? .secondary : .accentColor,
                    height: isCompact ? 12 : 20
                )
                .frame(width: isCompact ? 36 : 50)
            }
        }
        .padding(.vertical, isCompact ? 0 : DesignTokens.Spacing.xxs)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: EnhancedDataCard.accessibilitySummary(item: item, trend: trend)))
    }

    @ViewBuilder
    private var valueText: some View {
        if let value = item.lastValue {
            HStack(spacing: DesignTokens.Spacing.xs) {
                // Same number format as the cards; the raw value on hover.
                Text(verbatim: MonitorNumberFormat.text(value.value.typedValue))
                    .font(isCompact ? .caption2 : .caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(Text(verbatim: value.value.description))
                    .foregroundStyle(isStale || value.status.isGood ? Color.secondary : value.status.monitorValueColor)

                if let trend, !trend.isEmpty {
                    TrendIndicatorView(trend: trend.trend().indicatorTrend, size: isCompact ? 7 : 8)
                }
            }
        }
    }
}

// Stat Card

struct StatCard: View {
    let title: LocalizedStringKey
    let value: String
    let icon: String
    let color: Color
    var isCompact: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: isCompact ? DesignTokens.Spacing.xxs : DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: icon)
                    .font(.caption2)
                    .foregroundStyle(color)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }

            Text(value)
                .font(isCompact ? .caption : .subheadline)
                .fontWeight(.semibold)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    EnhancedDataMonitorView()
        .environment(MainViewModel())
        .environment(NavigationState())
        .frame(minWidth: 1000, minHeight: 700)
}

/// A confirmed Boolean flip from the context menu.
struct MonitorToggleRequest: Identifiable {
    let id = UUID()
    let item: OPCUAMonitoredItem
    let newValue: Bool

    var title: String {
        newValue ? String(localized: "Set “\(item.displayName)” to True?")
                 : String(localized: "Set “\(item.displayName)” to False?")
    }
}

/// History request for monitored items (one entry per node).
enum MonitorHistoryHandoff {
    static func request(for items: [OPCUAMonitoredItem]) -> NavigationState.HistoryRequest {
        var seen: Set<OPCUANodeId> = []
        let unique = items.filter { seen.insert($0.nodeId).inserted }
        return NavigationState.HistoryRequest(nodeIds: unique.map(\.nodeId), displayNames: unique.map(\.displayName))
    }
}

/// Where a Data Monitor instance is shown.
enum MonitorPlacement {
    case tab
    case window
    /// Side panel to the right of the content.
    case panel
    /// Panel across the top, content below.
    case topPanel
}

/// Where the Data Monitor panel sits in the main window.
enum MonitorPanelPosition: String, CaseIterable {
    case trailing
    case top

    static let storageKey = "monitorPanelPosition"

    /// Minimum widths of the content and the docked panel side by side.
    nonisolated static let contentMinWidth: CGFloat = 300
    nonisolated static let panelMinWidth: CGFloat = 240

    /// Below this detail width the side panel no longer fits next to the content.
    nonisolated static let sideBySideMinWidth: CGFloat = contentMinWidth + panelMinWidth + 1
    /// The side position comes back only from this width on, so a divider
    /// dragged near the limit does not swap the layout back and forth.
    nonisolated static let sideBySideReturnWidth: CGFloat = 600

    /// Whether a detail column of `detailWidth` is too narrow for the side
    /// panel, given the previous answer (`wasTooNarrow`). Between the two
    /// limits the previous answer stays; an unmeasured width (0) keeps it too.
    nonisolated static func isTooNarrowForSidePanel(detailWidth: CGFloat, wasTooNarrow: Bool) -> Bool {
        guard detailWidth > 0 else { return wasTooNarrow }
        if detailWidth < sideBySideMinWidth { return true }
        if detailWidth >= sideBySideReturnWidth { return false }
        return wasTooNarrow
    }

    /// Where the panel is shown: a side panel that would not fit next to the
    /// content moves above it. Only while the panel is visible, so a hidden
    /// panel never changes the layout of the content (and its state). The
    /// saved choice stays, so a wider window docks it at the side again.
    nonisolated static func effective(_ chosen: MonitorPanelPosition, panelShown: Bool,
                                      tooNarrow: Bool) -> MonitorPanelPosition {
        guard chosen == .trailing, panelShown, tooNarrow else { return chosen }
        return .top
    }
}
