//
//  ImprovedNodeBrowserView.swift
//  OPC_player
//
//  Improved tree view with better search, keyboard navigation, and performance
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit

/// Settings key: show the Server NodeManagement actions (add/delete nodes on
/// the server) in the browser's context menu. Off by default, so a click on a
/// production server can't delete nodes by accident.
enum BrowserSettings {
    static let showNodeManagementKey = "browser.showNodeManagement"
}

/// Node whose locally recorded values are shown in a sheet.
struct RecordedHistoryRequest: Identifiable {
    let nodeId: String
    let displayName: String
    let endpointUrl: String?
    var id: String { "\(endpointUrl ?? "")|\(nodeId)" }
}

struct ImprovedNodeBrowserView: View {
    @Environment(MainViewModel.self) private var viewModel
    // Search, filters and selection live in NavigationState so they survive
    // tab switches (this view is recreated each time).
    @Environment(NavigationState.self) private var navigationState
    /// Rows the list asked the view model to show in the detail pane; their
    /// selectedNode change must not reset the list selection.
    @State private var listRequestedNodeIDs: Set<BrowseTreeNode.ID> = []
    @AppStorage(MonitorDensity.storageKey) private var density: MonitorDensity = .standard
    @Environment(\.defaultMinListRowHeight) private var defaultRowHeight
    @State private var searchResults: [NodeSearchHit] = []
    @State private var showMethodCallSheet = false
    @State private var recordedHistory: RecordedHistoryRequest?
    /// Variable of the context menu's "Write Value…".
    @State private var writeTarget: NodeWriteTarget?
    /// Rows that pass the text/class filter (matches plus their ancestors);
    /// nil = no filter. Computed once per change, not per row.
    @State private var filterMatchIDs: Set<BrowseTreeNode.ID>?
    @State private var isRefreshing = false
    @FocusState private var searchFieldFocused: Bool

    private static let searchResultLimit = 1_000

    private var nav: Bindable<NavigationState> { Bindable(navigationState) }
    private var browseVM: BrowseViewModel { viewModel.browseVM }

    private var searchText: String {
        get { navigationState.browserSearchText }
        nonmutating set { navigationState.browserSearchText = newValue }
    }

    private var showSearchResults: Bool {
        get { navigationState.browserShowSearchResults }
        nonmutating set { navigationState.browserShowSearchResults = newValue }
    }

    private var showOnlyVariables: Bool {
        get { navigationState.browserShowOnlyVariables }
        nonmutating set { navigationState.browserShowOnlyVariables = newValue }
    }

    private var showOnlyMethods: Bool {
        get { navigationState.browserShowOnlyMethods }
        nonmutating set { navigationState.browserShowOnlyMethods = newValue }
    }

    /// Class filter with OR semantics: "Variables" + "Methods" shows both.
    private var classFilter: Set<OPCUANodeClass>? {
        var classes: Set<OPCUANodeClass> = []
        if showOnlyVariables { classes.insert(.variable) }
        if showOnlyMethods { classes.insert(.method) }
        return classes.isEmpty ? nil : classes
    }

    /// Inputs of the tree filter; it is recomputed when any of them changes.
    private struct FilterKey: Equatable {
        let text: String
        let classes: Set<OPCUANodeClass>?
        /// Throttled tree change counter (not a tree walk per render).
        let treeRevision: Int
    }

    /// Inputs of the open result list.
    private struct ResultsKey: Equatable {
        let text: String
        let classes: Set<OPCUANodeClass>?
        let indexRevision: Int
        /// A model change (re-run schedules the index rebuild) and a
        /// restored connection (a rebuild that had to wait can start).
        let indexInvalidation: Int
        let isConnected: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            browserToolbar

            Divider()

            searchBar

            if let expansion = browseVM.expansion {
                expansionBar(expansion)
            }

            if hasActiveFilters {
                activeFiltersBar
            }

            Divider()

            if showSearchResults {
                searchResultsView
            } else if viewModel.rootNodes.isEmpty {
                emptyState
            } else {
                treeView
            }

            browserFooter
        }
        .frame(minWidth: 280)
        .monitorAddFlow(.browser)
        .task {
            if viewModel.rootNodes.isEmpty && viewModel.isConnected {
                await viewModel.loadRootNodes()
            }
        }
        // Debounced tree filter: one traversal per change instead of a
        // recursive walk per row and keystroke.
        .task(id: FilterKey(text: searchText.trimmingCharacters(in: .whitespaces), classes: classFilter,
                            treeRevision: browseVM.treeRevision)) {
            if !searchText.isEmpty {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
            }
            filterMatchIDs = Self.filterMatches(in: viewModel.rootNodes, text: searchText, classes: classFilter)
        }
        // While the result list is open, typing, the class filter, new
        // server results (throttled by the index), model changes and a
        // restored connection re-search, debounced.
        .task(id: ResultsKey(text: searchText.trimmingCharacters(in: .whitespaces), classes: classFilter,
                             indexRevision: browseVM.searchIndex.revision,
                             indexInvalidation: browseVM.searchIndex.invalidation,
                             isConnected: viewModel.isConnected)) {
            guard showSearchResults, !searchText.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, showSearchResults else { return }
            performSearch()
        }
        .onAppear(perform: restoreViewState)
        .background {
            HiddenShortcuts {
                // ⌥⌘F: filter the tree.
                Button("Search Tree") { searchFieldFocused = true }
                    .keyboardShortcut("f", modifiers: [.command, .option])
                // ⌃⌘M: add the selection to the Data Monitor.
                Button("Add to Data Monitor") { addSelectionToMonitor() }
                    .keyboardShortcut(BrowserNodeActions.addToMonitorShortcut)
            }
        }
        .sheet(isPresented: $showMethodCallSheet) {
            MethodCallView(isSheet: true)
                .environment(viewModel)
                .frame(minWidth: 520, minHeight: 420)
        }
        .sheet(item: Binding(
            get: { viewModel.pendingNodeAdd },
            set: { viewModel.pendingNodeAdd = $0 }
        )) { request in
            AddNodeSheet(request: request)
                .environment(viewModel)
                .frame(minWidth: 460)
        }
        .sheet(item: $recordedHistory) { request in
            RecordedNodeHistoryView(nodeId: request.nodeId, displayName: request.displayName,
                                    endpointUrl: request.endpointUrl)
        }
        .sheet(item: $writeTarget) { target in
            DataPointWriteSheet(nodeId: target.nodeId, displayName: target.displayName,
                                service: viewModel.opcuaService)
        }
    }

    // Toolbar

    // Back/Forward live in the address bar above (one place for navigation).
    private var browserToolbar: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Menu {
                QuickNavigationMenuContent(viewModel: viewModel)
            } label: {
                Image(systemName: "folder.badge.gearshape")
                    .font(.caption)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 28)
            .help("Quick Navigation")
            .accessibilityLabel(Text("Quick Navigation"))

            Menu {
                Toggle("Show Variables", isOn: nav.browserShowOnlyVariables)
                Toggle("Show Methods", isOn: nav.browserShowOnlyMethods)
                Text("Both together show variables and methods.")
                Divider()
                Button("Clear Filters") {
                    clearFilters()
                }
                Divider()
                NodeManagementToggle()
            } label: {
                // Filled symbol + accent colour so "active" isn't colour-only.
                Image(systemName: hasClassFilter
                      ? "line.3.horizontal.decrease.circle.fill"
                      : "line.3.horizontal.decrease.circle")
                    .font(.caption)
                    .foregroundStyle(hasClassFilter ? Color.accentColor : Color.secondary)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 28)
            .help("Filter Nodes")
            .accessibilityLabel(Text("Filter Nodes"))
            .accessibilityValue(hasClassFilter ? Text("Active") : Text("Off"))

            Spacer()

            if isRefreshing {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(Text("Refreshing"))
            }

            Button {
                refreshTree()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .disabled(isRefreshing)
            .help("Refresh Tree (keeps expanded nodes and selection)")
            .accessibilityLabel(Text("Refresh Tree"))

            Menu {
                Button("Expand All") {
                    browseVM.expand(viewModel.rootNodes, toLevel: nil)
                }
                Button("Collapse All") {
                    browseVM.cancelExpansion()
                    viewModel.rootNodes.forEach(browseVM.collapse)
                }
                Divider()
                Button("Expand to Level 2") {
                    browseVM.expand(viewModel.rootNodes, toLevel: 2)
                }
                Button("Expand to Level 3") {
                    browseVM.expand(viewModel.rootNodes, toLevel: 3)
                }
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.caption)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 28)
            .help("Expand/Collapse")
            .accessibilityLabel(Text("Expand/Collapse"))
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .liquidGlassBackground(.toolbar, in: Rectangle())
    }

    private func expansionBar(_ expansion: BrowseViewModel.ExpansionProgress) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if expansion.isRunning {
                ProgressView()
                    .controlSize(.small)
                Text("Expanding: \(expansion.loadedNodes) nodes loaded")
                    .monospacedDigit()
                Spacer(minLength: 4)
                Button("Cancel") { browseVM.cancelExpansion() }
                    .controlSize(.small)
            } else {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("Stopped after \(expansion.loadedNodes) nodes (limit \(expansion.limit)).")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("OK") { browseVM.dismissExpansionNote() }
                    .controlSize(.small)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .accessibilityElement(children: .combine)
    }

    // Search Bar

    private var searchBar: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            // Short prompt so it fits the narrow tree column; the Return
            // behaviour is in the tooltip.
            TextField("Search Nodes", text: nav.browserSearchText, prompt: Text("Filter tree (⌥⌘F)"))
                .labelsHidden()
                .help(Text("Filter the tree as you type; press Return to list all matches"))
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($searchFieldFocused)
                .onSubmit {
                    performSearch()
                }
                .onChange(of: searchText) { _, newValue in
                    // Non-empty text re-searches in the debounced ResultsKey task.
                    if newValue.isEmpty {
                        showSearchResults = false
                        searchResults = []
                    }
                }
                .onKeyPress(.escape) {
                    guard !searchText.isEmpty else { return .ignored }
                    clearSearch()
                    return .handled
                }

            if !searchText.isEmpty {
                Button {
                    withAnimation(DesignTokens.Animation.fast) { clearSearch() }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help(Text("Clear Search"))
                .accessibilityLabel(Text("Clear Search"))

                Button {
                    performSearch()
                } label: {
                    Image(systemName: "return")
                        .font(.system(size: 10, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("List all results (also from the server)")
                .accessibilityLabel(Text("List Results"))
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.sm + 2)
        .padding(.vertical, DesignTokens.Spacing.sm)
        // Subtle rounded field rather than a full-width grey band so the column
        // reads as one clean content surface, consistent with the detail pane.
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(.quaternary.opacity(0.18))
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .padding(.vertical, 4)
        )
    }

    // Active Filters

    private var hasClassFilter: Bool { showOnlyVariables || showOnlyMethods }

    private var hasActiveFilters: Bool {
        hasClassFilter || showSearchResults
    }

    private var activeFiltersBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                if showOnlyVariables {
                    Chip(label: "Variables", icon: "square.fill", color: .nodeVariable) {
                        showOnlyVariables = false
                    }
                }

                if showOnlyMethods {
                    Chip(label: "Methods", icon: "function", color: .nodeMethod) {
                        showOnlyMethods = false
                    }
                }

                if showSearchResults {
                    Chip(verbatim: "\"\(searchText)\" (\(searchResults.count))", icon: "magnifyingglass", color: .blue) {
                        clearSearch()
                    }
                }

                Spacer()

                Button("Clear All") {
                    clearFilters()
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, DesignTokens.Spacing.xs)
        }
        .background(Color.secondary.opacity(0.05))
    }

    // Search Results View

    private var searchResultsView: some View {
        VStack(spacing: 0) {
            ServerSearchStatusView(index: browseVM.searchIndex,
                                   loadedNodeCount: browseVM.loadedNodeCount,
                                   resultCount: searchResults.count, resultLimit: Self.searchResultLimit) {
                browseVM.startServerSearchIndex(force: $0)
            }
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, DesignTokens.Spacing.xs)

            if searchResults.isEmpty {
                VStack(spacing: DesignTokens.Spacing.sm) {
                    Text("No matching nodes")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if !browseVM.searchIndex.isComplete && !browseVM.searchIndex.isRunning {
                        Button("Search Whole Server") { browseVM.startServerSearchIndex() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(searchResults) { hit in
                        Button {
                            open(hit)
                        } label: {
                            NodeSearchHitRow(hit: hit)
                        }
                        .buttonStyle(.plain)
                        .itemProvider { NodeDragPayload.itemProvider(for: hit.draggableInfo) }
                        .contextMenu {
                            NodeSearchHitMenu(hit: hit, viewModel: viewModel) { open(hit) }
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
        }
    }

    // Empty State

    private var emptyState: some View {
        VStack(spacing: DesignTokens.Spacing.lg) {
            if viewModel.isLoading {
                ProgressView()
                    .controlSize(.regular)
                Text("Loading address space…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                EmptyStateView(
                    icon: "folder.badge.questionmark",
                    title: "No Nodes",
                    message: "No nodes available in the address space",
                    actionTitle: "Load Root Nodes"
                ) {
                    Task { await viewModel.loadRootNodes() }
                }
            }
        }
    }

    // Tree View

    // Real list selection: click, arrow keys and VoiceOver all select a node;
    // ⌘-click and ⇧-click extend it. The detail pane follows the primary node.
    private var treeView: some View {
        ScrollViewReader { proxy in
            List(selection: Binding(get: { navigationState.browserSelection }, set: updateSelection)) {
                ForEach(visibleRoots) { node in
                    ImprovedNodeTreeRow(
                        showMethodCallSheet: $showMethodCallSheet,
                        recordedHistory: $recordedHistory,
                        writeTarget: $writeTarget,
                        node: node,
                        filter: filterMatchIDs,
                        isCompact: density.isCompact
                    )
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, density.isCompact ? 18 : defaultRowHeight)
            // ⌘C copies the selected rows as a table (NodeId, nsu=, name, path, class).
            .onCopyCommand {
                let nodes = selectedNodes()
                guard !nodes.isEmpty else { return [] }
                return [NSItemProvider(object: NodeClipboard.tsv(nodes, in: viewModel) as NSString)]
            }
            // Follow selections made elsewhere (back/forward, address bar, search).
            .onChange(of: viewModel.selectedNode?.id) { _, id in
                guard let id else {
                    navigationState.browserSelection = []
                    return
                }
                // Our own detail request: the list selection is already right.
                if listRequestedNodeIDs.remove(id) != nil { return }
                if !navigationState.browserSelection.contains(id) {
                    navigationState.browserSelection = [id]
                }
                // Rows of a just revealed path appear in the next layout pass.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(60))
                    withAnimation(DesignTokens.Animation.fast) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
            .onAppear {
                // Back from another tab: show the selected node again.
                if let id = viewModel.selectedNode?.id {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
        }
    }

    private var visibleRoots: [BrowseTreeNode] {
        guard let filterMatchIDs else { return viewModel.rootNodes }
        return viewModel.rootNodes.filter { filterMatchIDs.contains($0.id) }
    }

    /// Ids of rows to show for `text` and `classes`: every node that matches
    /// both, plus its ancestors. Nil when no filter is active.
    static func filterMatches(in roots: [BrowseTreeNode], text: String,
                              classes: Set<OPCUANodeClass>?) -> Set<BrowseTreeNode.ID>? {
        let needle = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty || classes != nil else { return nil }
        var result = Set<BrowseTreeNode.ID>()
        // Iterative post-order walk (deep trees must not overflow the stack).
        var stack: [(node: BrowseTreeNode, visited: Bool)] = roots.map { ($0, false) }
        var included: [BrowseTreeNode.ID: Bool] = [:]
        while let (node, visited) = stack.popLast() {
            if !visited {
                stack.append((node, true))
                stack.append(contentsOf: node.children.map { ($0, false) })
                continue
            }
            let classMatches = classes.map { $0.contains(node.nodeClass) } ?? true
            let textMatches = needle.isEmpty || NodeSearchMatcher.key(
                displayName: node.displayName, browseName: node.browseName,
                nodeId: node.nodeId.toString()).contains(needle)
            let isIncluded = (classMatches && textMatches) || node.children.contains { included[$0.id] == true }
            included[node.id] = isIncluded
            if isIncluded { result.insert(node.id) }
        }
        return result
    }

    // Selection

    /// List selection changed (click, ⌘/⇧-click, keys); the detail pane
    /// follows the primary row.
    private func updateSelection(_ newValue: Set<BrowseTreeNode.ID>) {
        let old = navigationState.browserSelection
        guard newValue != old else { return }
        navigationState.browserSelection = newValue
        guard let primary = primaryID(old: old, new: newValue),
              primary != viewModel.selectedNode?.id,
              let node = BrowserTree.node(withID: primary, in: viewModel.rootNodes) else { return }
        listRequestedNodeIDs.insert(primary)
        Task {
            // Fast ⌘-clicks: skip rows that were deselected again meanwhile.
            guard navigationState.browserSelection.contains(primary) else {
                listRequestedNodeIDs.remove(primary)
                return
            }
            await viewModel.selectNode(node)
        }
    }

    /// Node shown in the detail pane: the clicked/added row.
    private func primaryID(old: Set<BrowseTreeNode.ID>, new: Set<BrowseTreeNode.ID>) -> BrowseTreeNode.ID? {
        if new.count <= 1 { return new.first }
        let added = new.subtracting(old)
        let current = viewModel.selectedNode?.id
        if added.count == 1 { return added.first }
        if added.isEmpty {
            // Only removals: keep the current node while it stays selected.
            if let current, new.contains(current) { return current }
            return BrowserTree.nodes(withIDs: new, in: viewModel.rootNodes).first?.id
        }
        // ⇧-click adds a range; the clicked row is its far end from the anchor.
        let order = BrowserTree.visibleIDs(in: viewModel.rootNodes)
        let index = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        guard let current, let anchor = index[current] else { return added.first }
        return added.max { abs((index[$0] ?? anchor) - anchor) < abs((index[$1] ?? anchor) - anchor) }
    }

    private func selectedNodes() -> [BrowseTreeNode] {
        let selection = navigationState.browserSelection
        if selection.isEmpty, let selected = viewModel.selectedNode { return [selected] }
        return BrowserTree.nodes(withIDs: selection, in: viewModel.rootNodes)
    }

    private func addSelectionToMonitor() {
        let nodes = selectedNodes().filter(\.isMonitorable)
        guard !nodes.isEmpty else { return }
        MonitorAddCoordinator.coordinator(for: viewModel)
            .add(BrowserTree.uniqued(nodes.map(\.draggableInfo)), from: .browser, using: viewModel)
    }

    /// Re-apply state kept in NavigationState after the view was recreated.
    private func restoreViewState() {
        if let id = viewModel.selectedNode?.id, !navigationState.browserSelection.contains(id) {
            navigationState.browserSelection = [id]
        }
        browseVM.searchIndex.validate(identity: browseVM.serverIdentity)
        if showSearchResults {
            if searchText.isEmpty {
                showSearchResults = false
            } else {
                performSearch()
            }
        }
    }

    // Footer

    // Flat bar: small text on clear glass was unreadable over busy content.
    private var browserFooter: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text("\(browseVM.loadedNodeCount) nodes")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)

            if navigationState.browserSelection.count > 1 {
                Text("\(navigationState.browserSelection.count) selected")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }

            Spacer()

            if let selected = viewModel.selectedNode {
                Text(selected.nodeId.toString())
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.sm + 2)
        .padding(.vertical, DesignTokens.Spacing.xs + 2)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    // Actions

    /// Result list: loaded tree first, then the server index (one row per NodeId).
    private func performSearch() {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return }
        // The server's model changed since the crawl: crawl again, rate
        // limited (the new entries swap in and re-run this search).
        browseVM.rebuildServerSearchIndexIfNeeded()
        var results = NodeSearchMatcher.treeHits(in: viewModel.rootNodes, query: query,
                                                 classes: classFilter, limit: Self.searchResultLimit)
        var seen = Set(results.map(\.nodeId))
        let index = browseVM.searchIndex
        if index.hasResults {
            for hit in index.hits(for: query, classes: classFilter, limit: Self.searchResultLimit)
            where results.count < Self.searchResultLimit && seen.insert(hit.nodeId).inserted {
                results.append(hit)
            }
        }
        searchResults = results
        showSearchResults = true
    }

    private func open(_ hit: NodeSearchHit) {
        Task {
            if await browseVM.open(hit) {
                showSearchResults = false
            }
        }
    }

    private func clearSearch() {
        searchText = ""
        showSearchResults = false
        searchResults = []
    }

    private func clearFilters() {
        showOnlyVariables = false
        showOnlyMethods = false
        clearSearch()
    }

    private func refreshTree() {
        isRefreshing = true
        Task {
            await browseVM.refreshTree()
            // Keep only rows that still exist (merged nodes keep their ids).
            let remaining = Set(BrowserTree.nodes(withIDs: navigationState.browserSelection,
                                                  in: viewModel.rootNodes).map(\.id))
            var selection = remaining
            if let selected = viewModel.selectedNode?.id { selection.insert(selected) }
            if selection != navigationState.browserSelection { navigationState.browserSelection = selection }
            isRefreshing = false
        }
    }
}

/// Settings toggle for the NodeManagement context menu entries.
struct NodeManagementToggle: View {
    @AppStorage(BrowserSettings.showNodeManagementKey) private var showNodeManagement = false

    var body: some View {
        Toggle("Show Server NodeManagement Actions", isOn: $showNodeManagement)
    }
}

// Add Node Sheet (Remote NodeManagement)

struct AddNodeSheet: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(\.dismiss) private var dismiss
    let request: MainViewModel.NodeAddRequest

    @State private var browseName: String = ""
    @State private var displayName: String = ""
    @State private var nodeId: String = ""
    @State private var dataType: String = "Double"
    @State private var namespaceIndex: UInt16 = 1
    @State private var isWorking = false
    @State private var errorMessage: String?

    /// Requested NodeId text; nil when empty (the server assigns one).
    private var requestedId: OPCUANodeId? {
        viewModel.opcuaService.parseNodeId(nodeId)
    }

    private var isNodeIdInvalid: Bool {
        !nodeId.trimmingCharacters(in: .whitespaces).isEmpty && requestedId == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: request.isVariable ? "plus.square" : "cube.badge.plus")
                    .font(.title2).foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text(request.isVariable ? "Add Variable" : "Add Object")
                    .font(.title2.bold())
                Spacer()
            }

            Text("Under: \(request.parent.displayName)  ·  \(request.parent.nodeId.toString())")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)

            Form {
                TextField("Browse Name", text: $browseName)
                Picker("Namespace", selection: $namespaceIndex) {
                    ForEach(Array(viewModel.namespaceArray.enumerated()), id: \.offset) { index, uri in
                        if let ns = UInt16(exactly: index) {
                            Text(verbatim: "\(index): \(uri)").tag(ns)
                        }
                    }
                }
                TextField("Display Name (optional)", text: $displayName)
                TextField("Requested NodeId (optional, e.g. ns=1;s=MyNode)", text: $nodeId)
                if isNodeIdInvalid {
                    Text("This is not a valid NodeId.")
                        .font(.caption)
                        .foregroundStyle(Color.statusError)
                }
                if request.isVariable {
                    TextField("Data Type (e.g. Double, Int32, String)", text: $dataType)
                }
            }
            .formStyle(.grouped)

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.statusError)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if viewModel.isReadOnly {
                Label(BrowserNodeActions.readOnlyNote, systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(isWorking ? "Adding…" : "Add") {
                    add()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(browseName.isEmpty || isWorking || isNodeIdInvalid || viewModel.isReadOnly)
                .help(viewModel.isReadOnly ? Text(verbatim: BrowserNodeActions.readOnlyNote) : Text("Add the node on the server"))
            }
        }
        .padding(20)
        .onAppear {
            // Default: the namespace of the parent, else the first server namespace.
            let parentNs = request.parent.nodeId.namespaceIndex
            namespaceIndex = parentNs > 0 ? parentNs : (viewModel.namespaceArray.count > 1 ? 1 : 0)
            if let requested = requestedId { namespaceIndex = requested.namespaceIndex }
        }
    }

    /// Closes only on success; errors stay in the sheet with the input.
    private func add() {
        isWorking = true
        errorMessage = nil
        Task {
            do {
                try await viewModel.browseVM.addRemoteNode(
                    under: request.parent, isVariable: request.isVariable, requestedId: requestedId,
                    browseName: browseName, namespaceIndex: namespaceIndex,
                    displayName: displayName, dataType: dataType)
                isWorking = false
                dismiss()
            } catch {
                isWorking = false
                errorMessage = OPCUAError.describe(error)
            }
        }
    }
}

// Improved Node Tree Row

struct ImprovedNodeTreeRow: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState
    @AppStorage(BrowserSettings.showNodeManagementKey) private var showNodeManagement = false
    @Environment(\.openWindow) private var openWindow
    @Environment(ConnectionPool.self) private var pool: ConnectionPool?
    @State private var showDeleteConfirmation = false
    @Binding var showMethodCallSheet: Bool
    @Binding var recordedHistory: RecordedHistoryRequest?
    @Binding var writeTarget: NodeWriteTarget?
    @Bindable var node: BrowseTreeNode
    /// Rows to show (matches and their ancestors); nil = all.
    let filter: Set<BrowseTreeNode.ID>?
    var isCompact: Bool = false

    private var browseVM: BrowseViewModel { viewModel.browseVM }

    var body: some View {
        DisclosureGroup(
            isExpanded: $node.isExpanded,
            content: {
                ForEach(filteredChildren) { child in
                    ImprovedNodeTreeRow(
                        showMethodCallSheet: $showMethodCallSheet,
                        recordedHistory: $recordedHistory,
                        writeTarget: $writeTarget,
                        node: child,
                        filter: filter,
                        isCompact: isCompact
                    )
                }
            },
            label: {
                nodeLabel
            }
        )
        .tag(node.id)
        // Native List drag: the outline view keeps ⌘/⇧-click selection intact
        // and drags every selected row (one provider per row). A drag gesture
        // on the row content took the clicks away from the list.
        .itemProvider { NodeDragPayload.itemProvider(for: node.draggableInfo) }
        // `initial`: rows created already expanded (expand to level, reveal)
        // load their children too.
        .onChange(of: node.isExpanded, initial: true) { _, isExpanded in
            // Load only: expandNode would toggle a node another browse
            // loaded meanwhile and collapse the row the user just opened.
            if isExpanded && !node.isLoaded && !node.isLoading {
                Task {
                    await browseVM.loadExpandedRow(node)
                }
            }
        }
    }

    private var nodeLabel: some View {
        HStack(spacing: isCompact ? DesignTokens.Spacing.xs + 2 : DesignTokens.Spacing.sm) {
            // Icon with subtle background
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(node.nodeClass.iconColor.opacity(isSelected ? 0.15 : 0.08))
                    .frame(width: isCompact ? 16 : 22, height: isCompact ? 16 : 22)

                Image(systemName: node.nodeClass.iconName)
                    .font(.system(size: isCompact ? 9 : 11, weight: .medium))
                    .foregroundStyle(node.nodeClass.iconColor)
            }

            // Name and ID
            // Hierarchical styles so the native selection highlight keeps contrast.
            if isCompact {
                // One line: name, then the id in the remaining width.
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.xs + 2) {
                    Text(node.displayName)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                        .layoutPriority(1)
                    Text(node.nodeId.toString())
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(node.displayName)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .lineLimit(1)
                        .foregroundStyle(.primary)

                    Text(node.nodeId.toString())
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 4)

            // Type mini-badge for variables and methods
            if node.nodeClass == .variable || node.nodeClass == .method {
                Text(verbatim: node.nodeClass == .variable ? "VAR" : "MTD")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(node.nodeClass.iconColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(node.nodeClass.iconColor.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }

            if let error = browseVM.loadError(for: node) {
                Button {
                    Task { await browseVM.retryLoad(node) }
                } label: {
                    Image(systemName: "exclamationmark.arrow.trianglehead.counterclockwise")
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.borderless)
                .help(Text("Loading failed: \(error). Click to try again."))
                .accessibilityLabel(Text("Loading failed, try again"))
            }

            // Loading indicator
            if node.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 14, height: 14)
            }
        }
        .padding(.vertical, isCompact ? 0 : 3)
        .contentShape(Rectangle())
        // One VoiceOver element: name and node class, the NodeId as value.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "\(node.displayName), \(node.nodeClass.displayName)"))
        .accessibilityValue(Text(verbatim: accessibilityValueText))
        .contextMenu {
            nodeContextMenu
        }
        .confirmationDialog(
            "Delete this node on the server?",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete Node", role: .destructive) {
                Task { await browseVM.deleteRemoteNode(node) }
            }
            .disabled(viewModel.isReadOnly)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("“\(node.displayName)” (\(node.nodeId.toString())) and its references will be deleted on the connected server. This can't be undone.")
        }
    }

    private var accessibilityValueText: String {
        var parts = [node.nodeId.toString()]
        if node.isLoading { parts.append(String(localized: "Loading")) }
        if browseVM.loadError(for: node) != nil { parts.append(String(localized: "Loading failed")) }
        return parts.joined(separator: ", ")
    }

    private var isSelected: Bool {
        viewModel.selectedNode?.id == node.id
    }

    private var filteredChildren: [BrowseTreeNode] {
        guard let filter else { return node.children }
        return node.children.filter { filter.contains($0.id) }
    }

    /// Selected rows when this row is part of a multi-selection, else this row.
    private var targetNodes: [BrowseTreeNode] {
        let selection = navigationState.browserSelection
        if selection.count > 1, selection.contains(node.id) {
            return BrowserTree.nodes(withIDs: selection, in: viewModel.rootNodes)
        }
        return [node]
    }

    @ViewBuilder
    private var nodeContextMenu: some View {
        let targets = targetNodes
        Group {
            Button {
                NodeClipboard.copy(targets.map { $0.nodeId.toString() }.joined(separator: "\n"))
            } label: {
                Label(targets.count > 1 ? "Copy Node IDs" : "Copy Node ID", systemImage: "doc.on.doc")
            }

            Button {
                NodeClipboard.copy(targets.map { NodeClipboard.expandedId($0.nodeId, in: viewModel) }
                    .joined(separator: "\n"))
            } label: {
                Label("Copy Node ID (nsu=)", systemImage: "doc.on.doc")
            }

            Button {
                NodeClipboard.copy(targets.map(\.displayName).joined(separator: "\n"))
            } label: {
                Label("Copy Display Name", systemImage: "textformat")
            }

            Button {
                NodeClipboard.copy(targets.map(BrowsePathText.text(for:)).joined(separator: "\n"))
            } label: {
                Label("Copy Browse Path", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
            }

            Button {
                NodeClipboard.copy(NodeClipboard.tsv(targets, in: viewModel))
            } label: {
                Label("Copy as Table", systemImage: "tablecells")
            }
        }

        Divider()

        // Node actions
        let isReadOnly = viewModel.isReadOnly
        if node.nodeClass == .variable {
            Button {
                Task {
                    await viewModel.selectNode(node)
                    await viewModel.refreshCurrentValue()
                }
            } label: {
                Label("Read Value", systemImage: "arrow.down.doc")
            }

            Button {
                writeTarget = NodeWriteTarget(nodeId: node.nodeId, displayName: node.displayName)
            } label: {
                Label(isReadOnly ? LocalizedStringKey("Write Value… (read-only connection)") : LocalizedStringKey("Write Value…"),
                      systemImage: "square.and.pencil")
            }
            .disabled(isReadOnly)

            Button {
                Task { await viewModel.selectNode(node) }
                let variables = targets.filter { $0.nodeClass == .variable }
                BrowserNodeActions.openServerHistory(variables.map { ($0.nodeId, $0.displayName) },
                                                     in: navigationState)
            } label: {
                Label("Read Server History…", systemImage: "clock.arrow.circlepath")
            }

            Button {
                recordedHistory = RecordedHistoryRequest(nodeId: node.nodeId.toString(),
                                                         displayName: node.displayName,
                                                         endpointUrl: viewModel.opcuaService.endpointUrl)
            } label: {
                Label("Recorded History of This Node…", systemImage: "chart.xyaxis.line")
            }
        }

        if node.isMonitorable {
            // Applies to the whole selection when this row is part of it;
            // objects and folders add every variable below them.
            AddToMonitorMenuItems(viewModel: viewModel,
                                  nodes: BrowserTree.uniqued(targets.filter(\.isMonitorable).map(\.draggableInfo)),
                                  showsShortcut: true)
        }

        if BrowserNodeActions.canScanBelow(node.nodeClass) {
            Button {
                BrowserNodeActions.showDataPoints(below: node.nodeId, name: node.displayName, of: viewModel,
                                                  in: pool, openWindow: openWindow)
            } label: {
                Label("Show Data Points Below", systemImage: "list.bullet.rectangle")
            }
            .disabled(pool == nil || !viewModel.isConnected)
        }

        if node.nodeClass == .object {
            // The attribute is known once the node was selected (details read).
            let notifier = viewModel.selectedNode === node ? viewModel.selectedNodeInfo?.eventNotifier : nil
            Button {
                if notifier != nil {
                    BrowserNodeActions.useAsEventNotifier(node.nodeId, name: node.displayName, of: viewModel,
                                                          in: navigationState)
                } else {
                    let nodeId = node.nodeId, name = node.displayName
                    Task {
                        await BrowserNodeActions.useAsEventNotifierChecked(nodeId, name: name, of: viewModel,
                                                                           in: navigationState)
                    }
                }
            } label: {
                Label("Use as Event Notifier", systemImage: "bell.badge")
            }
            .disabled(!BrowserNodeActions.canNotifyEvents(nodeClass: node.nodeClass, eventNotifier: notifier))
            .help(Text("Monitor the events of this object; apply the change in the Events tab"))
        }

        if node.nodeClass == .method {
            let callBlocked = !BrowserNodeActions.canCall(node.nodeId, readOnly: isReadOnly)
            Button {
                Task {
                    await viewModel.selectNode(node)
                    // selectNode reads the arguments; open only when that worked.
                    if viewModel.methodVM.methodForSelection != nil {
                        showMethodCallSheet = true
                    } else if viewModel.selectedNode === node {
                        let message = viewModel.methodVM.loadError(for: node.nodeId)
                            ?? String(localized: "The method information could not be read.")
                        viewModel.presentError(message)
                    }
                }
            } label: {
                Label(callBlocked ? LocalizedStringKey("Call Method… (read-only connection)") : LocalizedStringKey("Call Method…"),
                      systemImage: "play.circle")
            }
            .disabled(callBlocked)
        }

        Divider()

        // Favorites
        Button {
            viewModel.toggleFavorite(node)
        } label: {
            Label(
                viewModel.isFavorite(node) ? "Remove from Favorites" : "Add to Favorites",
                systemImage: viewModel.isFavorite(node) ? "star.fill" : "star"
            )
        }

        Divider()

        // Tree actions
        Button {
            browseVM.expand([node], toLevel: nil)
        } label: {
            Label("Expand All", systemImage: "arrow.up.left.and.arrow.down.right")
        }

        Button {
            browseVM.collapse(node)
        } label: {
            Label("Collapse All", systemImage: "arrow.down.right.and.arrow.up.left")
        }

        Divider()

        Button {
            Task { await browseVM.refresh(node) }
        } label: {
            Label("Refresh", systemImage: "arrow.clockwise")
        }

        if showNodeManagement {
            Divider()

            // Remote NodeManagement (writes to the connected server)
            Menu {
                if isReadOnly {
                    Text(verbatim: BrowserNodeActions.readOnlyNote)
                    Divider()
                }
                Button {
                    viewModel.pendingNodeAdd = .init(parent: node, isVariable: false)
                } label: {
                    Label("Add Object Here…", systemImage: "cube.badge.plus")
                }
                .disabled(isReadOnly)
                Button {
                    viewModel.pendingNodeAdd = .init(parent: node, isVariable: true)
                } label: {
                    Label("Add Variable Here…", systemImage: "plus.square")
                }
                .disabled(isReadOnly)
                Divider()
                Button(role: .destructive) {
                    showDeleteConfirmation = true
                } label: {
                    Label("Delete Node on Server…", systemImage: "trash")
                }
                .disabled(isReadOnly)
            } label: {
                Label("Server NodeManagement", systemImage: "square.and.pencil")
            }
        }
    }
}

#Preview {
    ImprovedNodeBrowserView()
        .environment(MainViewModel())
        .environment(NavigationState())
        .frame(minWidth: 300, minHeight: 600)
}
