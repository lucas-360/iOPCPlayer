//
//  AddressBarView.swift
//  OPC_player
//
//  Address bar for direct NodeId / BrowsePath navigation with autocomplete
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit

struct AddressBarView: View {
    @Environment(MainViewModel.self) private var viewModel
    @State private var addressText: String = ""
    @State private var isEditing: Bool = false
    /// Cached autocomplete matches, recomputed only when the text changes.
    @State private var suggestions: [NodeSearchHit] = []
    /// Keyboard-highlighted suggestion (↑/↓), nil = none.
    @State private var highlightedIndex: Int?
    /// Suggestions appear only after the user typed (not for the prefilled id).
    @State private var userHasTyped = false
    /// Text set by code (prefilled id, Clear); a change to exactly this
    /// value is not typing. A value, not a flag: onChange doesn't fire for
    /// the text present when the field mounts, so a flag would swallow the
    /// first keystroke.
    @State private var programmaticText: String?
    /// Why the last Go failed; shown under the bar.
    @State private var addressError: String?
    @State private var isNavigating = false
    @State private var showClearFavoritesConfirmation = false
    @FocusState private var isFocused: Bool

    /// Upper bound for autocomplete matches (the dropdown shows this many).
    private static let maxSuggestions = 8

    private var showsSuggestions: Bool {
        isEditing && userHasTyped && !suggestions.isEmpty && addressError == nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                navigationButtons

                ToolbarDivider()

                addressField

                ToolbarDivider()

                quickActions
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .background(.bar)

            Divider()
        }
        // Dropdown and error hang below the bar over the content instead of
        // pushing the window layout down.
        .overlay(alignment: .bottomLeading) {
            if isEditing, let addressError {
                errorMessage(addressError)
                    .alignmentGuide(.bottom) { $0[.top] }
            } else if showsSuggestions {
                suggestionsDropdown
                    .alignmentGuide(.bottom) { $0[.top] }
            }
        }
        .zIndex(1)
        // Debounced so typing doesn't walk the whole loaded tree per keystroke.
        .task(id: addressText) {
            guard userHasTyped, !addressText.isEmpty else {
                suggestions = []
                return
            }
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            suggestions = computeSuggestions(for: addressText)
            highlightedIndex = nil
        }
        // Favorites follow the connected server (legacy entries get adopted).
        .task(id: viewModel.browseVM.serverIdentity) {
            if viewModel.isConnected { viewModel.favoritesVM.serverDidConnect() }
        }
        .background {
            // ⌘L focuses the address bar (as in browsers).
            HiddenShortcuts {
                Button("Edit Address") { beginEditing() }
                    .keyboardShortcut("l", modifiers: .command)
            }
        }
        .modifier(ClearFavoritesConfirmation(viewModel: viewModel, isPresented: $showClearFavoritesConfirmation))
    }

    private func errorMessage(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(Color.statusError)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .frame(maxWidth: 560, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
            .shadow(color: .black.opacity(0.12), radius: 8, x: 0, y: 4)
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.top, DesignTokens.Spacing.xs)
    }

    // Navigation Buttons

    private var navigationButtons: some View {
        HStack(spacing: DesignTokens.Spacing.xxs) {
            Button {
                Task { await viewModel.goBack() }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.toolbarIcon)
            }
            .buttonStyle(.borderless)
            .disabled(!viewModel.canGoBack)
            .keyboardShortcut(KeyboardShortcuts.goBack)
            .help("Go Back (\u{2318}[)")
            .accessibilityLabel(Text("Go Back"))

            Button {
                Task { await viewModel.goForward() }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.toolbarIcon)
            }
            .buttonStyle(.borderless)
            .disabled(!viewModel.canGoForward)
            .keyboardShortcut(KeyboardShortcuts.goForward)
            .help("Go Forward (\u{2318}])")
            .accessibilityLabel(Text("Go Forward"))

            Menu {
                HistoryMenuContent(viewModel: viewModel)
            } label: {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .frame(width: 24)
            .help("Browse History")
            .accessibilityLabel(Text("Browse History"))

            Menu {
                RecentNodesMenuContent(viewModel: viewModel)
            } label: {
                Image(systemName: "clock")
                    .font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .frame(width: 24)
            .help("Recent Nodes")
            .accessibilityLabel(Text("Recent Nodes"))
        }
    }

    // Address Field

    private var addressField: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if isEditing {
                editableAddressField
            } else {
                breadcrumbView
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var editableAddressField: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Image(systemName: "link")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField("Address", text: $addressText,
                      prompt: Text("NodeId (ns=2;s=…, nsu=…;i=…) or path (/Objects/2:Line1)"))
                .labelsHidden()
                .textFieldStyle(.plain)
                .font(.system(.subheadline, design: .monospaced))
                .focused($isFocused)
                .onSubmit { submit() }
                .onKeyPress(.downArrow) { moveHighlight(by: 1) }
                .onKeyPress(.upArrow) { moveHighlight(by: -1) }
                .onKeyPress(.escape) {
                    if showsSuggestions {
                        suggestions = []
                        highlightedIndex = nil
                    } else {
                        endEditing()
                    }
                    return .handled
                }
                .onChange(of: addressText) { _, newValue in
                    if newValue != programmaticText { userHasTyped = true }
                    programmaticText = nil
                    addressError = nil
                }
                .accessibilityHint(Text("Up and down arrows choose a suggestion, Return opens it."))

            if isNavigating {
                ProgressView()
                    .controlSize(.small)
            } else if !addressText.isEmpty {
                Button {
                    setText("")
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(Text("Clear"))
                .accessibilityLabel(Text("Clear"))
            }

            Button {
                submit()
            } label: {
                Image(systemName: "arrow.right.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .disabled(addressText.isEmpty || isNavigating)
            .help(Text("Go"))
            .accessibilityLabel(Text("Go to Address"))

            Button {
                endEditing()
            } label: {
                Text("Cancel")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .background(.quaternary.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.sm)
                .strokeBorder(Color.statusError, lineWidth: addressError == nil ? 0 : 1)
        )
    }

    private var breadcrumbView: some View {
        HStack(spacing: 0) {
            Button {
                beginEditing()
            } label: {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: "link")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)

                    if let node = viewModel.selectedNode {
                        Text(node.nodeId.toString())
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text("Click to enter a NodeId or path…")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .padding(.vertical, DesignTokens.Spacing.xs)
                .background(.quaternary.opacity(0.25))
                .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm))
            }
            .buttonStyle(.plain)
            .help("Enter a NodeId or BrowsePath (\u{2318}L)")
            .accessibilityLabel(Text("Address"))
            .accessibilityValue(Text(verbatim: viewModel.selectedNode?.nodeId.toString() ?? ""))
            .contextMenu {
                if let node = viewModel.selectedNode {
                    nodeCopyMenu(node)
                }
            }

            Spacer(minLength: DesignTokens.Spacing.sm)

            if let node = viewModel.selectedNode {
                breadcrumb(node)
                    .frame(maxWidth: 420)
            }
        }
    }

    private func breadcrumb(_ node: BrowseTreeNode) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DesignTokens.Spacing.xxs) {
                let path = node.path
                ForEach(Array(path.enumerated()), id: \.element.id) { index, pathNode in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }

                    Button {
                        Task { await viewModel.selectNode(pathNode) }
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.xxs) {
                            Image(systemName: pathNode.nodeClass.iconName)
                                .font(.system(size: 10))
                                .foregroundStyle(pathNode.nodeClass.iconColor)
                                .accessibilityHidden(true)

                            Text(pathNode.displayName)
                                .font(.caption)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, DesignTokens.Spacing.xs)
                        .padding(.vertical, DesignTokens.Spacing.xxs)
                        .background(index == path.count - 1 ? Color.accentColor.opacity(0.1) : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("\(pathNode.displayName), \(pathNode.nodeClass.displayName)"))
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Path"))
    }

    @ViewBuilder
    private func nodeCopyMenu(_ node: BrowseTreeNode) -> some View {
        Button("Copy Node ID") { NodeClipboard.copy(node.nodeId.toString()) }
        Button("Copy Node ID (nsu=)") { NodeClipboard.copy(NodeClipboard.expandedId(node.nodeId, in: viewModel)) }
        Button("Copy Browse Path") { NodeClipboard.copy(BrowsePathText.text(for: node)) }
    }

    // Quick Actions

    private var quickActions: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if let node = viewModel.selectedNode {
                let isFavorite = viewModel.isFavorite(node)
                Button {
                    viewModel.toggleFavorite(node)
                } label: {
                    Image(systemName: isFavorite ? "star.fill" : "star")
                        .foregroundStyle(isFavorite ? Color.accessibleYellow : Color.secondary)
                }
                .buttonStyle(.borderless)
                .help(isFavorite ? "Remove from Favorites" : "Add to Favorites")
                .accessibilityLabel(Text(isFavorite ? "Remove from Favorites" : "Add to Favorites"))
            }

            Menu {
                FavoritesMenuContent(viewModel: viewModel) {
                    showClearFavoritesConfirmation = true
                }
            } label: {
                Image(systemName: "star.circle")
                    .font(.toolbarIcon)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 24)
            .help("Favorites")
            .accessibilityLabel(Text("Favorites"))

            Menu {
                QuickNavigationMenuContent(viewModel: viewModel)
            } label: {
                Image(systemName: "folder.badge.gearshape")
                    .font(.toolbarIcon)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 24)
            .help("Quick Navigation")
            .accessibilityLabel(Text("Quick Navigation"))

            Button {
                Task {
                    if let node = viewModel.selectedNode {
                        await viewModel.loadNodeInfo(for: node)
                        await viewModel.loadNodeReferences(for: node)
                    }
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.toolbarIcon)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(KeyboardShortcuts.refresh)
            .disabled(viewModel.selectedNode == nil)
            .help("Refresh Node (\u{2318}R)")
            .accessibilityLabel(Text("Refresh Node"))
        }
    }

    // Suggestions Dropdown

    private var suggestionsDropdown: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, suggestion in
                Button {
                    open(suggestion)
                } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: suggestion.nodeClass.iconName)
                            .font(.caption)
                            .foregroundStyle(suggestion.nodeClass.iconColor)
                            .frame(width: 20)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(suggestion.displayName)
                                .font(.subheadline)
                                .lineLimit(1)

                            Text(verbatim: suggestion.pathString.isEmpty
                                 ? suggestion.nodeId.toString()
                                 : "\(suggestion.nodeId.toString())  ·  \(suggestion.pathString)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer(minLength: DesignTokens.Spacing.sm)

                        Badge(verbatim: suggestion.nodeClass.displayName, color: suggestion.nodeClass.iconColor, style: .subtle)
                    }
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .padding(.vertical, DesignTokens.Spacing.sm)
                    .background(index == highlightedIndex ? Color.accentColor.opacity(0.18) : Color.clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("\(suggestion.displayName), \(suggestion.nodeClass.displayName)"))
                .accessibilityAddTraits(index == highlightedIndex ? [.isSelected] : [])

                if index < suggestions.count - 1 {
                    Divider()
                        .padding(.leading, 40)
                }
            }
        }
        .frame(maxWidth: 560)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.md).strokeBorder(Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.15), radius: 10, x: 0, y: 4)
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.top, DesignTokens.Spacing.xs)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Suggestions"))
    }

    // Suggestions

    /// Recent nodes, then the loaded tree, then the server search index (when
    /// it was built); stops at `maxSuggestions`.
    private func computeSuggestions(for text: String) -> [NodeSearchHit] {
        let search = Self.cleaned(text).lowercased()
        guard !search.isEmpty else { return [] }
        let limit = Self.maxSuggestions
        var results: [NodeSearchHit] = []
        var seen = Set<OPCUANodeId>()

        for node in viewModel.recentNodes where results.count < limit {
            let key = NodeSearchMatcher.key(displayName: node.displayName, browseName: node.browseName,
                                            nodeId: node.nodeId.toString())
            if key.contains(search), seen.insert(node.nodeId).inserted {
                results.append(NodeSearchHit(node: node))
            }
        }
        for hit in NodeSearchMatcher.treeHits(in: viewModel.rootNodes, query: search, classes: nil, limit: limit)
        where results.count < limit && seen.insert(hit.nodeId).inserted {
            results.append(hit)
        }
        let index = viewModel.browseVM.searchIndex
        // Never suggest nodes indexed on a previously connected server.
        index.validate(identity: viewModel.browseVM.serverIdentity)
        if results.count < limit, index.hasResults {
            for hit in index.hits(for: search, classes: nil, limit: limit)
            where results.count < limit && seen.insert(hit.nodeId).inserted {
                results.append(hit)
            }
        }
        return results
    }

    private func moveHighlight(by delta: Int) -> KeyPress.Result {
        guard showsSuggestions else { return .ignored }
        let count = suggestions.count
        if let current = highlightedIndex {
            highlightedIndex = (current + delta + count) % count
        } else {
            highlightedIndex = delta > 0 ? 0 : count - 1
        }
        if let index = highlightedIndex {
            AccessibilityNotification.Announcement(suggestions[index].displayName).post()
        }
        return .handled
    }

    // Actions

    private func beginEditing() {
        withAnimation(DesignTokens.Animation.fast) {
            isEditing = true
            userHasTyped = false
            addressError = nil
            suggestions = []
            highlightedIndex = nil
            if let node = viewModel.selectedNode {
                setText(node.nodeId.toString())
            }
        }
        isFocused = true
        selectAllSoon()
    }

    private func endEditing() {
        withAnimation(DesignTokens.Animation.fast) {
            isEditing = false
            userHasTyped = false
            addressError = nil
            suggestions = []
            highlightedIndex = nil
        }
        programmaticText = nil
    }

    private func setText(_ text: String) {
        guard text != addressText else { return }
        programmaticText = text
        addressText = text
    }

    /// Selects the whole field so typing replaces it (after focus moved).
    private func selectAllSoon() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
        }
    }

    /// Pasted ids often carry quotes or spaces.
    static func cleaned(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let quotes: Set<Character> = ["\"", "'", "“", "”", "‘", "’", "`"]
        while let first = result.first, quotes.contains(first) { result.removeFirst() }
        while let last = result.last, quotes.contains(last) { result.removeLast() }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func submit() {
        if showsSuggestions, let index = highlightedIndex, suggestions.indices.contains(index) {
            open(suggestions[index])
        } else if let first = firstSuggestionForFreeText() {
            // "Temp" + Return: neither a NodeId nor a path, so take the best match.
            open(first)
        } else {
            navigateToAddress()
        }
    }

    /// First suggestion when the typed text is a plain name (no NodeId, no
    /// path). Computed now, so a Return faster than the suggestion debounce
    /// still finds it.
    private func firstSuggestionForFreeText() -> NodeSearchHit? {
        let text = Self.cleaned(addressText)
        guard userHasTyped, !text.isEmpty, !BrowsePathText.looksLikePath(text),
              !Self.looksLikeNodeId(text), viewModel.opcuaService.parseNodeId(text) == nil else { return nil }
        if showsSuggestions, let first = suggestions.first { return first }
        return computeSuggestions(for: text).first
    }

    /// Text meant as a NodeId (also an invalid one, which should show the
    /// NodeId error instead of opening a name match).
    static func looksLikeNodeId(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return ["ns=", "nsu=", "i=", "s=", "g=", "b="].contains { lowered.hasPrefix($0) }
    }

    private func open(_ suggestion: NodeSearchHit) {
        let path = suggestion.pathIds.isEmpty ? nil : suggestion.pathIds
        run { await viewModel.browseVM.navigateToNode(suggestion.nodeId, knownPath: path) }
    }

    private func navigateToAddress() {
        let text = Self.cleaned(addressText)
        guard !text.isEmpty else { return }

        if BrowsePathText.looksLikePath(text) {
            run {
                do {
                    let target = try await viewModel.browseVM.resolveBrowsePath(text)
                    return await viewModel.browseVM.navigateToNode(target.nodeId, knownPath: target.path)
                } catch {
                    addressError = error.localizedDescription
                    return false
                }
            }
            return
        }

        // ns=/nsu= forms; nsu= is resolved against the server's namespace table.
        guard let nodeId = viewModel.opcuaService.parseNodeId(text) else {
            let message = text.hasPrefix("nsu=")
                ? String(localized: "Unknown namespace URI. Check the URI or use ns=<index>.")
                : String(localized: "Invalid NodeId. Use a form like ns=2;s=MyNode, nsu=urn:example;i=5 or a path like /Objects/Server.")
            addressError = message
            AccessibilityNotification.Announcement(message).post()
            selectAllSoon()
            return
        }
        run { await viewModel.browseVM.navigateToNode(nodeId) }
    }

    /// Runs a navigation; the field closes on success and stays open (text
    /// selected) on failure.
    private func run(_ navigation: @escaping @MainActor () async -> Bool) {
        isNavigating = true
        suggestions = []
        Task {
            let succeeded = await navigation()
            isNavigating = false
            if succeeded {
                endEditing()
            } else {
                if addressError == nil {
                    addressError = String(localized: "The node could not be opened.")
                }
                isFocused = true
                selectAllSoon()
            }
        }
    }
}

#Preview {
    AddressBarView()
        .environment(MainViewModel())
        .frame(width: 800)
}
