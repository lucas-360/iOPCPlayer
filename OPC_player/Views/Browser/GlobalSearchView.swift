//
//  GlobalSearchView.swift
//  OPC_player
//
//  Node search (⌘F) over the loaded tree and, on request, the whole server
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct GlobalSearchView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.dismiss) private var dismiss
    @State private var selectedResultID: NodeSearchHit.ID?
    @State private var searchText: String = ""
    @State private var searchResults: [NodeSearchHit] = []
    @State private var searchScope: SearchScope = .all
    @FocusState private var isFieldFocused: Bool

    /// Rows shown at most (the crawl index can hold far more matches).
    private static let resultLimit = 1_000

    enum SearchScope: String, CaseIterable {
        case all = "All"
        case objects = "Objects"
        case variables = "Variables"
        case methods = "Methods"
        case types = "Types"

        var nodeClasses: [OPCUANodeClass] {
            switch self {
            case .all: return OPCUANodeClass.allCases
            case .objects: return [.object]
            case .variables: return [.variable]
            case .methods: return [.method]
            case .types: return [.objectType, .variableType, .dataType, .referenceType]
            }
        }

        var classFilter: Set<OPCUANodeClass>? {
            self == .all ? nil : Set(nodeClasses)
        }

        var localizedTitle: LocalizedStringKey {
            switch self {
            case .all: return "All"
            case .objects: return "Objects"
            case .variables: return "Variables"
            case .methods: return "Methods"
            case .types: return "Types"
            }
        }
    }

    private var index: AddressSpaceIndex { viewModel.browseVM.searchIndex }

    /// Re-run the search when any input changes (text, scope, new crawl
    /// results), after a model change (schedules the index rebuild) and when
    /// the connection is back (a rebuild that had to wait can start).
    private struct SearchKey: Equatable {
        let text: String
        let scope: SearchScope
        let indexRevision: Int
        let indexInvalidation: Int
        let isConnected: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            searchBar

            Divider()

            if searchText.count < 2 {
                emptyStateView
            } else if searchResults.isEmpty {
                noResultsView
            } else {
                resultsList
            }
        }
        .frame(minWidth: 520, minHeight: 600)
        .onAppear {
            index.validate(identity: viewModel.browseVM.serverIdentity)
            isFieldFocused = true
        }
        .task(id: SearchKey(text: searchText, scope: searchScope, indexRevision: index.revision,
                            indexInvalidation: index.invalidation, isConnected: viewModel.isConnected)) {
            // Debounced: typing and streaming crawl results re-filter at most every 200 ms.
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            performSearch()
        }
    }

    // Search Bar

    private var searchBar: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Search Nodes")
                    .font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                TextField("Search Nodes", text: $searchText,
                          prompt: Text("Name, BrowseName or NodeId (at least 2 characters)"))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .focused($isFieldFocused)
                    .onSubmit {
                        performSearch()
                        if let first = searchResults.first { selectedResultID = first.id }
                    }

                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                        searchResults = []
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(Text("Clear Search"))
                    .accessibilityLabel(Text("Clear Search"))
                }
            }

            HStack {
                Text("Search in:")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("Scope", selection: $searchScope) {
                    ForEach(SearchScope.allCases, id: \.self) { scope in
                        Text(scope.localizedTitle).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            ServerSearchStatusView(index: index, loadedNodeCount: viewModel.browseVM.loadedNodeCount,
                                   resultCount: searchResults.count, resultLimit: Self.resultLimit) {
                viewModel.browseVM.startServerSearchIndex(force: $0)
            }
        }
        .padding()
    }

    // Results List

    // Single click selects, Return / double-click opens (primaryAction).
    private var resultsList: some View {
        List(searchResults, selection: $selectedResultID) { hit in
            NodeSearchHitRow(hit: hit)
                .tag(hit.id)
                .itemProvider { NodeDragPayload.itemProvider(for: hit.draggableInfo) }
        }
        .listStyle(.plain)
        .contextMenu(forSelectionType: NodeSearchHit.ID.self) { ids in
            if let hit = hit(for: ids.first) {
                NodeSearchHitMenu(hit: hit, viewModel: viewModel) { open(hit) }
            }
        } primaryAction: { ids in
            if let hit = hit(for: ids.first) { open(hit) }
        }
    }

    private func hit(for id: NodeSearchHit.ID?) -> NodeSearchHit? {
        guard let id else { return nil }
        return searchResults.first { $0.id == id }
    }

    // States

    private var noResultsView: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("No results found")
                .font(.headline)
            if index.isRunning {
                Text("The server is still being searched…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !index.isComplete {
                Text("Only the loaded part of the tree was searched.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Search Whole Server") {
                    viewModel.browseVM.startServerSearchIndex()
                }
                .buttonStyle(.borderedProminent)
            } else {
                Text("Try a different search term or scope")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: "text.magnifyingglass")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Search Nodes")
                .font(.headline)
            Text("Searches the loaded tree; “Search Whole Server” also scans the address space below Objects.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                Text("Quick searches:")
                    .font(.caption)
                    .fontWeight(.medium)

                // Terms stay English: they match technical BrowseNames.
                HStack {
                    QuickSearchButton(term: "Server", action: { searchText = "Server" })
                    QuickSearchButton(term: "Temperature", action: { searchText = "Temperature" })
                    QuickSearchButton(term: "Status", action: { searchText = "Status" })
                }
            }
            .padding(.top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    // Search Logic

    /// Loaded tree first (exact tree rows), then the crawl index; one row per NodeId.
    private func performSearch() {
        guard searchText.count >= 2 else {
            searchResults = []
            return
        }
        let query = searchText.trimmingCharacters(in: .whitespaces)
        let classes = searchScope.classFilter
        // The server's model changed since the crawl: crawl again, rate
        // limited (the new entries swap in and re-run this search).
        viewModel.browseVM.rebuildServerSearchIndexIfNeeded()
        var results = NodeSearchMatcher.treeHits(in: viewModel.rootNodes, query: query,
                                                 classes: classes, limit: Self.resultLimit)
        var seen = Set(results.map(\.nodeId))
        if index.hasResults {
            for hit in index.hits(for: query, classes: classes, limit: Self.resultLimit)
            where results.count < Self.resultLimit && seen.insert(hit.nodeId).inserted {
                results.append(hit)
            }
        }
        searchResults = results
    }

    /// Show the hit in the browser: switch tab, place it in the tree, select
    /// it and close the sheet.
    private func open(_ hit: NodeSearchHit) {
        navigationState.selectedTab = .browser
        dismiss()
        Task { await viewModel.browseVM.open(hit) }
    }
}

// Shared search UI

/// Progress and controls of the server-wide search index.
struct ServerSearchStatusView: View {
    let index: AddressSpaceIndex
    let loadedNodeCount: Int
    let resultCount: Int
    let resultLimit: Int
    /// Starts the crawl; true = rescan.
    let start: (Bool) -> Void
    @AppStorage(AddressSpaceIndex.limitKey) private var nodeLimit = AddressSpaceIndex.defaultLimit

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if index.isRunning {
                ProgressView()
                    .controlSize(.small)
                if index.isRebuilding {
                    // The previous entries stay searchable meanwhile.
                    Text("Updating server index: \(index.browsedCount) browsed, previous results stay searchable")
                        .monospacedDigit()
                } else {
                    Text("Searching server: \(index.entries.count) nodes found, \(index.browsedCount) browsed")
                        .monospacedDigit()
                }
                Spacer(minLength: DesignTokens.Spacing.sm)
                Button("Cancel") { index.cancel() }
                    .controlSize(.small)
            } else {
                Text(summary)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: DesignTokens.Spacing.sm)
                Menu {
                    Picker("Node Limit", selection: $nodeLimit) {
                        ForEach(AddressSpaceIndex.limitChoices, id: \.self) { limit in
                            Text(verbatim: limit.formatted()).tag(limit)
                        }
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Upper bound for the server search")
                .accessibilityLabel(Text("Server Search Limit"))
                Button(buttonTitle) {
                    start(index.isComplete)
                }
                .controlSize(.small)
                .help(index.isOutdated
                      ? Text("The server's model changed since the last search. Results can be missing or point to removed nodes.")
                      : Text("Browse the server's address space for the search"))
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .contain)
    }

    private var buttonTitle: LocalizedStringKey {
        if index.isOutdated { return "Rescan" }
        return index.isComplete ? "Search Again" : "Search Whole Server"
    }

    private var summary: String {
        var parts = [String(localized: "\(resultCount) results")]
        if resultCount >= resultLimit {
            parts.append(String(localized: "first \(resultLimit) shown"))
        }
        if index.isComplete {
            parts.append(String(localized: "server index: \(index.entries.count) nodes"))
            if index.wasTruncated {
                parts.append(String(localized: "limit reached"))
            }
            // Updates itself when the model has been quiet for a while
            // (at most once a minute); Rescan does it at once.
            if index.isOutdated {
                parts.append(String(localized: "index outdated"))
            }
        } else {
            parts.append(String(localized: "\(loadedNodeCount) loaded nodes searched"))
        }
        if let error = index.lastError, index.isComplete {
            parts.append(String(localized: "some branches failed: \(error)"))
        }
        return parts.joined(separator: " · ")
    }
}

struct NodeSearchHitRow: View {
    let hit: NodeSearchHit

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: hit.nodeClass.iconName)
                .font(.title3)
                .foregroundStyle(hit.nodeClass.iconColor)
                .frame(width: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(hit.displayName)
                    .font(.headline)
                    .lineLimit(1)

                Text(hit.nodeId.toString())
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if !hit.pathNames.isEmpty {
                    Text(verbatim: hit.pathString)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }

            Spacer(minLength: DesignTokens.Spacing.sm)

            Badge(verbatim: hit.nodeClass.displayName, color: hit.nodeClass.iconColor, style: .subtle)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("\(hit.displayName), \(hit.nodeClass.displayName)"))
        .accessibilityValue(Text(verbatim: hit.nodeId.toString()))
    }
}

/// Context menu of a search result.
struct NodeSearchHitMenu: View {
    let hit: NodeSearchHit
    let viewModel: MainViewModel
    let open: () -> Void

    var body: some View {
        Button("Show in Browser", systemImage: "arrow.right.circle", action: open)
        if hit.nodeClass == .variable || hit.nodeClass == .object || hit.nodeClass == .view {
            AddToMonitorMenuItems(viewModel: viewModel, nodes: [hit.draggableInfo])
        }
        Divider()
        Button("Copy Node ID", systemImage: "doc.on.doc") { NodeClipboard.copy(hit.nodeId.toString()) }
        Button("Copy Node ID (nsu=)") { NodeClipboard.copy(NodeClipboard.expandedId(hit.nodeId, in: viewModel)) }
        Button("Copy Display Name") { NodeClipboard.copy(hit.displayName) }
    }
}

struct QuickSearchButton: View {
    /// Technical search term (BrowseName fragment); shown verbatim.
    let term: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(verbatim: term)
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.secondary.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Search for “\(term)”"))
    }
}

extension BrowseViewModel {
    /// Selects a search hit at its place in the tree.
    @discardableResult
    func open(_ hit: NodeSearchHit) async -> Bool {
        if let rowId = hit.treeRowId, let node = BrowserTree.node(withID: rowId, in: main.rootNodes) {
            expandAncestors(of: node)
            await selectNode(node)
            return true
        }
        return await navigateToNode(hit.nodeId, knownPath: hit.pathIds.isEmpty ? nil : hit.pathIds)
    }
}

#Preview {
    GlobalSearchView()
        .environment(MainViewModel())
        .environment(NavigationState())
        .frame(minWidth: 500, minHeight: 600)
}
