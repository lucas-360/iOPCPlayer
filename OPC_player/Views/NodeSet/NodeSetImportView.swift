//
//  NodeSetImportView.swift
//  OPC_player
//
//  Enhanced view for importing and browsing NodeSet XML files with full navigation
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import UniformTypeIdentifiers

struct NodeSetImportView: View {
    @Environment(MainViewModel.self) private var mainViewModel
    @Environment(NavigationState.self) private var navigationState
    @State private var viewModel = NodeSetViewModel()
    @State private var showFileImporter = false
    @State private var showErrorAlert = false
    @State private var showMergeConfirmation = false

    /// Distinct selection type, so other sidebar rows (e.g. the node class
    /// filters) never become selectable by accident. Keyed by the import's
    /// identity: two files with the same name stay distinct.
    private struct NodeSetSelection: Hashable {
        let id: UUID
    }

    var body: some View {
        NodeSetColumnsLayout {
            sidebar
        } nodeList: {
            nodeList
        } detail: {
            nodeDetail
        }
        .navigationTitle("NodeSet Browser")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                // Navigation buttons
                HStack(spacing: 4) {
                    Button {
                        viewModel.goBack()
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(!viewModel.canGoBack)
                    .help("Go Back")
                    .accessibilityLabel(Text("Go Back"))

                    Button {
                        viewModel.goForward()
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .disabled(!viewModel.canGoForward)
                    .help("Go Forward")
                    .accessibilityLabel(Text("Go Forward"))
                }

                Divider()

                Button {
                    showFileImporter = true
                } label: {
                    Label("Import NodeSet", systemImage: "doc.badge.plus")
                }

                Button {
                    requestOpenInProfessionalEditor()
                } label: {
                    Label("Open in Professional Editor", systemImage: "arrow.up.forward.app")
                }
                .disabled(selectedImportURL == nil || viewModel.isLoading)
                .help("Open the selected NodeSet in the Professional Editor")

                if viewModel.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 16, height: 16)
                }
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.xml],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    // Delay import to allow ViewBridge cleanup
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(100))
                        await importNodeSet(from: url)
                    }
                }
            case .failure(let error):
                viewModel.errorMessage = error.localizedDescription
                showErrorAlert = true
            }
        }
        .alert("Import Error", isPresented: $showErrorAlert) {
            Button("OK") {
                viewModel.errorMessage = nil
            }
        } message: {
            Text(viewModel.errorMessage ?? String(localized: "Unknown error"))
        }
        .confirmationDialog(
            "Open in Professional Editor?",
            isPresented: $showMergeConfirmation,
            titleVisibility: .visible
        ) {
            Button("Open as New Project") {
                openInProfessionalEditor(merge: false)
            }
            Button("Import into Current Project") {
                openInProfessionalEditor(merge: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The Professional Editor already contains a project. Open the NodeSet as a new project (replacing the current one) or import its nodes into the current project?")
        }
    }

    // Import & hand-over

    private func importNodeSet(from url: URL) async {
        // The view model ignores overlapping imports; don't map a URL to a stale selection.
        guard !viewModel.isLoading else { return }
        await viewModel.importNodeSet(from: url)
        if viewModel.errorMessage != nil {
            // A file that cannot be parsed must say why instead of showing nothing.
            showErrorAlert = true
        }
    }

    /// Source file of the selected set, needed to hand it to the Professional Editor.
    private var selectedImportURL: URL? {
        viewModel.selectedNodeSet?.sourceURL
    }

    private func requestOpenInProfessionalEditor() {
        // With a project: open as new project or import into it (merge).
        if mainViewModel.nodeSetEditorVM.currentProject != nil {
            showMergeConfirmation = true
        } else {
            openInProfessionalEditor(merge: false)
        }
    }

    private func openInProfessionalEditor(merge: Bool) {
        guard let url = selectedImportURL else { return }
        let editor = mainViewModel.nodeSetEditorVM
        Task { @MainActor in
            if merge {
                if let result = await editor.importIntoProject(from: url) {
                    ToastManager.postSuccess(
                        String(localized: "Imported into Project"),
                        message: String(localized: "\(result.added) nodes added, \(result.skipped) skipped (NodeId already exists)."))
                }
            } else {
                // Asks first when the current project has unsaved changes.
                guard await editor.openNodeSet(from: url) else {
                    if editor.errorMessage != nil { navigationState.selectedTab = .professionalEditor }
                    return
                }
            }
            // Switch even on failure: the editor shows its own error alert.
            navigationState.selectedTab = .professionalEditor
        }
    }

    // Sidebar

    private var sidebarSelection: Binding<NodeSetSelection?> {
        Binding(
            get: { viewModel.selectedNodeSet.map { NodeSetSelection(id: $0.id) } },
            set: { newValue in
                guard let newValue else { return }
                viewModel.select(id: newValue.id)
            }
        )
    }

    private var sidebar: some View {
        List(selection: sidebarSelection) {
            // NodeSets Section
            Section("Imported NodeSets") {
                if viewModel.parsedNodeSets.isEmpty {
                    Text("No NodeSets imported")
                        .foregroundStyle(.secondary)
                        .italic()
                } else {
                    ForEach(viewModel.parsedNodeSets) { nodeSet in
                        NodeSetRowView(nodeSet: nodeSet)
                            .tag(NodeSetSelection(id: nodeSet.id))
                            .contextMenu {
                                if let url = nodeSet.sourceURL {
                                    Button("Reload from Disk") {
                                        Task { await importNodeSet(from: url) }
                                    }
                                    Button("Show in Finder") {
                                        NSWorkspace.shared.activateFileViewerSelecting([url])
                                    }
                                    Divider()
                                }
                                Button("Close") {
                                    viewModel.closeNodeSet(id: nodeSet.id)
                                }
                            }
                    }
                }
            }

            if let nodeSet = viewModel.selectedNodeSet {
                // Clickable Namespaces
                // The index is the ns= value (ns=0 first, then the file's table).
                Section("Namespaces (\(viewModel.namespaceTable.count))") {
                    ForEach(Array(viewModel.namespaceTable.enumerated()), id: \.offset) { index, uri in
                        NamespaceRowView(
                            index: index,
                            uri: uri,
                            nodeCount: viewModel.nodesInNamespace(index),
                            onTap: {
                                viewModel.filterByNamespace(index)
                            }
                        )
                    }
                }

                // Clickable Models
                Section("Models (\(nodeSet.models.count))") {
                    ForEach(nodeSet.models) { model in
                        ModelRowView(model: model) {
                            viewModel.filterByModelUri(model.modelUri)
                        }
                    }
                }

                // Clickable Statistics - click to filter by type
                Section("Node Types") {
                    ForEach(nodeSet.nodesByClass.sorted(by: { $0.value > $1.value }), id: \.key) { nodeClass, count in
                        NodeClassFilterRow(
                            nodeClass: nodeClass,
                            count: count,
                            isSelected: viewModel.filterNodeClass == nodeClass
                        ) {
                            if viewModel.filterNodeClass == nodeClass {
                                viewModel.filterNodeClass = nil
                            } else {
                                viewModel.filterNodeClass = nodeClass
                            }
                        }
                    }
                }

                // Quick Navigation
                Section("Quick Navigation") {
                    QuickNavButton(title: "Root Types", icon: "cube.transparent", color: .purple) {
                        viewModel.navigateToRootTypes()
                    }
                    QuickNavButton(title: "Base Data Types", icon: EditableNodeClass.dataType.iconName, color: EditableNodeClass.dataType.color) {
                        viewModel.navigateToDataTypes()
                    }
                    QuickNavButton(title: "Reference Types", icon: "arrow.triangle.branch", color: .pink) {
                        viewModel.navigateToReferenceTypes()
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    // Node List

    private var nodeList: some View {
        VStack(spacing: 0) {
            // Enhanced Filter bar
            VStack(spacing: 8) {
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search nodes…", text: $viewModel.searchText)
                        .textFieldStyle(.plain)

                    if !viewModel.searchText.isEmpty {
                        Button {
                            viewModel.searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Clear search")
                        .accessibilityLabel(Text("Clear search"))
                    }
                }

                // One row when the list column is wide enough; otherwise the
                // node count and Clear move below the pickers.
                ViewThatFits(in: .horizontal) {
                    HStack {
                        filterPickers
                        Spacer()
                        filterSummary
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            filterPickers
                        }
                        HStack {
                            Spacer(minLength: 0)
                            filterSummary
                        }
                    }
                }
            }
            .padding(8)
            .background(Color.secondary.opacity(0.05))

            Divider()

            // Breadcrumb navigation
            if !viewModel.navigationPath.isEmpty {
                BreadcrumbView(path: viewModel.navigationPath) { node in
                    viewModel.navigateToNode(node)
                }
            }

            if let _ = viewModel.selectedNodeSet {
                // Native selection: arrow keys, VoiceOver and the system highlight.
                List(viewModel.filteredNodes, id: \.id, selection: nodeSelection) { node in
                    EnhancedNodeRowView(node: node, viewModel: viewModel)
                }
                .listStyle(.plain)
            } else {
                ContentUnavailableView(
                    "Select a NodeSet",
                    systemImage: "doc.text",
                    description: Text("Import a NodeSet XML file to browse its contents")
                )
            }
        }
    }

    @ViewBuilder
    private var filterPickers: some View {
        // Node class filter - use Optional<String> for proper type matching.
        // Title hidden (kept for VoiceOver) so the popup gets the full width.
        Picker("Class", selection: $viewModel.filterNodeClass) {
            Text("All Types").tag(Optional<String>.none)
            ForEach(viewModel.availableNodeClasses, id: \.self) { cls in
                Text(verbatim: cls).tag(Optional<String>.some(cls))
            }
        }
        .labelsHidden()
        .frame(minWidth: 80, maxWidth: 160)

        // Namespace filter - use Optional<Int> for proper type matching
        if viewModel.selectedNodeSet != nil {
            Picker("Namespace", selection: $viewModel.filterNamespaceIndex) {
                Text("All NS").tag(Optional<Int>.none)
                ForEach(Array(viewModel.namespaceTable.indices), id: \.self) { index in
                    Text(verbatim: "ns=\(index)").tag(Optional<Int>.some(index))
                }
                // A filter set from a node outside the table stays selectable.
                if let current = viewModel.filterNamespaceIndex,
                   !viewModel.namespaceTable.indices.contains(current) {
                    Text(verbatim: "ns=\(current)").tag(Optional<Int>.some(current))
                }
            }
            .labelsHidden()
            .frame(minWidth: 70, maxWidth: 110)
        }
    }

    @ViewBuilder
    private var filterSummary: some View {
        // Results count
        Text("\(viewModel.filteredNodes.count) nodes")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize()

        if viewModel.hasActiveFilters {
            Button("Clear") {
                viewModel.clearFilters()
            }
            .font(.caption)
            .fixedSize()
        }
    }

    /// Selection keyed by node id; the setter routes through selectNode so
    /// history and breadcrumb stay in sync.
    private var nodeSelection: Binding<String?> {
        Binding(
            get: { viewModel.selectedNode?.id },
            set: { newValue in
                guard let newValue else {
                    viewModel.selectedNode = nil
                    return
                }
                guard newValue != viewModel.selectedNode?.id,
                      let node = viewModel.filteredNodes.first(where: { $0.id == newValue })
                else { return }
                viewModel.selectNode(node)
            }
        )
    }

    // Node Detail

    private var nodeDetail: some View {
        Group {
            if let node = viewModel.selectedNode {
                EnhancedNodeDetailInfoView(node: node, viewModel: viewModel)
            } else {
                ContentUnavailableView(
                    "Select a Node",
                    systemImage: "cube",
                    description: Text("Select a node from the list to view its details")
                )
            }
        }
    }
}

// Namespace Row View

struct NamespaceRowView: View {
    let index: Int
    let uri: String
    let nodeCount: Int
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("ns=\(index)")
                            .font(.system(.caption, design: .monospaced))
                            .fontWeight(.bold)
                            .foregroundStyle(.blue)

                        Text("(\(nodeCount))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    Text(uri)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .buttonStyle(.plain)
        .padding(.vertical, 2)
    }
}

// Model Row View

struct ModelRowView: View {
    let model: NodeSetParser.UAModel
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.modelUri.components(separatedBy: "/").last ?? model.modelUri)
                    .font(.caption)
                    .fontWeight(.medium)
                    .lineLimit(1)

                HStack {
                    if let version = model.version {
                        Text("v\(version)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if let pubDate = model.publicationDate {
                        Text(pubDate)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }
}

// Node Class Filter Row

struct NodeClassFilterRow: View {
    let nodeClass: String
    let count: Int
    let isSelected: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack {
                nodeClassIcon
                Text(nodeClass)
                    .font(.caption)
                Spacer()
                Text("\(count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption)
                        .foregroundStyle(.blue)
                }
            }
            .padding(.vertical, 2)
            .background(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
            .clipShape(.rect(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var nodeClassIcon: some View {
        let (icon, color) = EditableNodeClass.style(forXMLName: nodeClass)

        return Image(systemName: icon)
            .foregroundStyle(color)
            .frame(width: 20)
    }
}

// Quick Nav Button

struct QuickNavButton: View {
    let title: LocalizedStringKey
    let icon: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Image(systemName: icon)
                    .foregroundStyle(color)
                    .frame(width: 20)
                Text(title)
                    .font(.caption)
                Spacer()
                Image(systemName: "arrow.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .buttonStyle(.plain)
    }
}

// Breadcrumb View

struct BreadcrumbView: View {
    let path: [NodeSetParser.UANode]
    let onNavigate: (NodeSetParser.UANode) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(path.enumerated()), id: \.element.id) { index, node in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        onNavigate(node)
                    } label: {
                        Text(node.displayName)
                            .font(.caption)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(
                                index == path.count - 1
                                ? Color.accentColor.opacity(0.15)
                                : Color.secondary.opacity(0.1)
                            )
                            .clipShape(.rect(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 6)
        }
        .background(Color.secondary.opacity(0.03))
    }
}

// Enhanced Node Row View

struct EnhancedNodeRowView: View {
    let node: NodeSetParser.UANode
    let viewModel: NodeSetViewModel

    var body: some View {
        HStack(spacing: 10) {
            nodeClassIcon

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(verbatim: node.displayName)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(node.displayName)

                    if node.isAbstract {
                        Text("abstract")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.1))
                            .clipShape(Capsule())
                    }
                }

                // Clickable Node ID
                HStack(spacing: 4) {
                    // Ids and type names are kept on one line: breaking
                    // "ns=1;i=15001" or "Boolean" mid-word makes them unreadable.
                    Text(verbatim: node.nodeId)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.blue)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(node.nodeId)

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(node.nodeId, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Copy Node ID")
                    .accessibilityLabel(Text("Copy Node ID"))
                }

                // Data type for variables
                if let dataType = node.dataType {
                    // In a narrow list the label goes first, the type stays.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) {
                            Text("DataType:")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .fixedSize()
                            dataTypeButton(dataType)
                                .fixedSize()
                        }
                        dataTypeButton(dataType)
                    }
                }
            }

            Spacer()

            // Reference count badge
            if !node.references.isEmpty {
                Text("\(node.references.count)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.1))
                    .clipShape(Capsule())
            }

            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Copy Node ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(node.nodeId, forType: .string)
            }
            Button("Copy Browse Name") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(node.browseName, forType: .string)
            }
            Divider()
            Button("Show in Namespace") {
                if let ns = extractNamespace(from: node.nodeId) {
                    viewModel.filterByNamespace(ns)
                }
            }
        }
    }

    private func dataTypeButton(_ dataType: String) -> some View {
        Button {
            viewModel.navigateToNodeId(dataType)
        } label: {
            Text(verbatim: viewModel.typeLabel(dataType))
                .font(.caption2)
                .foregroundStyle(.purple)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(viewModel.resolveAlias(dataType))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Data type \(viewModel.typeLabel(dataType))"))
    }

    private var nodeClassIcon: some View {
        let (icon, color) = EditableNodeClass.style(forXMLName: node.nodeClass)

        return Image(systemName: icon)
            .foregroundStyle(color)
            .frame(width: 24)
    }

    private func extractNamespace(from nodeId: String) -> Int? {
        NodeSetStandardIds.namespaceIndex(ofNodeId: nodeId)
    }
}

// Enhanced Node Detail Info View

struct EnhancedNodeDetailInfoView: View {
    let node: NodeSetParser.UANode
    let viewModel: NodeSetViewModel
    @State private var selectedTab: DetailTab = .attributes

    private enum DetailTab: Hashable {
        case attributes, references, hierarchy
    }

    var body: some View {
        VStack(spacing: 0) {
            nodeHeader

            Divider()

            // Tab bar. Hidden title gives VoiceOver a name without changing layout.
            Picker("View", selection: $selectedTab) {
                Text("Attributes").tag(DetailTab.attributes)
                Text("References (\(node.references.count))").tag(DetailTab.references)
                Text("Hierarchy").tag(DetailTab.hierarchy)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding()

            // Tab content: the segmented picker is the only tab chrome, so a
            // plain switch replaces the label-less TabView.
            Group {
                switch selectedTab {
                case .attributes: attributesTab
                case .references: referencesTab
                case .hierarchy: hierarchyTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private var nodeHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(node.displayName)
                    .font(.title2)
                    .fontWeight(.bold)

                Spacer()

                Text(node.nodeClass)
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(nodeClassColor.opacity(0.15))
                    .foregroundStyle(nodeClassColor)
                    .clipShape(Capsule())
            }

            // Clickable Node ID
            HStack {
                Text(node.nodeId)
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(.blue)
                    .textSelection(.enabled)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(node.nodeId, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Copy Node ID")
                .accessibilityLabel(Text("Copy Node ID"))

                Spacer()

                // Namespace badge - clickable
                if let ns = extractNamespace(from: node.nodeId) {
                    Button {
                        viewModel.filterByNamespace(ns)
                    } label: {
                        Text("ns=\(ns)")
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.orange.opacity(0.15))
                            .clipShape(.rect(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                }
            }

            if let description = node.description, !description.isEmpty {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .liquidGlassBackground(.card, in: Rectangle())
    }

    private var attributesTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Basic attributes
                AttributeGroupBox(title: "Basic Attributes") {
                    ClickableAttributeRow(label: "Browse Name", value: node.browseName)
                    ClickableAttributeRow(label: "Display Name", value: node.displayName)
                    ClickableAttributeRow(label: "Node Class", value: node.nodeClass)

                    if node.isAbstract {
                        ClickableAttributeRow(label: "Is Abstract", value: "true")
                    }
                }

                // Type-specific attributes
                if let dataType = node.dataType {
                    AttributeGroupBox(title: "Variable Attributes") {
                        HStack {
                            Text("Data Type")
                                .foregroundStyle(.secondary)
                                .frame(width: 140, alignment: .leading)

                            Button {
                                viewModel.navigateToNodeId(dataType)
                            } label: {
                                HStack {
                                    Text(verbatim: viewModel.typeLabel(dataType))
                                        .foregroundStyle(.purple)
                                        .help(viewModel.resolveAlias(dataType))
                                    Image(systemName: "arrow.right.circle")
                                        .font(.caption)
                                }
                            }
                            .buttonStyle(.plain)

                            Spacer()
                        }

                        if let accessLevel = node.accessLevel {
                            ClickableAttributeRow(label: "Access Level", value: accessLevelString(accessLevel))
                        }

                        if let valueRank = node.valueRank {
                            ClickableAttributeRow(label: "Value Rank", value: valueRankDescription(valueRank))
                        }
                    }
                }

                // Reference type attributes
                if node.nodeClass == "ReferenceType" {
                    AttributeGroupBox(title: "Reference Type Attributes") {
                        if let symmetric = node.symmetric {
                            ClickableAttributeRow(label: "Symmetric", value: symmetric ? "true" : "false")
                        }
                        if let inverseName = node.inverseName {
                            ClickableAttributeRow(label: "Inverse Name", value: inverseName)
                        }
                    }
                }
            }
            .padding()
        }
    }

    private var referencesTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if node.references.isEmpty {
                    ContentUnavailableView(
                        "No References",
                        systemImage: "arrow.triangle.branch",
                        description: Text("This node has no references")
                    )
                } else {
                    // Forward references
                    let forwardRefs = node.references.filter { $0.isForward }
                    if !forwardRefs.isEmpty {
                        ReferenceGroupBox(verbatim: String(localized: "Forward References (\(forwardRefs.count))"), references: forwardRefs, viewModel: viewModel)
                    }

                    // Inverse references
                    let inverseRefs = node.references.filter { !$0.isForward }
                    if !inverseRefs.isEmpty {
                        ReferenceGroupBox(verbatim: String(localized: "Inverse References (\(inverseRefs.count))"), references: inverseRefs, viewModel: viewModel)
                    }
                }
            }
            .padding()
        }
    }

    private var hierarchyTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Parent types (via HasSubtype inverse)
                // Reference types as alias, name or NodeId (i=45, …).
                let parentRefs = node.references.filter { !$0.isForward && viewModel.isReference($0.referenceType, 45) }
                if !parentRefs.isEmpty {
                    AttributeGroupBox(title: "Parent Type") {
                        ForEach(parentRefs) { ref in
                            HierarchyNodeButton(nodeId: ref.targetNodeId, viewModel: viewModel)
                        }
                    }
                }

                // Subtypes (via HasSubtype forward)
                let subtypeRefs = node.references.filter { $0.isForward && viewModel.isReference($0.referenceType, 45) }
                if !subtypeRefs.isEmpty {
                    AttributeGroupBox(verbatim: String(localized: "Subtypes (\(subtypeRefs.count))")) {
                        ForEach(subtypeRefs) { ref in
                            HierarchyNodeButton(nodeId: ref.targetNodeId, viewModel: viewModel)
                        }
                    }
                }

                // Components (via HasComponent forward)
                let componentRefs = node.references.filter { $0.isForward && viewModel.isReference($0.referenceType, 47) }
                if !componentRefs.isEmpty {
                    AttributeGroupBox(verbatim: String(localized: "Components (\(componentRefs.count))")) {
                        ForEach(componentRefs) { ref in
                            HierarchyNodeButton(nodeId: ref.targetNodeId, viewModel: viewModel)
                        }
                    }
                }

                // Properties (via HasProperty forward)
                let propertyRefs = node.references.filter { $0.isForward && viewModel.isReference($0.referenceType, 46) }
                if !propertyRefs.isEmpty {
                    AttributeGroupBox(verbatim: String(localized: "Properties (\(propertyRefs.count))")) {
                        ForEach(propertyRefs) { ref in
                            HierarchyNodeButton(nodeId: ref.targetNodeId, viewModel: viewModel)
                        }
                    }
                }

                // Type Definition
                let typeDefRefs = node.references.filter { $0.isForward && viewModel.isReference($0.referenceType, 40) }
                if !typeDefRefs.isEmpty {
                    AttributeGroupBox(title: "Type Definition") {
                        ForEach(typeDefRefs) { ref in
                            HierarchyNodeButton(nodeId: ref.targetNodeId, viewModel: viewModel)
                        }
                    }
                }

                if parentRefs.isEmpty && subtypeRefs.isEmpty && componentRefs.isEmpty
                    && propertyRefs.isEmpty && typeDefRefs.isEmpty {
                    ContentUnavailableView(
                        "No Hierarchy",
                        systemImage: "point.3.connected.trianglepath.dotted",
                        description: Text("This node has no supertype, subtypes, components, properties or type definition.")
                    )
                }
            }
            .padding()
        }
    }

    private var nodeClassColor: Color {
        EditableNodeClass.style(forXMLName: node.nodeClass).color
    }

    private func extractNamespace(from nodeId: String) -> Int? {
        NodeSetStandardIds.namespaceIndex(ofNodeId: nodeId)
    }

    private func accessLevelString(_ level: UInt8) -> String {
        var parts: [String] = []
        if level & 0x01 != 0 { parts.append("Read") }
        if level & 0x02 != 0 { parts.append("Write") }
        if level & 0x04 != 0 { parts.append("HistoryRead") }
        if level & 0x08 != 0 { parts.append("HistoryWrite") }
        return parts.isEmpty ? "None" : parts.joined(separator: ", ")
    }

    private func valueRankDescription(_ rank: Int) -> String {
        switch rank {
        case -3: return "ScalarOrOneDimension (-3)"
        case -2: return "Any (-2)"
        case -1: return "Scalar (-1)"
        case 0: return "OneOrMoreDimensions (0)"
        case 1: return "OneDimension (1)"
        default: return "\(rank) dimensions"
        }
    }
}

// Supporting Views

struct AttributeGroupBox<Content: View>: View {
    private let titleText: Text
    let content: Content

    init(title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.titleText = Text(title)
        self.content = content()
    }

    /// For titles built with a runtime count (already localized via String(localized:)).
    init(verbatim title: String, @ViewBuilder content: () -> Content) {
        self.titleText = Text(verbatim: title)
        self.content = content()
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                titleText
                    .font(.headline)
                    .padding(.bottom, 4)
                content
            }
        }
    }
}

struct ClickableAttributeRow: View {
    private let labelText: Text
    let value: String

    init(label: LocalizedStringKey, value: String) {
        self.labelText = Text(label)
        self.value = value
    }

    /// For raw OPC UA attribute identifiers that stay untranslated.
    init(verbatim label: String, value: String) {
        self.labelText = Text(verbatim: label)
        self.value = value
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            labelText
                .foregroundStyle(.secondary)
                .frame(width: 140, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: value)
                .textSelection(.enabled)
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }
}

struct ReferenceGroupBox: View {
    private let titleText: Text
    let references: [NodeSetParser.UAReference]
    let viewModel: NodeSetViewModel

    /// For titles built with a runtime count (already localized via String(localized:)).
    init(verbatim title: String, references: [NodeSetParser.UAReference], viewModel: NodeSetViewModel) {
        self.titleText = Text(verbatim: title)
        self.references = references
        self.viewModel = viewModel
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                titleText
                    .font(.headline)
                    .padding(.bottom, 4)

                ForEach(references) { ref in
                    ClickableReferenceRow(reference: ref, viewModel: viewModel)

                    if ref.id != references.last?.id {
                        Divider()
                    }
                }
            }
        }
    }
}

struct ClickableReferenceRow: View {
    let reference: NodeSetParser.UAReference
    let viewModel: NodeSetViewModel

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: reference.isForward ? "arrow.right.circle.fill" : "arrow.left.circle.fill")
                .foregroundStyle(reference.isForward ? .green : .orange)

            VStack(alignment: .leading, spacing: 2) {
                // Clickable reference type
                Button {
                    viewModel.navigateToNodeId(reference.referenceType)
                } label: {
                    Text(verbatim: viewModel.typeLabel(reference.referenceType))
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(.pink)
                        .help(viewModel.resolveAlias(reference.referenceType))
                }
                .buttonStyle(.plain)

                // Clickable target node
                Button {
                    viewModel.navigateToNodeId(reference.targetNodeId)
                } label: {
                    Text(reference.targetNodeId)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.blue)
                }
                .buttonStyle(.plain)
            }

            Spacer()

            Button {
                viewModel.navigateToNodeId(reference.targetNodeId)
            } label: {
                Image(systemName: "arrow.right")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Go to target node")
            .accessibilityLabel(Text("Go to target node"))
        }
        .padding(.vertical, 4)
    }
}

struct HierarchyNodeButton: View {
    let nodeId: String
    let viewModel: NodeSetViewModel

    var body: some View {
        Button {
            viewModel.navigateToNodeId(nodeId)
        } label: {
            HStack {
                if let node = viewModel.findNode(byId: nodeId) {
                    Image(systemName: nodeClassIcon(node.nodeClass))
                        .foregroundStyle(nodeClassColor(node.nodeClass))
                    Text(node.displayName)
                        .fontWeight(.medium)
                } else {
                    // Standard (ns=0) or other model: not in this file.
                    Image(systemName: "questionmark.circle")
                        .foregroundStyle(.secondary)
                    Text(verbatim: viewModel.typeLabel(viewModel.resolveAlias(nodeId)))
                        .fontWeight(.medium)
                    Text(verbatim: nodeId)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .disabled(viewModel.findNode(byId: viewModel.resolveAlias(nodeId)) == nil)
        .help(viewModel.findNode(byId: viewModel.resolveAlias(nodeId)) == nil
              ? String(localized: "Not part of this NodeSet (standard type or another model)")
              : nodeId)
    }

    private func nodeClassIcon(_ nodeClass: String) -> String {
        EditableNodeClass.style(forXMLName: nodeClass).icon
    }

    private func nodeClassColor(_ nodeClass: String) -> Color {
        EditableNodeClass.style(forXMLName: nodeClass).color
    }
}

struct NodeSetRowView: View {
    let nodeSet: NodeSetParser.ParsedNodeSet

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(nodeSet.sourceFile)
                .fontWeight(.medium)
            // Folder, so equally named files from different places are distinguishable.
            if let folder = nodeSet.sourceURL?.deletingLastPathComponent().lastPathComponent {
                Text(verbatim: folder)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text("\(nodeSet.totalNodeCount) nodes")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if !nodeSet.namespaceUris.isEmpty {
                    Text("•")
                        .foregroundStyle(.secondary)
                    Text("\(nodeSet.namespaceUris.count) ns")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text(nodeSet.parseDate.formatted(date: .abbreviated, time: .shortened))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        // Selection highlight comes from the sidebar List's native selection.
        .padding(.vertical, 4)
    }
}

#Preview {
    NodeSetImportView()
        .environment(MainViewModel())
        .environment(NavigationState())
}
