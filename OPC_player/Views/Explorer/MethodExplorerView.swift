//
//  MethodExplorerView.swift
//  OPC_player
//
//  All methods and programs of the server in one window
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

/// Follows the connection of the main window. Scan, inputs and call history
/// of each connection live in `ExplorerStore`, so switching servers keeps them.
struct MethodExplorerView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(ConnectionPool.self) private var pool

    var body: some View {
        let context = ExplorerStore.shared.context(for: pool.active, in: pool)
        MethodExplorerContent(context: context, viewModel: viewModel)
            .id(context.id)
    }
}

private struct MethodExplorerContent: View {
    let context: ExplorerConnectionContext
    let viewModel: MainViewModel

    @Environment(NavigationState.self) private var navigationState
    @Environment(\.openWindow) private var openWindow
    @State private var showScanOptions = false

    private var model: MethodExplorerModel { context.methods }
    /// Results show inline and in the history; no toasts (they'd also pop up in the main window).
    private var session: MethodCallSession { context.callSession }
    private var service: OPCUAService { viewModel.opcuaService }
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
                               message: "Connect to a server to browse and call its methods and programs.")
            } else {
                VStack(spacing: 0) {
                    if phase == .reconnecting {
                        // Same banner as the main window (Retry Now, Disconnect,
                        // stale since); the content stays and the scan goes on after.
                        ReconnectBanner()
                    } else if context.isAddressSpaceChanged {
                        AddressSpaceChangedBanner(context: context, kind: .methods)
                    }
                    splitView
                }
            }
        }
        // Toasts come from the Window scene (.withToasts() there).
        .task(id: SyncKey(phase: phase, endpoint: service.endpointUrl, namespaces: viewModel.namespaceArray)) {
            context.sync(for: .methods)
            if phase == .connected { model.itemsDidChange(service: service) }
        }
        .onAppear { context.windowOpened(.methods) }
        .onDisappear {
            model.suspend()
            context.windowClosed(.methods)
        }
    }

    // Layout

    private var splitView: some View {
        @Bindable var model = model
        return NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 260, ideal: 330, max: 520)
        } detail: {
            // A split column instead of .inspector: inspector + toolbar caused
            // an endless constraint loop in the main window.
            HSplitView {
                detail
                    .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                if model.showHistory {
                    MethodCallHistoryView(session: session, service: service,
                                          historyEndpoint: context.callSessionEndpoint,
                                          isReadOnly: viewModel.isReadOnly) { record in
                        select(record)
                    }
                    .frame(minWidth: 280, idealWidth: 340, maxWidth: 520, maxHeight: .infinity)
                }
            }
        }
        .searchable(text: $model.searchText, placement: .toolbar, prompt: Text("Filter methods and programs"))
        .toolbar { toolbarContent }
        .onChange(of: model.crawler.items.count) {
            model.itemsDidChange(service: service)
        }
    }

    // Sidebar

    private var sidebar: some View {
        @Bindable var model = model
        let index = model.index
        let filter = model.filter
        let searchText = model.searchText
        let programs = filter == .methods ? [] : MethodExplorerModel.filter(index.programs, query: searchText)
        let groups = filter == .programs ? [] : MethodExplorerModel.filter(index.groups, query: searchText)
        return List(selection: $model.selection) {
            if filter != .methods {
                Section {
                    if programs.isEmpty {
                        placeholderRow(searchText.isEmpty ? Text("No programs found") : Text("No matching programs"))
                    }
                    ForEach(programs) { program in
                        ProgramSidebarRow(program: program, state: model.programStates[program.id])
                            .tag(MethodExplorerSelection.program(program.id))
                    }
                } header: {
                    sectionHeader(Text("Programs"), count: programs.count)
                }
            }
            if filter != .programs {
                Section {
                    if groups.isEmpty {
                        placeholderRow(searchText.isEmpty ? Text("No methods found") : Text("No matching methods"))
                    }
                    ForEach(groups) { group in
                        DisclosureGroup(isExpanded: expansion(for: group.id)) {
                            ForEach(group.methods) { method in
                                Label {
                                    Text(verbatim: method.displayName)
                                } icon: {
                                    Image(systemName: "function")
                                        .foregroundStyle(.orange)
                                }
                                .tag(MethodExplorerSelection.method(method.id))
                            }
                        } label: {
                            MethodGroupLabel(group: group)
                        }
                    }
                } header: {
                    sectionHeader(Text("Methods"), count: groups.reduce(0) { $0 + $1.methods.count })
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MethodCrawlStatusBar(context: context, service: service)
        }
        .explorerRootDrop(context, kind: .methods)
    }

    private func sectionHeader(_ title: Text, count: Int) -> some View {
        HStack {
            title
            Spacer()
            Text(verbatim: "\(count)")
                .monospacedDigit()
        }
    }

    private func placeholderRow(_ text: Text) -> some View {
        Group {
            if model.crawler.isRunning {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    ProgressView().controlSize(.small)
                    Text("Scanning…")
                }
            } else {
                text
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .selectionDisabled()
    }

    private func expansion(for id: String) -> Binding<Bool> {
        Binding(
            get: { !model.searchText.isEmpty || !model.collapsedGroups.contains(id) },
            set: { expanded in
                if expanded { model.collapsedGroups.remove(id) } else { model.collapsedGroups.insert(id) }
            }
        )
    }

    // Detail

    @ViewBuilder
    private var detail: some View {
        let index = model.index
        switch model.selection {
        case .program(let id)?:
            if let program = index.programsById[id] {
                ProgramDetailView(program: program, model: model, session: session, service: service,
                                  isReadOnly: viewModel.isReadOnly, isStale: phase == .reconnecting)
                    .id(id)
            } else {
                missingSelection
            }
        case .method(let id)?:
            if let item = index.methodsById[id] {
                MethodExplorerMethodDetail(item: item, model: model, session: session, service: service,
                                           isReadOnly: viewModel.isReadOnly)
                    .id(id)
            } else {
                missingSelection
            }
        case nil:
            if model.crawler.isRunning && index.methodsById.isEmpty {
                ProgressView("Scanning the address space…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                EmptyStateView(icon: "function", title: "Select a Program or Method",
                               message: "Programs show their live state and all actions. Methods open a typed call form.")
            }
        }
    }

    @ViewBuilder
    private var missingSelection: some View {
        if model.crawler.isRunning {
            ProgressView("Scanning the address space…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            EmptyStateView(icon: "questionmark.circle", title: "Node Not Found",
                           message: "The selected node is no longer part of the scan. Reload to scan again.")
        }
    }

    // Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        @Bindable var model = model
        ToolbarItem(placement: .principal) {
            Picker("Show", selection: $model.filter) {
                Text("All").tag(MethodExplorerFilter.all)
                Text("Programs").tag(MethodExplorerFilter.programs)
                Text("Methods").tag(MethodExplorerFilter.methods)
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .help("Show programs, methods or both")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                context.rescan(from: .methods)
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(phase != .connected)
            .help("Scan the address space again (⌘R)")
            .accessibilityLabel("Reload")

            Button {
                showScanOptions = true
            } label: {
                Label("Scan Options", systemImage: "slider.horizontal.3")
            }
            .disabled(phase != .connected)
            .help("Scan options: start node and limits")
            .accessibilityLabel("Scan Options")
            .popover(isPresented: $showScanOptions, arrowEdge: .bottom) {
                ExplorerScanOptionsView(context: context, kind: .methods, namespaces: viewModel.namespaceArray)
            }

            Button {
                showInBrowser()
            } label: {
                Label("Show in Browser", systemImage: "arrow.up.forward.app")
            }
            .disabled(selectedTarget == nil)
            .help("Show the selected node in the browser of the main window")
            .accessibilityLabel("Show in Browser")

            Toggle(isOn: $model.showHistory) {
                Label("Call History", systemImage: "clock.arrow.circlepath")
            }
            .help("Show the call history of this window")
            .accessibilityLabel("Call History")
        }
    }

    // Actions

    /// Node to show in the browser plus the object a method belongs to.
    private var selectedTarget: (nodeId: OPCUANodeId, objectId: OPCUANodeId?)? {
        let index = model.index
        switch model.selection {
        case .program(let id)?:
            return index.programsById[id].map { ($0.object.nodeId, nil) }
        case .method(let id)?:
            return index.methodsById[id].map { ($0.nodeId, $0.parentId) }
        case nil:
            return nil
        }
    }

    private func showInBrowser() {
        guard let target = selectedTarget else { return }
        MainWindow.show(using: openWindow)
        navigationState.selectedTab = .browser
        Task {
            await viewModel.navigateToNode(target.nodeId)
            // Nodes reached without a tree parent don't load their method info.
            if let objectId = target.objectId, viewModel.selectedNode?.nodeId == target.nodeId,
               viewModel.selectedMethod?.methodId != target.nodeId {
                await viewModel.loadMethodInfo(methodId: target.nodeId, objectId: objectId)
            }
        }
    }

    /// Select the method of a history entry (its program if it has one).
    private func select(_ record: MethodCallSession.Record) {
        let index = model.index
        let objectKey = record.method.objectId.toString()
        let methodKey = AddressSpaceCrawler.Item.methodKey(object: record.method.objectId, method: record.method.methodId)
        if index.programsById[objectKey] != nil {
            model.filter = model.filter == .methods ? .all : model.filter
            model.selection = .program(objectKey)
        } else if index.methodsById[methodKey] != nil {
            model.filter = model.filter == .programs ? .all : model.filter
            model.selection = .method(methodKey)
        }
    }
}

// Sidebar rows

private struct ProgramSidebarRow: View {
    let program: MethodExplorerModel.Program
    let state: MethodExplorerModel.ProgramState?

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "gearshape.2")
                .foregroundStyle(.purple)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: program.name)
                    .lineLimit(1)
                Text(verbatim: program.parentPath)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: DesignTokens.Spacing.xs)
            if let current = state?.currentState {
                Badge(verbatim: current, color: ProgramStateStyle.color(for: state?.kind ?? .other), style: .subtle)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct MethodGroupLabel: View {
    let group: MethodExplorerModel.MethodGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Label {
                Text(verbatim: group.name)
                    .lineLimit(1)
            } icon: {
                Image(systemName: "cube")
                    .foregroundStyle(.blue)
            }
            if !group.parentPath.isEmpty {
                Text(verbatim: group.parentPath)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .padding(.leading, 22)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// Plain method detail

private struct MethodExplorerMethodDetail: View {
    let item: MethodExplorerModel.Item
    let model: MethodExplorerModel
    let session: MethodCallSession
    let service: OPCUAService
    var isReadOnly = false

    private var context: String { MethodExplorerModel.displayPath(item.path) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                header
                if isReadOnly {
                    MethodReadOnlyNotice()
                }
                if let info = model.methodInfos[item.id] {
                    // The form turns Call off on read-only connections; the
                    // inputs stay editable to prepare a call.
                    MethodCallForm(method: info, session: session, service: service,
                                   context: context, showsHeader: false)
                } else if let error = model.methodInfoErrors[item.id] {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Color.statusError)
                        Button("Retry") {
                            Task { await model.loadMethodInfo(item, service: service, force: true) }
                        }
                    }
                } else {
                    ProgressView("Loading method info…")
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(DesignTokens.Spacing.xl)
        }
        .task(id: item.id) { await model.loadMethodInfo(item, service: service) }
    }

    private var header: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            ZStack {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                    .fill(Color.orange.opacity(0.12))
                    .frame(width: 46, height: 46)
                Image(systemName: "function")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.orange)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                Text(verbatim: item.displayName)
                    .font(.title3)
                    .fontWeight(.semibold)
                Text(verbatim: context)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                Text("Method ID: \(item.nodeId.toString())")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                Text("Object ID: \(item.parentId.toString())")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }

            Spacer()

            if let info = model.methodInfos[item.id] {
                MethodExecutableBadge(executable: info.executable, userExecutable: info.userExecutable)
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg))
    }
}

/// Own view so the per-node scan counter doesn't re-render list and detail.
private struct MethodCrawlStatusBar: View {
    let context: ExplorerConnectionContext
    let service: OPCUAService

    var body: some View {
        let crawler = context.crawler
        let model = context.methods
        let index = model.index
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                if crawler.isRunning {
                    ProgressView().controlSize(.small)
                    Text("Scanning, \(crawler.visitedCount) nodes visited")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    // Stops browsing only; type checks of found objects go on.
                    Button("Stop") { context.stopScan() }
                        .controlSize(.small)
                        .help("Stop scanning; the scan can be continued")
                } else {
                    Text("\(index.programs.count) programs, \(index.methodsById.count) methods")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if model.isClassifying {
                        ProgressView()
                            .controlSize(.mini)
                            .help("Checking object types for programs")
                    }
                }
            }
            HStack(spacing: DesignTokens.Spacing.sm) {
                ExplorerScanIssuesMenu(context: context)
                if !model.isClassifying, model.unclassifiedTypeCount > 0 {
                    Button {
                        model.retryTypeChecks(service: service)
                    } label: {
                        Label("Type check incomplete. Retry", systemImage: "questionmark.circle")
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("Some object types could not be checked, so programs of those types may be missing.")
                }
            }
            if !context.crawler.options.isDefaultRoot {
                Text("Scan below \(context.crawler.options.rootName)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(context.crawler.options.root.toString())
            }
        }
        .font(.caption)
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .background(.bar)
    }
}
