//
//  NodeSetEditorView.swift
//  OPC_player
//
//  Comprehensive NodeSet Editor for creating and editing OPC UA NodeSet files
//  Supports full NodeSet2.xml creation compatible with SiOME, UAModeler, and other tools
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import UniformTypeIdentifiers

struct NodeSetEditorView: View {
    @Environment(MainViewModel.self) private var mainViewModel
    @Environment(\.undoManager) private var undoManager
    private var viewModel: NodeSetEditorViewModel { mainViewModel.classicNodeSetVM }
    @State private var showNewNodeSetSheet = false
    @State private var showExportSheet = false
    @State private var showImportSheet = false
    @State private var showValidationSheet = false
    @State private var showCppExportSheet = false
    @State private var showNodeWizard = false
    @State private var showStructure = false
    @State private var selectedDetailTab: DetailTab = .properties
    /// NodeSet awaiting confirmation before being closed with unsaved changes.
    @State private var nodeSetPendingClose: EditableNodeSet?
    /// Nodes awaiting delete confirmation.
    @State private var nodesPendingDeletion: [EditableNode] = []
    /// Selected rows of the node list (several for multi-delete).
    @State private var selectedNodeIds: Set<UUID> = []
    @FocusState private var isSearchFocused: Bool

    enum DetailTab: String, CaseIterable {
        case properties = "Properties"
        case references = "References"
        case value = "Value"
        case arguments = "Arguments"

        /// Localized segment label (rawValue stays the English key for tags).
        var label: LocalizedStringKey {
            switch self {
            case .properties: return "Properties"
            case .references: return "References"
            case .value:      return "Value"
            case .arguments:  return "Arguments"
            }
        }

        /// Tabs that apply to a node class.
        static func available(for nodeClass: EditableNodeClass) -> [DetailTab] {
            var tabs: [DetailTab] = [.properties, .references]
            if nodeClass == .variable || nodeClass == .variableType { tabs.append(.value) }
            if nodeClass == .method { tabs.append(.arguments) }
            return tabs
        }

        /// The stored tab if it applies to the node class, else Properties:
        /// a tab of the previous node never shows the wrong editor.
        static func effective(_ stored: DetailTab, for nodeClass: EditableNodeClass) -> DetailTab {
            available(for: nodeClass).contains(stored) ? stored : .properties
        }
    }

    var body: some View {
        NodeSetColumnsLayout {
            editorSidebar
        } nodeList: {
            nodeList
        } detail: {
            nodeDetail
        }
        .navigationTitle("NodeSet Editor")
        .toolbar { toolbarContent }
        .background { shortcuts }
        .sheet(isPresented: $showNewNodeSetSheet) {
            NewNodeSetSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showExportSheet) {
            ExportNodeSetSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showCppExportSheet) {
            if let nodeSet = viewModel.selectedNodeSet {
                CppExportSheet(nodeSet: nodeSet)
            }
        }
        .sheet(isPresented: $showValidationSheet) {
            ValidationResultsSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showNodeWizard) {
            NodeCreationWizard(viewModel: viewModel)
        }
        .fileImporter(
            isPresented: $showImportSheet,
            allowedContentTypes: [.xml],
            allowsMultipleSelection: false
        ) { result in
            handleImport(result)
        }
        .alert("Error", isPresented: Bindable(viewModel).showError) {
            Button("OK") { viewModel.errorMessage = nil }
        } message: {
            Text(viewModel.errorMessage ?? String(localized: "Unknown error"))
        }
        // Edits register on the window's undo manager (Edit menu).
        .onAppear { viewModel.undoManager = undoManager }
        .onChange(of: undoManager) { _, manager in viewModel.undoManager = manager }
        // One undo step and an unsaved-changes refresh per burst of edits.
        .onChange(of: NodeSetChangeTracker.shared.settledRevision) { _, _ in viewModel.noteSettled() }
        .onReceive(NotificationCenter.default.publisher(for: NSControl.textDidEndEditingNotification)) { _ in
            // Posted while the field editor is still resigning: record the
            // step after it has, and regardless of the next first responder
            // (Tab into another field keeps a field editor active).
            Task { @MainActor in viewModel.noteSettled(force: true) }
        }
        .onChange(of: viewModel.selectedNode?.id) { _, id in
            // Keep the list selection in step with selections made elsewhere
            // (wizard, duplicate, validation), without breaking multi-selection.
            if let id {
                if selectedNodeIds != [id] { selectedNodeIds = [id] }
            } else if selectedNodeIds.count <= 1 {
                selectedNodeIds = []
            }
        }
    }

    /// Keyboard-only commands of the editor.
    private var shortcuts: some View {
        HiddenShortcuts {
            Button("Duplicate") {
                if let node = viewModel.selectedNode { viewModel.duplicateNode(node) }
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(viewModel.selectedNode == nil)
            Button("Find in NodeSet") { isSearchFocused = true }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(viewModel.selectedNodeSet == nil)
        }
    }

    // Confirmations

    private var isClosePending: Binding<Bool> {
        Binding(
            get: { nodeSetPendingClose != nil },
            set: { if !$0 { nodeSetPendingClose = nil } }
        )
    }

    private var isDeletionPending: Binding<Bool> {
        Binding(
            get: { !nodesPendingDeletion.isEmpty },
            set: { if !$0 { nodesPendingDeletion = [] } }
        )
    }

    private func requestClose(_ nodeSet: EditableNodeSet) {
        // Per NodeSet: compared with its saved state.
        if viewModel.isDirty(nodeSet) {
            nodeSetPendingClose = nodeSet
        } else {
            viewModel.closeNodeSet(nodeSet)
        }
    }

    // Sidebar

    private var editorSidebar: some View {
        List {
            Section("NodeSets") {
                if viewModel.nodeSets.isEmpty {
                    Text("No NodeSets")
                        .foregroundStyle(.secondary)
                        .italic()
                } else {
                    ForEach(viewModel.nodeSets) { nodeSet in
                        Button {
                            viewModel.selectedNodeSet = nodeSet
                            viewModel.selectedNode = nil
                        } label: {
                            NodeSetSidebarRow(nodeSet: nodeSet,
                                              isSelected: viewModel.selectedNodeSet?.id == nodeSet.id,
                                              isEdited: viewModel.isMarkedDirty(nodeSet))
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Save") {
                                Task { await viewModel.save(nodeSet) }
                            }
                            Button("Save As…") {
                                Task { await viewModel.saveAs(nodeSet) }
                            }
                            Button("Duplicate") {
                                viewModel.duplicateNodeSet(nodeSet)
                            }
                            Button("Export…") {
                                viewModel.selectedNodeSet = nodeSet
                                showExportSheet = true
                            }
                            Divider()
                            Button("Close", role: .destructive) {
                                requestClose(nodeSet)
                            }
                        }
                    }
                }
            }

            if let nodeSet = viewModel.selectedNodeSet {
                Section("Metadata") {
                    NodeSetMetadataEditor(nodeSet: nodeSet, viewModel: viewModel)
                }

                Section("Namespaces (\(nodeSet.namespaceUris.count))") {
                    ForEach(nodeSet.namespaceUris) { ns in
                        NamespaceEditRow(namespace: ns, isModelNamespace: ns.index == nodeSet.modelNamespaceIndex) {
                            viewModel.removeNamespace(at: ns.index)
                        }
                    }

                    Button {
                        viewModel.addNamespace()
                    } label: {
                        Label("Add Namespace", systemImage: "plus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                }

                Section("Statistics") {
                    // One pass over the nodes for all counts.
                    let counts = viewModel.nodeCountsByClass
                    StatisticRow(label: "Total Nodes", value: "\(nodeSet.nodes.count)")
                    StatisticRow(label: "Objects", value: "\(counts[.object, default: 0])")
                    StatisticRow(label: "Variables", value: "\(counts[.variable, default: 0])")
                    StatisticRow(label: "Methods", value: "\(counts[.method, default: 0])")
                    StatisticRow(label: "Types", value: "\(counts[.objectType, default: 0] + counts[.variableType, default: 0])")
                }
            }
        }
        .listStyle(.sidebar)
        .confirmationDialog(
            "Close NodeSet?",
            isPresented: isClosePending,
            titleVisibility: .visible,
            presenting: nodeSetPendingClose
        ) { nodeSet in
            Button("Save and Close") {
                Task {
                    // The editor stays usable while the file is written, so
                    // edits made meanwhile are asked about instead of lost.
                    if await viewModel.save(nodeSet) { requestClose(nodeSet) }
                }
            }
            Button("Discard Changes and Close", role: .destructive) {
                viewModel.closeNodeSet(nodeSet)
            }
            Button("Cancel", role: .cancel) {}
        } message: { nodeSet in
            Text("“\(nodeSet.name)” has unsaved changes that will be lost if you close it.")
        }
    }

    // Node List

    private var nodeList: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search nodes…", text: Bindable(viewModel).searchText)
                    .textFieldStyle(.plain)
                    .focused($isSearchFocused)

                // Title hidden (kept for VoiceOver) so the popup is not clipped.
                Picker("Class", selection: Bindable(viewModel).filterNodeClass) {
                    Text("All").tag(Optional<EditableNodeClass>.none)
                    ForEach(EditableNodeClass.allCases) { cls in
                        Label(cls.rawValue, systemImage: cls.iconName)
                            .tag(Optional<EditableNodeClass>.some(cls))
                    }
                }
                .labelsHidden()
                .frame(minWidth: 80, maxWidth: 160)
            }
            .padding(8)
            .background(Color.secondary.opacity(0.05))

            Divider()

            // Node add buttons
            HStack(spacing: DesignTokens.Spacing.sm) {
                // Wizard button
                Button {
                    showNodeWizard = true
                } label: {
                    Label("Create with Wizard", systemImage: "wand.and.stars")
                        .font(.caption)
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.selectedNodeSet == nil)

                Divider()
                    .frame(height: 20)

                // Quick create buttons
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(EditableNodeClass.allCases) { nodeClass in
                            Button {
                                viewModel.createNode(ofClass: nodeClass)
                            } label: {
                                Label(nodeClass.rawValue, systemImage: nodeClass.iconName)
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .tint(nodeClass.color)
                        }
                    }
                }
                .disabled(viewModel.selectedNodeSet == nil)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.03))

            Divider()

            // Node list
            if viewModel.selectedNodeSet != nil {
                // Read once per render (filtering is O(n)).
                let nodes = viewModel.filteredNodes
                if nodes.isEmpty {
                    ContentUnavailableView(
                        "No Nodes",
                        systemImage: "cube.transparent",
                        description: Text("Create nodes using the buttons above")
                    )
                } else {
                    List(selection: listSelection(nodes)) {
                        ForEach(nodes) { node in
                            EditableNodeRow(node: node, viewModel: viewModel)
                                .tag(node.id)
                        }
                    }
                    .listStyle(.plain)
                    .contextMenu(forSelectionType: UUID.self) { ids in
                        let targets = nodes.filter { ids.contains($0.id) }
                        if targets.count == 1, let node = targets.first {
                            Button("Duplicate") {
                                viewModel.duplicateNode(node)
                            }
                        }
                        if !targets.isEmpty {
                            Divider()
                            Button("Delete…", role: .destructive) {
                                nodesPendingDeletion = targets
                            }
                        }
                    }
                    .onDeleteCommand {
                        // Resolve now: the list may change before confirmation.
                        nodesPendingDeletion = nodes.filter { selectedNodeIds.contains($0.id) }
                    }
                    .confirmationDialog(
                        nodesPendingDeletion.count > 1 ? Text("Delete Nodes?") : Text("Delete Node?"),
                        isPresented: isDeletionPending,
                        titleVisibility: .visible
                    ) {
                        Button("Delete", role: .destructive) {
                            let nodes = nodesPendingDeletion
                            nodesPendingDeletion = []
                            viewModel.deleteNodes(nodes)
                            selectedNodeIds = []
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        let dependents = viewModel.dependentNodes(of: nodesPendingDeletion).count
                        if nodesPendingDeletion.count == 1, let node = nodesPendingDeletion.first {
                            if dependents > 0 {
                                Text("“\(node.displayName)” and \(dependents) child nodes will be removed from the NodeSet. References to them are removed too. You can undo this.")
                            } else {
                                Text("“\(node.displayName)” will be removed from the NodeSet. References to it are removed too. You can undo this.")
                            }
                        } else {
                            Text("\(nodesPendingDeletion.count + dependents) nodes will be removed from the NodeSet. References to them are removed too. You can undo this.")
                        }
                    }
                }
            } else {
                ContentUnavailableView(
                    "No NodeSet Selected",
                    systemImage: "doc.text",
                    description: Text("Create or import a NodeSet to start editing")
                )
            }
        }
    }

    /// Multi-selection; exactly one selected row opens the node's detail.
    private func listSelection(_ nodes: [EditableNode]) -> Binding<Set<UUID>> {
        Binding(
            get: { selectedNodeIds },
            set: { ids in
                selectedNodeIds = ids
                let node = ids.count == 1 ? nodes.first { ids.contains($0.id) } : nil
                if viewModel.selectedNode?.id != node?.id { viewModel.selectedNode = node }
            }
        )
    }

    // Node Detail

    private var nodeDetail: some View {
        Group {
            if showStructure, let nodeSet = viewModel.selectedNodeSet {
                NodeSetStructureView(nodeSet: nodeSet) { showStructure = false }
            } else if let node = viewModel.selectedNode {
                let tab = DetailTab.effective(selectedDetailTab, for: node.nodeClass)
                VStack(spacing: 0) {
                    // Node header
                    nodeDetailHeader(node)

                    Divider()

                    // Tab bar. Hidden title gives VoiceOver a name without changing layout.
                    Picker("View", selection: Binding(get: { tab }, set: { selectedDetailTab = $0 })) {
                        ForEach(DetailTab.available(for: node.nodeClass), id: \.self) { tab in
                            Text(tab.label).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding()

                    // Tab content
                    ScrollView {
                        switch tab {
                        case .properties:
                            NodePropertiesEditor(node: node, viewModel: viewModel)
                        case .references:
                            NodeReferencesEditor(node: node, viewModel: viewModel)
                        case .value:
                            NodeValueEditor(node: node)
                        case .arguments:
                            MethodArgumentsEditor(node: node, viewModel: viewModel)
                        }
                    }
                }
                // Fresh field drafts per node.
                .id(node.id)
            } else if selectedNodeIds.count > 1 {
                ContentUnavailableView {
                    Label("\(selectedNodeIds.count) Nodes Selected", systemImage: "square.stack.3d.up")
                } actions: {
                    Button("Delete…", role: .destructive) {
                        nodesPendingDeletion = viewModel.filteredNodes.filter { selectedNodeIds.contains($0.id) }
                    }
                }
            } else {
                ContentUnavailableView(
                    "Select a Node",
                    systemImage: "cube",
                    description: Text("Select a node to edit its properties")
                )
            }
        }
    }

    private func nodeDetailHeader(_ node: EditableNode) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: node.nodeClass.iconName)
                    .foregroundStyle(node.nodeClass.color)
                    .font(.title2)

                VStack(alignment: .leading) {
                    // The BrowseName follows while it is derived from the DisplayName.
                    TextField("Display Name", text: Binding(
                        get: { node.displayName },
                        set: { node.rename(displayName: $0) }
                    ))
                    .font(.title2)
                    .textFieldStyle(.plain)

                    Text(node.nodeClass.rawValue)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let nodeSet = viewModel.selectedNodeSet, viewModel.isMarkedDirty(nodeSet) {
                    Text("Modified")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.orange.opacity(0.15))
                        .clipShape(Capsule())
                        .help("The NodeSet has unsaved changes")
                }
            }

            HStack {
                Text("Node ID:")
                    .foregroundStyle(.secondary)
                NodeIdField(nodeId: node.nodeId) { viewModel.renameNodeId(of: node, to: $0) }
            }
        }
        .padding()
        .liquidGlassBackground(.card, in: Rectangle())
    }

    // Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                showNewNodeSetSheet = true
            } label: {
                Label("New NodeSet", systemImage: "doc.badge.plus")
            }

            Button {
                showImportSheet = true
            } label: {
                Label("Import", systemImage: "square.and.arrow.down")
            }

            if let nodeSet = viewModel.selectedNodeSet {
                Button {
                    Task { await viewModel.save(nodeSet) }
                } label: {
                    Label("Save", systemImage: "square.and.arrow.down.on.square")
                }
                .keyboardShortcut("s", modifiers: .command)
                .help("Save the NodeSet (⌘S); the first time asks for the file")

                // Native toggle button: system on-state instead of a custom background.
                Toggle(isOn: $showStructure) {
                    Label("Structure", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                }
                .toggleStyle(.button)
                .help("Toggle the NodeSet structure diagram in the detail area")

                Button {
                    _ = viewModel.validate()
                    showValidationSheet = true
                } label: {
                    Label("Validate", systemImage: "checkmark.shield")
                }

                Menu {
                    Button {
                        showExportSheet = true
                    } label: {
                        Label("Export NodeSet XML…", systemImage: "doc.text")
                    }

                    Button {
                        showCppExportSheet = true
                    } label: {
                        Label("Generate C++ Code…", systemImage: "chevron.left.forwardslash.chevron.right")
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
            }

            if viewModel.isLoading {
                ProgressView()
                    .controlSize(.small)
            }
        }
    }

    // Helpers

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            if let url = urls.first {
                Task {
                    await viewModel.importNodeSet(from: url)
                }
            }
        case .failure(let error):
            viewModel.errorMessage = error.localizedDescription
            viewModel.showError = true
        }
    }
}

// Supporting Views

struct NodeSetSidebarRow: View {
    let nodeSet: EditableNodeSet
    let isSelected: Bool
    var isEdited = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(nodeSet.name)
                    .fontWeight(.medium)
                if isEdited {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 6, height: 6)
                        .help("Unsaved changes")
                        .accessibilityLabel(Text("Unsaved changes"))
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }

            Text("\(nodeSet.nodes.count) nodes")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("v\(nodeSet.version)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }
}

struct NodeSetMetadataEditor: View {
    @Bindable var nodeSet: EditableNodeSet
    var viewModel: NodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledTextField(label: "Name", text: $nodeSet.name)
            LabeledTextField(label: "Namespace URI", text: $nodeSet.namespaceUri)
            LabeledTextField(label: "Version", text: $nodeSet.version)
        }
    }
}

struct LabeledTextField: View {
    let label: LocalizedStringKey
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(label, text: $text)
                .textFieldStyle(.roundedBorder)
                .font(.caption)
        }
    }
}

struct StatisticRow: View {
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .fontWeight(.medium)
        }
        .font(.caption)
    }
}

/// Editable namespace row: the index is auto-assigned (read-only), the URI is
/// editable, and the row can be removed.
struct NamespaceEditRow: View {
    @Bindable var namespace: EditableNamespace
    /// The model's own namespace (its URI is the model URI); not removable.
    var isModelNamespace = false
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("ns=\(namespace.index)")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.blue)
                .frame(width: 44, alignment: .leading)

            TextField("Namespace URI", text: $namespace.uri, prompt: Text(verbatim: "http://example.org/namespace/"))
                .textFieldStyle(.roundedBorder)
                .font(.caption)
                .labelsHidden()

            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            // ns=0 is the standard OPC UA namespace, the model namespace holds
            // the model itself; neither can be removed.
            .disabled(namespace.index == 0 || isModelNamespace)
            .help(namespace.index == 0
                  ? "The standard namespace (ns=0) cannot be removed"
                  : isModelNamespace ? "The model's own namespace cannot be removed" : "Remove namespace")
            .accessibilityLabel(Text("Remove namespace"))
        }
    }
}

struct EditableNodeRow: View {
    @Bindable var node: EditableNode
    var viewModel: NodeSetEditorViewModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: node.nodeClass.iconName)
                .foregroundStyle(node.nodeClass.color)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(node.displayName)
                    .fontWeight(.medium)
                    .lineLimit(1)

                Text(node.nodeId)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if !node.references.isEmpty {
                Text("\(node.references.count)")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.1))
                    .clipShape(Capsule())
            }
        }
        .padding(.vertical, 4)
    }
}

struct NodePropertiesEditor: View {
    @Bindable var node: EditableNode
    var viewModel: NodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox("Basic Properties") {
                VStack(alignment: .leading, spacing: 12) {
                    PropertyRow(label: "Node ID") {
                        NodeIdField(nodeId: node.nodeId) { viewModel.renameNodeId(of: node, to: $0) }
                    }

                    PropertyRow(label: "Browse Name") {
                        TextField("Browse Name", text: $node.browseName)
                            .textFieldStyle(.roundedBorder)
                    }

                    PropertyRow(label: "Display Name") {
                        DisplayNameField(node: node)
                    }

                    PropertyRow(label: "Description") {
                        TextField("Description", text: $node.nodeDescription, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(2...4)
                    }

                    PropertyRow(label: "Parent Node ID") {
                        TextField("Parent Node ID", text: $node.parentNodeId)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                    }
                }
            }

            if node.nodeClass == .variable || node.nodeClass == .variableType {
                GroupBox("Variable Properties") {
                    VStack(alignment: .leading, spacing: 12) {
                        PropertyRow(label: "Data Type") {
                            DataTypeSelector(selection: $node.dataType)
                        }

                        PropertyRow(label: "Value Rank") {
                            Picker("Value Rank", selection: $node.valueRank) {
                                Text("Scalar (-1)").tag(-1)
                                Text("Any (-2)").tag(-2)
                                Text("ScalarOrOneDimension (-3)").tag(-3)
                                Text("OneDimension (1)").tag(1)
                                Text("TwoDimensions (2)").tag(2)
                            }
                            .labelsHidden()
                        }

                        if node.nodeClass == .variable && node.valueRank <= -2 {
                            // Any / ScalarOrOneDimension: the value's shape is explicit,
                            // a comma inside a scalar string must not turn it into an array.
                            PropertyRow(label: "Value Shape") {
                                Toggle("Value is an array", isOn: $node.valueIsArray)
                            }
                        }

                        if node.valueRank >= 1 {
                            PropertyRow(label: "Array Dimensions") {
                                TextField(text: $node.arrayDimensions, prompt: Text("e.g. 3 or 3,4")) {
                                    Text("Array Dimensions")
                                }
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .labelsHidden()
                            }
                        }

                        if node.nodeClass == .variable {
                            PropertyRow(label: "Access Level") {
                                // Wraps into as many columns as the detail width allows.
                                // UserAccessLevel follows (EditableNode.setAccessBit).
                                AccessBitGrid {
                                    NodeAccessBitToggle(node: node, label: "Read", bit: 0x01)
                                    NodeAccessBitToggle(node: node, label: "Write", bit: 0x02)
                                    NodeAccessBitToggle(node: node, label: "HistoryRead", bit: 0x04)
                                    NodeAccessBitToggle(node: node, label: "HistoryWrite", bit: 0x08)
                                    NodeAccessBitToggle(node: node, label: "SemanticChange", bit: 0x10)
                                    NodeAccessBitToggle(node: node, label: "StatusWrite", bit: 0x20)
                                    NodeAccessBitToggle(node: node, label: "TimestampWrite", bit: 0x40)
                                }
                            }

                            // Localized like the other rows of this form, so a
                            // German form does not mix in English labels.
                            PropertyRow(label: "Write Mask") {
                                TextField(value: $node.writeMask, format: .number, prompt: Text(verbatim: "0")) {
                                    Text("Write Mask")
                                }
                                .textFieldStyle(.roundedBorder)
                                .labelsHidden()
                                .frame(maxWidth: 120)
                            }

                            PropertyRow(label: "Historizing") {
                                Toggle("Historizing", isOn: $node.historizing)
                                    .labelsHidden()
                            }

                            PropertyRow(label: "Min. Sampling Interval") {
                                TextField(value: $node.minimumSamplingInterval, format: .number, prompt: Text(verbatim: "0")) {
                                    Text("Min. Sampling Interval")
                                }
                                .textFieldStyle(.roundedBorder)
                                .labelsHidden()
                                .frame(maxWidth: 120)
                            }
                        }
                    }
                }
            }

            if node.nodeClass == .object || node.nodeClass == .view {
                GroupBox("Event Notifier") {
                    AccessBitGrid {
                        AccessBitToggle(label: "SubscribeToEvents", bit: 0x01, mask: $node.eventNotifier)
                        AccessBitToggle(label: "HistoryRead", bit: 0x04, mask: $node.eventNotifier)
                        AccessBitToggle(label: "HistoryWrite", bit: 0x08, mask: $node.eventNotifier)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if node.nodeClass == .objectType || node.nodeClass == .variableType ||
                node.nodeClass == .referenceType || node.nodeClass == .dataType {
                GroupBox("Type Properties") {
                    VStack(alignment: .leading, spacing: 12) {
                        PropertyRow(label: "Is Abstract") {
                            Toggle("Is Abstract", isOn: $node.isAbstract)
                                .labelsHidden()
                        }

                        if node.nodeClass == .referenceType {
                            PropertyRow(label: "Symmetric") {
                                Toggle("Symmetric", isOn: $node.symmetric)
                                    .labelsHidden()
                            }

                            PropertyRow(label: "Inverse Name") {
                                TextField("Inverse Name", text: $node.inverseName)
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                    }
                }
            }
        }
        .padding()
    }
}

struct PropertyRow<Content: View>: View {
    private let labelText: Text
    private let content: Content

    init(label: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.labelText = Text(label)
        self.content = content()
    }

    /// For raw OPC UA attribute names that stay untranslated.
    init(verbatim label: String, @ViewBuilder content: () -> Content) {
        self.labelText = Text(verbatim: label)
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .top) {
            labelText
                .foregroundStyle(.secondary)
                .frame(width: 120, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            content
        }
    }
}

/// Adaptive grid for AccessLevel / EventNotifier bit toggles, so they wrap
/// instead of overflowing narrow detail columns.
struct AccessBitGrid<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 140), alignment: .leading)],
            alignment: .leading,
            spacing: 4
        ) {
            content
        }
    }
}

/// DataType entry: free text (alias or NodeId) plus a quick-pick menu of the
/// builtin types. Free text lets users reference project-defined / companion-
/// spec DataTypes (e.g. `ns=2;i=3001` or a custom Structure/Enum name), which a
/// builtin-only Picker cannot express.
struct DataTypeSelector: View {
    @Binding var selection: String
    /// Project / specification DataTypes (stored as NodeId).
    var custom: [(nodeId: String, label: String)] = []

    var body: some View {
        HStack(spacing: 6) {
            TextField("Data Type", text: $selection)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
            Menu {
                ForEach(OPCUADataTypes.basicTypes, id: \.self) { type in
                    Button(type) { selection = type }
                }
                if !custom.isEmpty {
                    Divider()
                    ForEach(custom, id: \.nodeId) { entry in
                        Button(entry.label) { selection = entry.nodeId }
                    }
                }
            } label: {
                Image(systemName: "chevron.down.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Pick a builtin type")
            .accessibilityLabel(Text("Pick a builtin type"))
        }
    }
}

/// ReferenceType entry: free text (name or NodeId) plus a quick-pick menu of the
/// standard reference types, so users can reference project-defined / custom
/// ReferenceTypes that a closed Picker cannot express.
struct ReferenceTypeSelector: View {
    @Binding var selection: String
    /// Project / specification ReferenceTypes (stored as NodeId, so the
    /// export never needs an alias for them).
    var custom: [(nodeId: String, label: String)] = []

    var body: some View {
        HStack(spacing: 6) {
            TextField("Reference Type", text: $selection)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
            Menu {
                ForEach(OPCUADataTypes.referenceTypes, id: \.self) { type in
                    Button(type) { selection = type }
                }
                if !custom.isEmpty {
                    Divider()
                    ForEach(custom, id: \.nodeId) { entry in
                        Button(entry.label) { selection = entry.nodeId }
                    }
                }
            } label: {
                Image(systemName: "chevron.down.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Pick a standard reference type")
            .accessibilityLabel(Text("Pick a standard reference type"))
        }
    }
}

/// A single AccessLevel/EventNotifier bit as a toggle that flips one bit in a
/// UInt8 mask.
struct AccessBitToggle: View {
    let label: String
    let bit: UInt8
    @Binding var mask: UInt8

    var body: some View {
        Toggle(label, isOn: Binding(
            get: { mask & bit != 0 },
            set: { mask = $0 ? mask | bit : mask & ~bit }
        ))
    }
}

struct NodeReferencesEditor: View {
    @Bindable var node: EditableNode
    var viewModel: NodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("References (\(node.references.count))")
                    .font(.headline)

                Spacer()

                Button {
                    viewModel.addReference(to: node)
                } label: {
                    Label("Add Reference", systemImage: "plus.circle")
                }
            }

            if node.references.isEmpty {
                ContentUnavailableView(
                    "No References",
                    systemImage: "arrow.triangle.branch",
                    description: Text("Add references to connect this node")
                )
            } else {
                ForEach(node.references) { reference in
                    ReferenceEditorRow(reference: reference, node: node, viewModel: viewModel)
                }
            }

            ReferencedBySection(node: node, viewModel: viewModel)
        }
        .padding()
    }
}

/// Places in the NodeSet that refer to the node; a click selects the source.
struct ReferencedBySection: View {
    var node: EditableNode
    var viewModel: NodeSetEditorViewModel

    var body: some View {
        let usages = viewModel.usages(of: node)
        GroupBox {
            if usages.isEmpty {
                Text("No other node refers to this node.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(usages) { usage in
                        Button {
                            viewModel.selectNode(withId: usage.sourceNodeId)
                        } label: {
                            HStack {
                                Text(verbatim: usage.sourceName)
                                Text(verbatim: usage.detail.isEmpty ? usage.kind.rawValue : usage.detail)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(verbatim: usage.sourceNodeId)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .disabled(usage.sourceNodeId.isEmpty)
                    }
                }
            }
        } label: {
            Text("Referenced By (\(usages.count))")
        }
    }
}

struct ReferenceEditorRow: View {
    @Bindable var reference: EditableReference
    var node: EditableNode
    var viewModel: NodeSetEditorViewModel
    @State private var confirmDelete = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: reference.isForward ? "arrow.right.circle.fill" : "arrow.left.circle.fill")
                        .foregroundStyle(reference.isForward ? .green : .orange)
                        .accessibilityHidden(true)

                    // Flexible width so the row fits narrow detail columns.
                    ReferenceTypeSelector(selection: $reference.referenceType)
                        .frame(minWidth: 140, maxWidth: 240)

                    Toggle("Forward", isOn: $reference.isForward)

                    Spacer(minLength: 0)

                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Delete reference")
                    .accessibilityLabel(Text("Delete reference"))
                    .confirmationDialog("Delete Reference?", isPresented: $confirmDelete, titleVisibility: .visible) {
                        Button("Delete", role: .destructive) {
                            viewModel.deleteReference(reference, from: node)
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("You can undo this.")
                    }
                }

                HStack {
                    Text("Target:")
                        .foregroundStyle(.secondary)
                    TextField("Target Node ID", text: $reference.targetNodeId)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
            }
        }
    }
}

struct NodeValueEditor: View {
    @Bindable var node: EditableNode

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox("Initial Value") {
                VStack(alignment: .leading, spacing: 12) {
                    PropertyRow(label: "Data Type") {
                        Text(node.dataType.isEmpty ? String(localized: "Not set") : node.dataType)
                            .foregroundStyle(node.dataType.isEmpty ? .secondary : .primary)
                    }

                    PropertyRow(label: "Value") {
                        TextField("Value", text: $node.value, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(1...5)
                    }

                    if node.valueRank >= 0 {
                        Text("For arrays, separate values with commas")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding()
    }
}

struct MethodArgumentsEditor: View {
    @Bindable var node: EditableNode
    var viewModel: NodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Input Arguments
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Input Arguments (\(node.inputArguments.count))")
                            .font(.headline)
                        Spacer()
                        Button {
                            viewModel.addArgument(to: node, output: false)
                        } label: {
                            Label("Add", systemImage: "plus.circle")
                        }
                    }

                    ForEach(Array(node.inputArguments.enumerated()), id: \.element.id) { index, argument in
                        ArgumentEditorRow(argument: argument, arguments: $node.inputArguments, index: index)
                    }
                }
            }

            // Output Arguments
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Output Arguments (\(node.outputArguments.count))")
                            .font(.headline)
                        Spacer()
                        Button {
                            viewModel.addArgument(to: node, output: true)
                        } label: {
                            Label("Add", systemImage: "plus.circle")
                        }
                    }

                    ForEach(Array(node.outputArguments.enumerated()), id: \.element.id) { index, argument in
                        ArgumentEditorRow(argument: argument, arguments: $node.outputArguments, index: index)
                    }
                }
            }
        }
        .padding()
    }
}

struct ArgumentEditorRow: View {
    @Bindable var argument: EditableArgument
    @Binding var arguments: [EditableArgument]
    let index: Int

    var body: some View {
        // Two flexible lines instead of one fixed-width row, so arguments
        // stay editable at the 380 pt minimum detail width.
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Name", text: $argument.name)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 100)

                Picker("Rank", selection: $argument.valueRank) {
                    Text("Scalar").tag(-1)
                    Text("Array").tag(1)
                }
                .labelsHidden()
                .fixedSize()

                Button(role: .destructive) {
                    // Remove by identity; the captured index can be stale.
                    arguments.removeAll { $0.id == argument.id }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Delete argument")
                .accessibilityLabel(Text("Delete argument"))
            }

            HStack(spacing: 8) {
                DataTypeSelector(selection: $argument.dataType)
                    .frame(minWidth: 120)

                TextField("Description", text: $argument.description)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 100)
            }
        }
        .padding(.vertical, 4)
    }
}

// New NodeSet Sheet

struct NewNodeSetSheet: View {
    var viewModel: NodeSetEditorViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var name = "NewNodeSet"
    @State private var namespaceUri = "http://example.org/UA/MyNodeSet/"
    @State private var version = "1.0.0"

    var body: some View {
        VStack(spacing: 20) {
            Text("Create New NodeSet")
                .font(.title2)
                .fontWeight(.bold)

            Form {
                TextField("Name", text: $name)
                TextField("Namespace URI", text: $namespaceUri)
                TextField("Version", text: $version)
            }
            .formStyle(.grouped)
            .frame(width: 400)

            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Create") {
                    viewModel.createNodeSet(name: name, namespaceUri: namespaceUri, version: version)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || namespaceUri.isEmpty)
            }
        }
        .padding()
        .frame(minWidth: 450, minHeight: 300)
    }
}

// Export NodeSet Sheet

struct ExportNodeSetSheet: View {
    var viewModel: NodeSetEditorViewModel
    @Environment(\.dismiss) private var dismiss

    /// The options of the last export. ⌘S keeps its own document options
    /// and only takes the formatting from here.
    @State private var configuration = NodeSetExportConfiguration.stored
    @State private var exportResult: NodeSetExportResult?
    /// State of the set the last export was made from. It becomes the saved
    /// state only when that export left nothing out (see `isLossless`), so a
    /// reduced export never stands in for the document.
    @State private var exportedState: (nodeSet: EditableNodeSet, state: NodeSetSnapshot, lossless: Bool)?
    @State private var showFileSaver = false
    @State private var exportTask: Task<Void, Never>?
    @State private var confirmErrors = false
    /// Built only when the user exports, not on every render.
    @State private var exportDocument: NodeSetDocument?

    private var isExporting: Bool { exportTask != nil }

    var body: some View {
        VStack(spacing: 16) {
            Text("Export NodeSet")
                .font(.title2)
                .fontWeight(.bold)

            if viewModel.selectedNodeSet != nil {
                Form {
                    Section("Export Options") {
                        Toggle("Include XML Declaration", isOn: $configuration.includeXmlDeclaration)
                        Toggle("Include Schema Location", isOn: $configuration.includeSchemaLocation)
                        Toggle("Include Documentation", isOn: $configuration.includeDocumentation)
                        Toggle("Include Values", isOn: $configuration.includeValues)
                        Toggle("Include Write Masks", isOn: $configuration.includeWriteMasks)
                        Toggle("Pretty Print", isOn: $configuration.prettyPrint)
                    }
                }
                .formStyle(.grouped)
                .frame(width: 400)

                if let result = exportResult {
                    GroupBox("Export Statistics") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Nodes: \(result.statistics.totalNodes)")
                            Text("References: \(result.statistics.totalReferences)")
                            Text("File Size: \(ByteCountFormatter.string(fromByteCount: Int64(result.statistics.fileSize), countStyle: .file))")
                        }
                        .font(.caption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    let issues = result.warnings.filter { $0.severity != .info }
                    if !issues.isEmpty {
                        List(issues) { issue in
                            ExportIssueRow(issue: issue)
                                .contentShape(Rectangle())
                                .onTapGesture { showNode(issue.nodeId) }
                        }
                        .frame(minHeight: 120)
                    }
                }

                HStack {
                    Button("Cancel") {
                        exportTask?.cancel()
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)

                    Spacer()

                    if isExporting {
                        ProgressView().controlSize(.small)
                    }

                    Button("Check") {
                        runExport(thenSave: false)
                    }
                    .disabled(isExporting)

                    Button("Export…") {
                        runExport(thenSave: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isExporting)
                }
            }
        }
        .padding()
        .frame(minWidth: 500, minHeight: 450)
        .onDisappear { exportTask?.cancel() }
        .onChange(of: configuration) { _, newValue in NodeSetExportConfiguration.stored = newValue }
        .confirmationDialog("The NodeSet has errors", isPresented: $confirmErrors, titleVisibility: .visible) {
            Button("Export Anyway", role: .destructive) { presentSaver() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Tools such as the open62541 nodeset compiler will probably reject this file. See the list for details.")
        }
        .fileExporter(
            isPresented: $showFileSaver,
            document: exportDocument,
            contentType: .xml,
            defaultFilename: "\(viewModel.selectedNodeSet?.name ?? "NodeSet").xml"
        ) { result in
            exportDocument = nil
            switch result {
            case .success(let url):
                if let exported = exportedState, exported.lossless {
                    viewModel.markSaved(exported.nodeSet, state: exported.state, url: url)
                }
                // Delay dismiss to allow ViewBridge cleanup
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(100))
                    dismiss()
                }
            case .failure(let error):
                viewModel.errorMessage = error.localizedDescription
                viewModel.showError = true
            }
        }
    }

    /// Export off the main actor (validation included); errors need a confirmation.
    private func runExport(thenSave: Bool) {
        exportTask?.cancel()
        let configuration = configuration
        if let nodeSet = viewModel.selectedNodeSet {
            exportedState = (nodeSet, nodeSet.contentSignature(), configuration.isLossless)
        }
        exportTask = Task { @MainActor in
            defer { exportTask = nil }
            do {
                guard let result = try await viewModel.exportInBackground(configuration: configuration) else { return }
                exportResult = result
                guard thenSave else { return }
                if result.hasErrors {
                    confirmErrors = true
                } else {
                    presentSaver()
                }
            } catch is CancellationError {
                return
            } catch {
                viewModel.errorMessage = error.localizedDescription
                viewModel.showError = true
            }
        }
    }

    private func presentSaver() {
        guard let xml = exportResult?.xml else { return }
        exportDocument = NodeSetDocument(xmlData: xml.data(using: .utf8))
        showFileSaver = true
    }

    private func showNode(_ nodeId: String?) {
        if viewModel.selectNode(withId: nodeId) { dismiss() }
    }
}

// C++ Export Sheet

/// C++ generation for a NodeSet (the classic editor's set or a snapshot of
/// the Professional project, taken when the sheet was opened).
struct CppExportSheet: View {
    let nodeSet: EditableNodeSet
    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage: String?

    @State private var configuration = CppCodeGeneratorConfiguration.default
    @State private var generationResult: CppCodeGeneratorResult?
    @State private var showFolderPicker = false
    @State private var selectedPreview: String = "header"
    @State private var generationTask: Task<Void, Never>?

    private var isGenerating: Bool { generationTask != nil }

    var body: some View {
        VStack(spacing: 16) {
            Text("Generate C++ Code")
                .font(.title2)
                .fontWeight(.bold)

            Text("Code for “\(nodeSet.name)” as of opening this window.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Group {
                HSplitView {
                    // Options
                    Form {
                        Section {
                            LabeledContent("Stack", value: CppCodeGeneratorConfiguration.targetDescription)
                        } header: {
                            Text("Target Stack")
                        } footer: {
                            Text("Generates a CMake project for the open62541 server SDK.")
                        }

                        Section("C++ Standard") {
                            Picker("Standard", selection: $configuration.cppStandard) {
                                ForEach(CppCodeGeneratorConfiguration.CppStandard.allCases, id: \.self) { std in
                                    Text(std.rawValue).tag(std)
                                }
                            }
                            .pickerStyle(.segmented)
                        }

                        Section("Options") {
                            Toggle("Wrap in Namespace", isOn: $configuration.wrapInNamespace)
                            if configuration.wrapInNamespace {
                                TextField("Namespace", text: $configuration.namespaceName)
                            }
                            Toggle("Generate CMakeLists.txt", isOn: $configuration.generateCMakeLists)
                            Toggle("Generate Method Callbacks", isOn: $configuration.generateMethodCallbacks)
                            Toggle("Generate Type Definitions", isOn: $configuration.generateTypeDefinitions)
                            Toggle("Include Documentation", isOn: $configuration.includeDocumentation)
                        }
                    }
                    .formStyle(.grouped)
                    .frame(minWidth: 280, idealWidth: 320)

                    // Preview
                    VStack(alignment: .leading, spacing: 8) {
                        if let result = generationResult {
                            Picker("Preview", selection: $selectedPreview) {
                                Text("Header").tag("header")
                                Text("Source").tag("source")
                                // Follows the generated result, not the current options.
                                if result.cmakeFile != nil {
                                    Text("CMake").tag("cmake")
                                }
                            }
                            .pickerStyle(.segmented)

                            let preview = CppPreviewText(previewContent(for: selectedPreview, result: result))
                            ScrollView {
                                Text(preview.text)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .background(.quaternary.opacity(0.5))
                            .border(Color.secondary.opacity(0.2))

                            if preview.isTruncated {
                                Label("Preview shortened. The export writes the complete file.", systemImage: "scissors")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            ForEach(result.warnings, id: \.self) { warning in
                                Label(warning, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }

                            HStack {
                                Text("Lines: \(result.statistics.linesOfCode)")
                                Text("Methods: \(result.statistics.totalMethods)")
                                Text("Types: \(result.statistics.totalTypes)")
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        } else {
                            ContentUnavailableView(
                                "Preview",
                                systemImage: "doc.text",
                                description: Text("Click Generate to preview code")
                            )
                        }
                    }
                    .frame(minWidth: 400)
                }
                .frame(minHeight: 360, idealHeight: 400, maxHeight: .infinity)

                HStack {
                    Button("Cancel") {
                        generationTask?.cancel()
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)

                    Spacer()

                    Button {
                        generate()
                    } label: {
                        if isGenerating {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Generating…")
                            }
                        } else {
                            Text("Generate")
                        }
                    }
                    .disabled(isGenerating)

                    Button("Export to Folder…") {
                        showFolderPicker = true
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(generationResult == nil || isGenerating)
                }
            }
        }
        .padding()
        // Min width covers both split panes (280 + 400) plus padding (32).
        .frame(minWidth: 720, idealWidth: 900, minHeight: 520, idealHeight: 600)
        .onDisappear { generationTask?.cancel() }
        // Export writes the generated result, so a result made with other
        // options must be generated again before it can be exported.
        .onChange(of: configuration) {
            generationTask?.cancel()
            generationResult = nil
        }
        .alert("Error", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                // Delay export to allow ViewBridge cleanup
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(100))
                    exportToFolder(url)
                }
            }
        }
    }

    /// Generate off the main actor from a snapshot; cancelled with the sheet.
    private func generate() {
        guard !isGenerating else { return }
        let configuration = configuration
        generationTask = Task { @MainActor in
            defer { generationTask = nil }
            do {
                let result = try await nodeSet.generateCppCodeInBackground(configuration: configuration)
                // Options changed while generating: the result is outdated.
                guard !Task.isCancelled else { return }
                generationResult = result
                // Generated without CMakeLists.txt: the CMake tab is gone, so
                // the preview shows the header instead of nothing.
                if result.cmakeFile == nil, selectedPreview == "cmake" { selectedPreview = "header" }
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func previewContent(for selection: String, result: CppCodeGeneratorResult) -> String {
        switch selection {
        case "header": return result.headerFile.content
        case "source": return result.sourceFile.content
        case "cmake": return result.cmakeFile?.content ?? ""
        default: return ""
        }
    }

    /// Writes the bundle; edited method, main and CMake files are kept (see CppBundleWriter).
    private func exportToFolder(_ folderURL: URL) {
        guard let result = generationResult else { return }
        do {
            let report = try CppBundleWriter.write(result, to: folderURL)
            let summary = CppBundleWriter.summary(report, folderName: folderURL.lastPathComponent)
            if report.keptUserFiles.isEmpty {
                ToastManager.postSuccess(String(localized: "C++ Bundle Generated"), message: summary)
            } else {
                ToastManager.postWarning(String(localized: "C++ Bundle Generated"), message: summary)
            }
            // Delay dismiss to allow ViewBridge cleanup
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                dismiss()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// C++ Preview

/// The part of a generated file the preview shows. A single SwiftUI text has
/// to be laid out completely, so large companion models (megabytes of source)
/// would stall the window; the export always writes the complete file.
nonisolated struct CppPreviewText: Equatable {
    static let maxLines = 3000
    static let maxCharacters = 200_000

    let text: String
    let isTruncated: Bool

    init(_ content: String, maxLines: Int = Self.maxLines, maxCharacters: Int = Self.maxCharacters) {
        var lines = 0
        var characters = 0
        var end = content.startIndex
        var index = content.startIndex
        while index < content.endIndex {
            if characters >= maxCharacters || lines >= maxLines { break }
            if content[index] == "\n" {
                lines += 1
                end = content.index(after: index)
            }
            characters += 1
            index = content.index(after: index)
        }
        if index == content.endIndex {
            text = content
            isTruncated = false
        } else {
            // Cut at the last complete line; a single huge line is cut as is.
            let cut = end > content.startIndex ? end : index
            text = String(content[..<cut])
            isTruncated = true
        }
    }
}

// Validation Results Sheet

struct ValidationResultsSheet: View {
    var viewModel: NodeSetEditorViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                if viewModel.validationErrors.isEmpty {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.title)
                    Text("Validation Passed")
                        .font(.title2)
                        .fontWeight(.bold)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.title)
                    Text("Validation Issues Found")
                        .font(.title2)
                        .fontWeight(.bold)
                }
            }

            if viewModel.validationErrors.isEmpty {
                Text("The NodeSet passed all validation checks.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                List(viewModel.validationErrors) { error in
                    HStack(spacing: 12) {
                        Image(systemName: validationIcon(for: error.severity))
                            .foregroundStyle(validationColor(for: error.severity))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(error.message)
                                .fontWeight(.medium)

                            HStack {
                                if let nodeId = error.nodeId {
                                    Text(nodeId)
                                        .font(.system(.caption, design: .monospaced))
                                }
                                Text(error.field)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                    // A click selects the affected node in the editor.
                    .onTapGesture {
                        if viewModel.selectNode(withId: error.nodeId) { dismiss() }
                    }
                    .help("Show in the editor")
                }
                .frame(minHeight: 200, idealHeight: 300, maxHeight: .infinity)
            }

            HStack {
                Spacer()
                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        // Flexible instead of fixed 500×200/450, so long messages and larger text fit.
        .frame(
            minWidth: 460, idealWidth: 540,
            minHeight: viewModel.validationErrors.isEmpty ? 160 : 360,
            idealHeight: viewModel.validationErrors.isEmpty ? 200 : 450
        )
        .background { EscapeDismissButton { dismiss() } }
    }

    private func validationIcon(for severity: NodeSetEditorViewModel.ValidationError.Severity) -> String {
        switch severity {
        case .error: return "xmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private func validationColor(for severity: NodeSetEditorViewModel.ValidationError.Severity) -> Color {
        switch severity {
        case .error: return .red
        case .warning: return .orange
        case .info: return .blue
        }
    }
}

/// Invisible Esc handler for single-button result sheets, whose visible
/// button already owns the Return (default action) shortcut.
struct EscapeDismissButton: View {
    let action: () -> Void

    var body: some View {
        Button("Close", action: action)
            .keyboardShortcut(.cancelAction)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
    }
}

// Document for File Export

struct NodeSetDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.xml] }

    // XML exported beforehand (off the main actor); fileWrapper only writes it.
    let xmlData: Data?

    init(xmlData: Data?) {
        self.xmlData = xmlData
    }

    init(configuration: ReadConfiguration) throws {
        self.xmlData = nil
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard let data = xmlData else {
            throw CocoaError(.fileWriteUnknown)
        }
        return FileWrapper(regularFileWithContents: data)
    }
}

#Preview {
    NodeSetEditorView()
}
