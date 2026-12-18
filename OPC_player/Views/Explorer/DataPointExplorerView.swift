//
//  DataPointExplorerView.swift
//  OPC_player
//
//  All variables of the server with live values and change logging
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Follows the connection of the main window. The model of each connection
/// lives in `ExplorerStore`, so switching servers keeps scan and filters.
struct DataPointExplorerView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(ConnectionPool.self) private var pool

    @State private var pane: DataPointPane = .dataPoints

    var body: some View {
        let context = ExplorerStore.shared.context(for: pool.active, in: pool)
        DataPointExplorerContent(context: context, viewModel: viewModel, pane: $pane)
            // Per-connection view state (selection, expanded groups); the
            // models themselves survive in the store.
            .id(context.id)
    }
}

enum DataPointPane: String, CaseIterable, Identifiable {
    case dataPoints, changeLog, serverTypes
    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .dataPoints: return "Data Points"
        case .changeLog: return "Change Log"
        case .serverTypes: return "Server Types"
        }
    }

    var icon: String {
        switch self {
        case .dataPoints: return "list.bullet.rectangle"
        case .changeLog: return "record.circle"
        case .serverTypes: return "square.stack.3d.up"
        }
    }
}

private struct DataPointExplorerContent: View {
    let context: ExplorerConnectionContext
    let viewModel: MainViewModel
    @Binding var pane: DataPointPane

    @Environment(NavigationState.self) private var navigationState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var scenePhase

    private var model: DataPointExplorerModel { context.dataPoints }
    private var phase: ExplorerConnectionPhase { ExplorerConnectionContext.phase(of: viewModel) }

    /// Re-sync whenever the session, server or namespace table changes.
    private struct SyncKey: Hashable {
        let phase: ExplorerConnectionPhase
        let endpoint: String?
        let namespaces: [String]
    }

    var body: some View {
        let phase = phase
        Group {
            if phase == .disconnected {
                EmptyStateView(icon: "bolt.slash", title: "Not Connected",
                               message: "Connect to a server to explore its data points.")
            } else {
                VStack(spacing: 0) {
                    if phase == .reconnecting {
                        // Same banner as the main window (Retry Now, Disconnect,
                        // stale since); the content stays and the scan goes on after.
                        ReconnectBanner()
                    } else if context.isAddressSpaceChanged {
                        AddressSpaceChangedBanner(context: context, kind: .dataPoints)
                    }
                    switch pane {
                    case .dataPoints:
                        DataPointBrowserPane(context: context, namespaces: viewModel.namespaceArray)
                    case .changeLog:
                        DataPointChangeLogView(model: model)
                    case .serverTypes:
                        ServerTypesView(model: model) { typeId in
                            model.clearFilters()
                            model.dataTypeFilter = typeId
                            pane = .dataPoints
                        }
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $pane) {
                    ForEach(DataPointPane.allCases) { pane in
                        Label(pane.title, systemImage: pane.icon).tag(pane)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(phase == .disconnected)
            }
        }
        .task(id: SyncKey(phase: phase, endpoint: viewModel.opcuaService.endpointUrl,
                          namespaces: viewModel.namespaceArray)) {
            model.openInBrowser = showInBrowser
            context.sync(for: .dataPoints)
        }
        .onAppear {
            context.windowOpened(.dataPoints)
            model.windowDidAppear()
            model.refreshMonitoredIds()
        }
        .onDisappear {
            model.suspend()
            context.windowClosed(.dataPoints)
        }
        .onChange(of: scenePhase) { _, phase in
            model.setWindowHidden(phase == .background)
        }
        .onChange(of: model.crawler.items.count) { model.itemsDidChange() }
        .onChange(of: model.crawler.isRunning) { _, running in
            if !running { model.itemsDidChange(finished: true) }
        }
        .onChange(of: CustomTypeRegistry.shared.revision) { model.typeNamesDidChange() }
        .onChange(of: viewModel.monitoredItemCount) { model.refreshMonitoredIds() }
        .onReceive(viewModel.opcuaService.$loggedNodeIds) { model.updateLoggedIds($0) }
        .onReceive(viewModel.opcuaService.$persistToDatabase) { model.updateRecording($0) }
        .onReceive(viewModel.opcuaService.$logOnlyMarkedNodes) { model.updateRecordOnlyMarked($0) }
        // Items moved between subscriptions or re-created keep the count:
        // the plan revision catches those (evaluated after the publish).
        .onReceive(viewModel.opcuaService.$planRevision) { _ in
            Task { model.refreshMonitoredIds() }
        }
        .monitorAddFlow(.dataPoints)
        // Toasts come from the Window scene (.withToasts() there).
    }

    private func showInBrowser(_ nodeId: OPCUANodeId) {
        MainWindow.show(using: openWindow)
        navigationState.selectedTab = .browser
        Task { await viewModel.navigateToNode(nodeId) }
    }
}

// Data Points pane
// Bars and content are separate views so crawl progress only redraws the
// bars, not the (possibly 20k-row) table.

private struct DataPointBrowserPane: View {
    let context: ExplorerConnectionContext
    let namespaces: [String]

    @State private var selection: Set<String> = []
    @State private var expandedGroups: Set<String> = []
    @FocusState private var searchFocused: Bool

    private var model: DataPointExplorerModel { context.dataPoints }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            VStack(spacing: DesignTokens.Spacing.sm) {
                DataPointScanBar(context: context, namespaces: namespaces)
                DataPointFilterBar(model: model, expandedGroups: $expandedGroups, searchFocused: $searchFocused)
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.md)
            .background(.bar)
            .explorerRootDrop(context, kind: .dataPoints)

            Divider()
            DataPointContent(context: context, selection: $selection, expandedGroups: $expandedGroups)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            DataPointStatusBar(context: context, selection: selection)
        }
        .sheet(item: $model.writeTarget) { row in
            DataPointWriteSheet(row: row, model: model)
        }
        // The selection follows the filter: actions never hit hidden rows.
        .onChange(of: model.rowsRevision) {
            let visible = model.filterToRows(selection)
            if visible.count != selection.count { selection = visible }
        }
        .background {
            // Window shortcuts without visible controls.
            Button("Find Data Points") { searchFocused = true }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .onAppear { model.setTableHidden(false) }
        .onDisappear { model.setTableHidden(true) }
    }
}

private struct DataPointScanBar: View {
    let context: ExplorerConnectionContext
    let namespaces: [String]

    @State private var showOptions = false

    private var model: DataPointExplorerModel { context.dataPoints }

    var body: some View {
        @Bindable var model = model
        let crawler = context.crawler
        HStack(spacing: DesignTokens.Spacing.md) {
            if crawler.isRunning {
                Button {
                    context.stopScan()
                } label: {
                    Label("Stop", systemImage: "stop.circle")
                }
                .help("Stop scanning the address space; the scan can be continued")
                ProgressView()
                    .controlSize(.small)
                Text("Scanning… \(crawler.visitedCount) nodes browsed, \(model.totalCount) variables found")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Button {
                    context.rescan(from: .dataPoints)
                } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r", modifiers: .command)
                .fixedSize()
                .help("Scan again and read data types and access levels anew (⌘R)")
                Text("\(model.totalCount) variables below \(crawler.options.rootName)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(crawler.options.root.toString())
                ExplorerScanIssuesMenu(context: context)
            }

            Button {
                showOptions = true
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .buttonStyle(.borderless)
            .help("Scan options: start node and limits")
            .accessibilityLabel(Text("Scan Options"))
            .popover(isPresented: $showOptions, arrowEdge: .bottom) {
                ExplorerScanOptionsView(context: context, kind: .dataPoints, namespaces: namespaces)
            }

            Spacer(minLength: DesignTokens.Spacing.md)

            // Icons only when the window is too narrow for the (German) titles.
            ViewThatFits(in: .horizontal) {
                valueControls(iconOnly: false)
                valueControls(iconOnly: true)
            }

            Picker("Interval", selection: $model.liveInterval) {
                ForEach([1.0, 2.0, 5.0], id: \.self) { seconds in
                    // "2 s" like every other interval of the app (the
                    // measurement style would read "2 Sek." in German).
                    Text("\(Int(seconds)) s")
                        .tag(seconds)
                }
            }
            .labelsHidden()
            .fixedSize()
            .help("Live update interval")
        }
        .controlSize(.small)
    }

    private func valueControls(iconOnly: Bool) -> some View {
        @Bindable var model = model
        return HStack(spacing: DesignTokens.Spacing.md) {
            Button {
                Task { await model.readCurrentValues() }
            } label: {
                Label("Read Values", systemImage: "arrow.triangle.2.circlepath")
                    .labelStyle(DataPointLabelStyle(iconOnly: iconOnly))
            }
            .help("Read the values of the visible data points once")
            .accessibilityLabel(Text("Read Values"))
            .disabled(model.isLive || model.rows.isEmpty)
            .fixedSize()

            Toggle(isOn: $model.isLive) {
                Label("Live", systemImage: "dot.radiowaves.left.and.right")
                    .labelStyle(DataPointLabelStyle(iconOnly: iconOnly))
            }
            .toggleStyle(.button)
            .keyboardShortcut("l", modifiers: .command)
            .help("Read the visible data points periodically, up to 200 per cycle (⌘L)")
            .accessibilityLabel(Text("Live"))
            .fixedSize()
        }
    }
}

/// Title and icon, or the icon alone in narrow windows.
private struct DataPointLabelStyle: LabelStyle {
    let iconOnly: Bool

    func makeBody(configuration: Configuration) -> some View {
        if iconOnly {
            configuration.icon
        } else {
            HStack(spacing: DesignTokens.Spacing.xs) {
                configuration.icon
                configuration.title
            }
        }
    }
}

private struct DataPointFilterBar: View {
    @Bindable var model: DataPointExplorerModel
    @Binding var expandedGroups: Set<String>
    var searchFocused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            searchField
                .frame(minWidth: 160, maxWidth: 280)

            Picker("Data Type", selection: $model.dataTypeFilter) {
                Text("All Data Types").tag(String?.none)
                Divider()
                ForEach(model.dataTypeChoices) { choice in
                    Text("\(choice.name) (\(choice.count))").tag(Optional(choice.id))
                }
            }
            .labelsHidden()
            .frame(maxWidth: 220)
            .help("Show only data points of one data type")

            // Long (German) labels: the toggles move into a menu when narrow.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignTokens.Spacing.md) {
                    filterToggles
                    Spacer(minLength: DesignTokens.Spacing.sm)
                }
                HStack {
                    filterMenu
                    Spacer(minLength: DesignTokens.Spacing.sm)
                }
            }

            layoutControls
        }
        .toggleStyle(.checkbox)
        .controlSize(.small)
    }

    private var searchField: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            TextField("Search name, path or NodeId", text: $model.searchText)
                .textFieldStyle(.plain)
                .focused(searchFocused)
                .accessibilityLabel(Text("Search data points"))
            if !model.searchText.isEmpty {
                Button {
                    model.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Clear Search")
                .accessibilityLabel(Text("Clear Search"))
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm).fill(.quaternary.opacity(0.5)))
        .help("Search (⌥⌘F)")
    }

    @ViewBuilder
    private var filterToggles: some View {
        Toggle("Writable", isOn: $model.writableOnly)
            .help("Show only data points the server allows writing")
            .fixedSize()
        Toggle("Logged", isOn: $model.loggedOnly)
            .help("Show only data points marked for change logging")
            .fixedSize()
        Toggle("Custom Types", isOn: $model.customOnly)
            .help("Show only data points with a server-defined data type")
            .fixedSize()
        Toggle("Properties", isOn: $model.includeProperties)
            .help("Include properties such as EURange or EngineeringUnits")
            .fixedSize()
    }

    private var filterMenu: some View {
        Menu {
            Toggle("Writable", isOn: $model.writableOnly)
            Toggle("Logged", isOn: $model.loggedOnly)
            Toggle("Custom Types", isOn: $model.customOnly)
            Toggle("Properties", isOn: $model.includeProperties)
        } label: {
            let count = model.activeToggleCount
            Label(count > 0 ? "Filters (\(count))" : "Filters", systemImage: "line.3.horizontal.decrease.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Writable, logged, custom types and properties")
    }

    @ViewBuilder
    private var layoutControls: some View {
        if model.layout == .grouped {
            Button {
                expandedGroups = Set(model.groups.map(\.id))
            } label: {
                Image(systemName: "rectangle.expand.vertical")
            }
            .help("Expand All")
            .accessibilityLabel(Text("Expand All"))
            Button {
                expandedGroups = []
            } label: {
                Image(systemName: "rectangle.compress.vertical")
            }
            .help("Collapse All")
            .accessibilityLabel(Text("Collapse All"))
        }

        Picker("Layout", selection: $model.layout) {
            Label("Table", systemImage: "tablecells")
                .labelStyle(.iconOnly)
                .tag(DataPointExplorerModel.Layout.table)
            Label("Grouped by Object", systemImage: "list.bullet.indent")
                .labelStyle(.iconOnly)
                .tag(DataPointExplorerModel.Layout.grouped)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("Table or grouped by parent object")
    }
}

private struct DataPointStatusBar: View {
    let context: ExplorerConnectionContext
    let selection: Set<String>

    private var model: DataPointExplorerModel { context.dataPoints }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Text("\(model.rows.count) of \(model.totalCount) data points")
                .monospacedDigit()
                .fixedSize()
            if model.pendingDetailCount > 0 && model.detailLoadError == nil {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Reading node details, \(model.pendingDetailCount) left")
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            if let error = model.detailLoadError {
                Button {
                    model.retryDetailLoading()
                } label: {
                    Label("Reading details stopped. Retry", systemImage: "exclamationmark.triangle.fill")
                        .lineLimit(1)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.orange)
                .help(error)
            } else if model.failedDetailCount > 0 {
                Button {
                    model.reloadDetails()
                } label: {
                    Label("\(model.failedDetailCount) details unreadable. Retry", systemImage: "questionmark.circle")
                        .lineLimit(1)
                }
                .buttonStyle(.borderless)
                .help("Read the details of these data points again")
            }
            if let error = model.valueReadError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .help(error)
            }

            Spacer(minLength: DesignTokens.Spacing.md)

            if !selection.isEmpty {
                selectionActions
            } else if let last = model.lastValueRead {
                Text("Values read at \(last, format: .dateTime.hour().minute().second())")
                    .monospacedDigit()
                    .lineLimit(1)
            }

            DataPointExportButton(model: model)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .controlSize(.small)
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.xs + 2)
        .background(.bar)
    }

    /// Buttons when there is room, otherwise one menu.
    private var selectionActions: some View {
        let allLogged = selection.allSatisfy(model.loggedIds.contains)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignTokens.Spacing.md) {
                Text("\(selection.count) selected")
                    .monospacedDigit()
                    .fixedSize()
                Button("Add to Data Monitor") { model.startMonitoring(selection) }
                    .fixedSize()
                if allLogged {
                    Button("Stop Logging") { model.startLogging(false, for: selection) }
                        .fixedSize()
                } else {
                    Button("Log Changes") { model.startLogging(true, for: selection) }
                        .fixedSize()
                }
            }
            Menu {
                Button("Add to Data Monitor") { model.startMonitoring(selection) }
                if allLogged {
                    Button("Stop Logging") { model.startLogging(false, for: selection) }
                } else {
                    Button("Log Changes") { model.startLogging(true, for: selection) }
                }
                Button("Copy") { model.copyRows(selection) }
            } label: {
                Text("\(selection.count) selected")
                    .monospacedDigit()
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }
}

/// Saves the filtered data points as CSV (local file only).
private struct DataPointExportButton: View {
    let model: DataPointExplorerModel

    var body: some View {
        Button {
            // Stamped, so repeated exports of a plant don't overwrite each other.
            DataPointCSVExport.save(model.exportText(separator: ","),
                                    suggestedName: "\(String(localized: "Data Points")) \(MonitorExport.fileStamp())")
        } label: {
            Image(systemName: "square.and.arrow.up")
        }
        .buttonStyle(.borderless)
        .disabled(model.rows.isEmpty)
        .help("Export Tag List (CSV)… The listed data points with type, access and last value; ⌘C copies the selection")
        .accessibilityLabel(Text("Export Tag List as CSV"))
    }
}

/// NSSavePanel for CSV text (the data never leaves the Mac otherwise).
@MainActor
enum DataPointCSVExport {
    static func save(_ text: String, suggestedName: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = suggestedName + ".csv"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            // BOM: spreadsheet apps then read the UTF-8 text correctly.
            try Data(("\u{FEFF}" + text).utf8).write(to: url, options: .atomic)
            ToastManager.shared.success(String(localized: "Exported"), message: url.lastPathComponent)
        } catch {
            ToastManager.shared.error(String(localized: "Export failed"), message: error.localizedDescription)
        }
    }
}

private struct DataPointContent: View {
    let context: ExplorerConnectionContext
    @Binding var selection: Set<String>
    @Binding var expandedGroups: Set<String>

    private var model: DataPointExplorerModel { context.dataPoints }

    var body: some View {
        if !model.rows.isEmpty {
            switch model.layout {
            case .table:
                DataPointTable(model: model, selection: $selection)
            case .grouped:
                DataPointGroupedList(model: model, selection: $selection, expanded: $expandedGroups)
            }
        } else if model.totalCount == 0 && (context.crawler.isRunning || !context.crawler.hasStarted) {
            ProgressView("Scanning the address space…")
        } else if model.totalCount == 0 && !context.crawler.isComplete {
            // An incomplete scan never claims the server has no variables.
            VStack(spacing: DesignTokens.Spacing.md) {
                EmptyStateView(icon: "exclamationmark.triangle", title: "Scan Incomplete",
                               message: "No variables were found so far. The scan did not cover the whole address space.",
                               actionTitle: "Scan Again") { context.rescan(from: .dataPoints) }
                ExplorerScanIssuesMenu(context: context)
            }
        } else if model.totalCount == 0 {
            EmptyStateView(icon: "list.bullet.rectangle", title: "No Data Points",
                           message: "No variables were found below the start node.",
                           actionTitle: "Scan Again") { context.rescan(from: .dataPoints) }
        } else if model.pendingDetailCount > 0 && model.needsDetailsForFilter {
            ProgressView("Reading node details…")
        } else {
            ContentUnavailableView {
                Label("No Matching Data Points", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("Change the search text or the filters.")
            } actions: {
                Button("Clear Filters") { model.clearFilters() }
            }
        }
    }
}
