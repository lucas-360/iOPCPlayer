//
//  ProfessionalNodeSetEditorView.swift
//  OPC_player
//
//  Professional NodeSet Editor with full OPC UA modeling features
//  Comparable to SiOME, UAModeler, and other professional tools
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import UniformTypeIdentifiers

/// Column widths of the Professional NodeSet Editor (kept apart from the view
/// so the geometry closure needs nothing from it).
nonisolated enum ProfessionalEditorColumnsMetrics {
    static let sidebarMinWidth: CGFloat = 220
    static let listMinWidth: CGFloat = 260
    /// The type and instance forms with German labels need about this much.
    static let detailMinWidth: CGFloat = 300

    /// Below this width the three columns would leave the detail editor
    /// less than its minimum, so the project sidebar folds away.
    static let threeColumnWidth: CGFloat = sidebarMinWidth + listMinWidth + detailMinWidth + 2

    static func foldsSidebar(forWidth width: CGFloat) -> Bool {
        width < threeColumnWidth
    }
}

struct ProfessionalNodeSetEditorView: View {
    @Environment(MainViewModel.self) private var mainViewModel
    @Environment(\.undoManager) private var undoManager
    /// The editor can be open in a main window tab and in its own window at
    /// the same time (one shared model), so edits go to the undo manager of
    /// the window the user works in.
    @Environment(\.controlActiveState) private var controlActiveState
    private var viewModel: ProfessionalNodeSetEditorViewModel { mainViewModel.nodeSetEditorVM }
    @State private var selectedCategory: ModelingCategory = .types
    @State private var showNewProjectSheet = false
    @State private var showImportSheet = false
    @State private var importMode: ImportMode = .open
    @State private var showExportSheet = false
    @State private var showCompanionSpecSheet = false
    @State private var showValidationSheet = false
    @State private var showStructure = false
    // Snapshot built once when the structure view is opened, so the heavy
    // project → EditableNodeSet conversion does not re-run on every render.
    @State private var structureSnapshot: EditableNodeSet?
    /// NodeSet of the project when "Generate C++ Code" was chosen.
    @State private var cppSnapshot: EditableNodeSet?
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var itemPendingDeletion: ProfessionalNodeSetEditorViewModel.SelectedItem?
    /// A recovery copy of an earlier session is offered (once per launch).
    @State private var showRecoveryAlert = false
    @FocusState private var isSearchFocused: Bool
    /// Identifies this editor when it hands over or releases the undo manager.
    @State private var editorID = UUID()

    /// What the file importer does with the chosen files.
    enum ImportMode {
        /// Replace the project with the file (File ▸ Open semantics).
        case open
        /// Merge the files into the current project.
        case merge
    }

    enum ModelingCategory: String, CaseIterable, Identifiable {
        case types = "Types"
        case dataTypes = "Data Types"
        case methods = "Methods"
        case events = "Events & Alarms"
        case stateMachines = "State Machines"
        case programs = "Programs"
        case interfaces = "Interfaces"
        case instances = "Instances"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .types: return "cube.transparent"
            case .dataTypes: return "doc.text"
            case .methods: return "function"
            case .events: return "exclamationmark.triangle"
            case .stateMachines: return "arrow.triangle.swap"
            case .programs: return "play.rectangle"
            case .interfaces: return "rectangle.connected.to.line.below"
            case .instances: return "cube.fill"
            }
        }

        var color: Color {
            switch self {
            case .types: return .purple
            case .dataTypes: return .cyan
            case .methods: return .orange
            case .events: return .red
            case .stateMachines: return .green
            case .programs: return .blue
            case .interfaces: return .pink
            case .instances: return .indigo
            }
        }

        /// Localized category label (rawValue stays the English key/id).
        var label: LocalizedStringKey {
            switch self {
            case .types:         return "Types"
            case .dataTypes:     return "Data Types"
            case .methods:       return "Methods"
            case .events:        return "Events & Alarms"
            case .stateMachines: return "State Machines"
            case .programs:      return "Programs"
            case .interfaces:    return "Interfaces"
            case .instances:     return "Instances"
            }
        }

        /// Category that lists `item`.
        init(_ item: ProfessionalNodeSetEditorViewModel.SelectedItem) {
            switch item {
            case .objectType, .variableType: self = .types
            case .dataType(let node): self = node.nodeClass == .referenceType ? .types : .dataTypes
            case .structure, .enumeration: self = .dataTypes
            case .method: self = .methods
            case .eventType, .alarmType: self = .events
            case .stateMachine: self = .stateMachines
            case .program: self = .programs
            case .interface: self = .interfaces
            case .object, .variable: self = .instances
            }
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            projectSidebar
        } content: {
            modelingContent
        } detail: {
            detailEditor
        }
        // The flexible frame takes the offered width whatever the columns
        // need, so the measurement sees the space actually available. In a
        // narrow container (main window tab at the minimum window size) the
        // project sidebar folds away instead of squeezing the detail editor;
        // it comes back when the editor is wide again.
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: Bool.self) { proxy in
            ProfessionalEditorColumnsMetrics.foldsSidebar(forWidth: proxy.size.width)
        } action: { folds in
            columnVisibility = folds ? .doubleColumn : .all
        }
        .navigationTitle("Professional NodeSet Editor")
        .toolbar { toolbarContent }
        .background { shortcuts }
        .sheet(isPresented: $showNewProjectSheet) {
            NewProjectSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showExportSheet) {
            AdvancedExportSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showCompanionSpecSheet) {
            CompanionSpecificationSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showValidationSheet) {
            AdvancedValidationSheet(viewModel: viewModel) { item in
                selectedCategory = ModelingCategory(item)
            }
        }
        .sheet(item: $cppSnapshot) { snapshot in
            CppExportSheet(nodeSet: snapshot)
        }
        .fileImporter(
            isPresented: $showImportSheet,
            allowedContentTypes: [.xml],
            allowsMultipleSelection: importMode == .merge
        ) { result in
            handleImport(result)
        }
        .alert("Error", isPresented: Bindable(viewModel).showError) {
            Button("OK") { viewModel.errorMessage = nil }
        } message: {
            Text(viewModel.errorMessage ?? String(localized: "Unknown error"))
        }
        .confirmationDialog(
            itemPendingDeletion.map { Text("Delete “\($0.displayName)”?") } ?? Text("Delete?"),
            isPresented: Binding(get: { itemPendingDeletion != nil }, set: { if !$0 { itemPendingDeletion = nil } }),
            titleVisibility: .visible,
            presenting: itemPendingDeletion
        ) { item in
            Button("Delete", role: .destructive) { viewModel.delete(item) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            let dependents = viewModel.dependentCount(of: item)
            if dependents > 0 {
                Text("\(dependents) child nodes are removed as well, and references to them are removed from other nodes. You can undo this.")
            } else {
                Text("References to it are removed from other nodes. You can undo this.")
            }
        }
        // Edits register on the window's undo manager (Edit ▸ Undo / Redo).
        .onAppear {
            adoptUndoManager(force: true)
            viewModel.recordsRecentDocuments = true
            // Autosave starts only after a leftover recovery copy was offered,
            // so New / Open cannot remove it unseen.
            if viewModel.enableAutosave() { showRecoveryAlert = true }
            viewModel.refreshLabels()
        }
        .alert("Restore Unsaved Project?", isPresented: $showRecoveryAlert) {
            Button("Restore") {
                Task { await viewModel.resolveRecovery(restore: true) }
            }
            Button("Discard", role: .destructive) {
                Task { await viewModel.resolveRecovery(restore: false) }
            }
            // Keeps the copy; it is offered again when the editor reappears.
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("iOPCPlayer ended before the last changes to a project were saved. A recovery copy of that project is available.")
        }
        .onChange(of: undoManager) { _, _ in adoptUndoManager(force: false) }
        .onChange(of: controlActiveState) { _, _ in adoptUndoManager(force: false) }
        .onDisappear {
            // A closed window's manager must not keep receiving steps; the
            // remaining editor takes over once its window becomes key.
            viewModel.releaseUndoManager(owner: editorID)
        }
        // One undo step and an unsaved-changes refresh per burst of edits.
        .onChange(of: NodeSetChangeTracker.shared.settledRevision) { _, _ in viewModel.noteSettled() }
        .onReceive(NotificationCenter.default.publisher(for: NSControl.textDidEndEditingNotification)) { _ in
            // Posted while the field editor is still resigning: record the
            // step after it has, and regardless of the next first responder
            // (Tab into another field keeps a field editor active).
            Task { @MainActor in viewModel.noteSettled(force: true) }
        }
        .onChange(of: viewModel.currentProject?.id) { _, _ in
            closeStructure()
        }
        .onChange(of: viewModel.pendingDeletionRequest) { _, request in
            guard let request else { return }
            itemPendingDeletion = viewModel.item(withId: request)
            viewModel.pendingDeletionRequest = nil
        }
    }

    /// Edits register on the undo manager of the key window showing the
    /// editor (Edit ▸ Undo / Redo there). `force` on appearing, so a single
    /// editor gets one before its window reports key state.
    private func adoptUndoManager(force: Bool) {
        guard let undoManager else { return }
        if force || controlActiveState == .key || viewModel.undoManager == nil {
            viewModel.adoptUndoManager(undoManager, owner: editorID)
        }
    }

    // Project Sidebar

    /// Only category rows carry a ModelingCategory tag, so other sidebar rows
    /// (project fields, specifications, statistics) stay non-selectable.
    private var categorySelection: Binding<ModelingCategory?> {
        Binding(
            get: { selectedCategory },
            set: { if let newValue = $0 { selectedCategory = newValue } }
        )
    }

    private var projectSidebar: some View {
        List(selection: categorySelection) {
            // Project Section
            Section {
                if let project = viewModel.currentProject {
                    ProjectHeaderEditor(project: project)
                        .padding(.vertical, 4)
                } else {
                    Button {
                        requestNewProject()
                    } label: {
                        Label("Create New Project", systemImage: "plus.circle")
                    }
                    Button {
                        requestImport(.open)
                    } label: {
                        Label("Open NodeSet…", systemImage: "folder")
                    }
                }
            } header: {
                HStack {
                    Text("Project")
                    if viewModel.hasUnsavedChanges {
                        Text("Edited")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .help("The project has unsaved changes")
                    }
                }
            }

            // Modeling Categories
            // Native sidebar selection + badge instead of a glass capsule per row
            // (glass on glass in the sidebar).
            Section("Modeling") {
                ForEach(ModelingCategory.allCases) { category in
                    Label {
                        Text(category.label)
                    } icon: {
                        Image(systemName: category.icon)
                            .foregroundStyle(category.color)
                    }
                    .badge(viewModel.itemCount(for: category))
                    .tag(category)
                }
            }

            // Companion Specifications (dependencies, not copied into the model)
            if let project = viewModel.currentProject {
                Section("Specifications") {
                    ForEach(project.dependencies) { dependency in
                        HStack {
                            Image(systemName: dependency.isLoaded ? "doc.badge.gearshape" : "doc.badge.ellipsis")
                                .foregroundStyle(dependency.isLoaded ? .blue : .secondary)
                            VStack(alignment: .leading) {
                                Text(verbatim: dependency.name)
                                    .font(.caption)
                                Group {
                                    if dependency.isLoaded {
                                        Text(verbatim: dependency.version ?? "")
                                    } else {
                                        Text("Not loaded: add the file again to use its types")
                                    }
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                        }
                        .help(dependency.modelUri)
                        .contextMenu {
                            Button("Remove Specification", role: .destructive) {
                                viewModel.removeDependency(dependency)
                            }
                        }
                    }

                    Button {
                        showCompanionSpecSheet = true
                    } label: {
                        Label("Add Specification", systemImage: "plus.circle")
                            .font(.caption)
                    }
                }

                // Statistics
                Section("Statistics") {
                    StatRow(label: "Total Nodes", value: "\(project.totalNodeCount)")
                    StatRow(label: "Object Types", value: "\(project.objectTypes.count)")
                    StatRow(label: "Variable Types", value: "\(project.variableTypes.count)")
                    StatRow(label: "Data Types", value: "\(project.dataTypes.count)")
                    StatRow(label: "Methods", value: "\(project.methods.count)")
                    StatRow(label: "Events", value: "\(project.eventTypes.count)")
                    StatRow(label: "Interfaces", value: "\(project.interfaces.count)")
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: ProfessionalEditorColumnsMetrics.sidebarMinWidth, ideal: 250, max: 320)
    }

    // Modeling Content

    /// The column width comes last: modifiers after it (such as the search
    /// field) would otherwise hide it from the split view, which then
    /// squeezes the list far below its minimum.
    private var modelingContent: some View {
        modelingColumn
            .searchable(text: Bindable(viewModel).searchText,
                        placement: .sidebar,
                        prompt: "Search nodes…")
            .searchFocused($isSearchFocused)
            // Nothing to search without a project.
            .disabled(viewModel.currentProject == nil)
            .navigationSplitViewColumnWidth(min: ProfessionalEditorColumnsMetrics.listMinWidth, ideal: 280, max: 480)
    }

    @ViewBuilder
    private var modelingColumn: some View {
        if viewModel.currentProject == nil {
            ContentUnavailableView(
                "No Project",
                systemImage: "doc.badge.plus",
                description: Text("Create or open a project to start modeling")
            )
        } else {
            VStack(spacing: 0) {
                // Category header with actions
                categoryHeader

                Divider()

                // Content based on selected category
                switch selectedCategory {
                case .types:
                    TypesListView(viewModel: viewModel)
                case .dataTypes:
                    DataTypesListView(viewModel: viewModel)
                case .methods:
                    MethodsListView(viewModel: viewModel)
                case .events:
                    EventsAlarmsListView(viewModel: viewModel)
                case .stateMachines:
                    StateMachinesListView(viewModel: viewModel)
                case .programs:
                    ProgramsListView(viewModel: viewModel)
                case .interfaces:
                    InterfacesListView(viewModel: viewModel)
                case .instances:
                    InstancesListView(viewModel: viewModel)
                }
            }
        }
    }

    private var categoryHeader: some View {
        HStack {
            Image(systemName: selectedCategory.icon)
                .foregroundStyle(selectedCategory.color)
                .font(.title2)

            Text(selectedCategory.label)
                .font(.headline)
                .lineLimit(1)
                .layoutPriority(1)

            Spacer(minLength: 4)

            // The category name wins in a narrow column; the menu then shows
            // only its symbol (VoiceOver still reads "Add").
            ViewThatFits(in: .horizontal) {
                addMenu(showsTitle: true)
                addMenu(showsTitle: false)
            }
        }
        .padding()
        .liquidGlassBackground(.toolbar, in: Rectangle())
    }

    private func addMenu(showsTitle: Bool) -> some View {
        Menu {
            categoryAddMenu
        } label: {
            if showsTitle {
                Label("Add", systemImage: "plus")
            } else {
                Label("Add", systemImage: "plus").labelStyle(.iconOnly)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Add")
    }

    @ViewBuilder
    private var categoryAddMenu: some View {
        switch selectedCategory {
        case .types:
            Button("Object Type") { viewModel.createObjectType() }
            Button("Variable Type") { viewModel.createVariableType() }
            Divider()
            Button("Reference Type") { viewModel.createReferenceType() }

        case .dataTypes:
            Button("Structure") { viewModel.createStructure() }
            Button("Enumeration") { viewModel.createEnumeration() }
            Button("Option Set") { viewModel.createOptionSet() }

        case .methods:
            Button("Method") { viewModel.createMethod() }

        case .events:
            Button("Event Type") { viewModel.createEventType() }
            Divider()
            Button("Alarm Type") { viewModel.createAlarmType() }
            Button("Condition Type") { viewModel.createConditionType() }

        case .stateMachines:
            Button("State Machine") { viewModel.createStateMachine() }

        case .programs:
            Button("Program") { viewModel.createProgram() }
            Button("Function Block") { viewModel.createFunctionBlock() }

        case .interfaces:
            Button("Interface") { viewModel.createInterface() }

        case .instances:
            Button("Object") { viewModel.createObject() }
            Button("Variable") { viewModel.createVariable() }
            let types = viewModel.currentProject?.objectTypes ?? []
            if !types.isEmpty {
                Divider()
                Menu("Instance of Type") {
                    ForEach(types) { type in
                        Button(type.displayName.isEmpty ? type.browseName : type.displayName) {
                            viewModel.instantiate(type)
                        }
                    }
                }
            }
        }
    }

    // Detail Editor

    private func closeStructure() {
        showStructure = false
        structureSnapshot = nil
    }

    @ViewBuilder
    private var detailEditor: some View {
        if showStructure, let snapshot = structureSnapshot {
            NodeSetStructureView(nodeSet: snapshot) { closeStructure() }
        } else if let selection = viewModel.selectedItem {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch selection {
                    case .objectType(let type):
                        ObjectTypeEditor(objectType: type, viewModel: viewModel)
                    case .variableType(let type):
                        VariableTypeEditor(variableType: type, viewModel: viewModel)
                    case .dataType(let type):
                        // ReferenceTypes share the .dataType selection case; pick
                        // the editor by node class.
                        if type.nodeClass == .referenceType {
                            ReferenceTypeEditor(referenceType: type, viewModel: viewModel)
                        } else {
                            DataTypeEditor(dataType: type, viewModel: viewModel)
                        }
                    case .structure(let structure):
                        StructureEditor(structure: structure, viewModel: viewModel)
                    case .enumeration(let enumType):
                        EnumerationEditor(enumeration: enumType, viewModel: viewModel)
                    case .method(let method):
                        MethodEditor(method: method, viewModel: viewModel)
                    case .eventType(let event):
                        EventTypeEditor(eventType: event, viewModel: viewModel)
                    case .alarmType(let alarm):
                        AlarmTypeEditor(alarmType: alarm, viewModel: viewModel)
                    case .stateMachine(let sm):
                        StateMachineEditor(stateMachine: sm, viewModel: viewModel)
                    case .program(let prog):
                        ProgramEditor(program: prog, viewModel: viewModel)
                    case .interface(let iface):
                        InterfaceEditor(interface: iface, viewModel: viewModel)
                    case .object(let obj):
                        ObjectEditor(object: obj, viewModel: viewModel)
                    case .variable(let variable):
                        VariableEditor(variable: variable, viewModel: viewModel)
                    }
                }
                .padding()
                // A fresh editor per item: drafts (e.g. NodeId fields) never
                // carry over to the next selection.
                .id(selection.id)
            }
        } else {
            ContentUnavailableView(
                "Select an Item",
                systemImage: "cube",
                description: Text("Select an item from the list to edit its properties")
            )
        }
    }

    // Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Button {
                    requestNewProject()
                } label: {
                    Label("New Project…", systemImage: "doc.badge.plus")
                }
                Button {
                    requestImport(.open)
                } label: {
                    Label("Open NodeSet…", systemImage: "folder")
                }
                .help("Open a NodeSet file as project (replaces the current project)")
                Button {
                    requestImport(.merge)
                } label: {
                    Label("Import into Project…", systemImage: "square.and.arrow.down.on.square")
                }
                .disabled(viewModel.currentProject == nil)
                .help("Merge the nodes of NodeSet files into the current project")
                Divider()
                Button {
                    Task { await viewModel.saveAs() }
                } label: {
                    Label("Save As…", systemImage: "square.and.arrow.down")
                }
                .disabled(viewModel.currentProject == nil)
            } label: {
                Label("Project", systemImage: "doc")
            }

            if viewModel.currentProject != nil {
                Button {
                    Task { await viewModel.save() }
                } label: {
                    Label("Save", systemImage: "square.and.arrow.down")
                }
                .keyboardShortcut("s", modifiers: .command)
                .help("Save the project (⌘S). The file is a NodeSet2.xml that reopens with all modeled elements.")

                // Native toggle button; the setter builds/drops the snapshot.
                Toggle(isOn: Binding(
                    get: { showStructure },
                    set: { isOn in
                        if isOn {
                            structureSnapshot = viewModel.currentProject?.toEditableNodeSet(embeddingModel: false)
                            showStructure = true
                        } else {
                            closeStructure()
                        }
                    }
                )) {
                    Label("Structure", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                }
                .toggleStyle(.button)
                .help("Toggle the structure diagram in the detail area")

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
                        Label("Export NodeSet XML", systemImage: "doc.text")
                    }

                    Button {
                        // Built once here, not per render of the sheet.
                        cppSnapshot = viewModel.currentProject?.toEditableNodeSet(embeddingModel: false)
                    } label: {
                        Label("Generate C++ Code", systemImage: "chevron.left.forwardslash.chevron.right")
                    }

                    Divider()

                    Button {
                        viewModel.exportDocumentation()
                    } label: {
                        Label("Generate Documentation", systemImage: "doc.richtext")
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

    /// Keyboard-only commands of the editor.
    private var shortcuts: some View {
        HiddenShortcuts {
            Button("Duplicate") { viewModel.duplicateSelected() }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(viewModel.selectedItem == nil)
            Button("Find in Project") { isSearchFocused = true }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(viewModel.currentProject == nil)
        }
    }

    // Helpers

    private func requestNewProject() {
        // Ask before the sheet, so the user does not fill it in for nothing.
        guard viewModel.confirmDiscardIfNeeded(.newDocument) else { return }
        showNewProjectSheet = true
    }

    private func requestImport(_ mode: ImportMode) {
        if mode == .open && !viewModel.confirmDiscardIfNeeded(.open) { return }
        importMode = mode
        showImportSheet = true
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            let mode = importMode
            // Delay import to allow ViewBridge cleanup
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                switch mode {
                case .open:
                    guard let url = urls.first,
                          await viewModel.openNodeSet(from: url, discardingChanges: true) else { return }
                    reportWarnings(of: url)
                case .merge:
                    var total = NodeSetProject.MergeResult()
                    for url in urls {
                        guard let result = await viewModel.importIntoProject(from: url) else { continue }
                        total.added += result.added
                        total.skipped += result.skipped
                        total.skippedNodeIds += result.skippedNodeIds
                    }
                    reportMerge(total, files: urls.count)
                }
            }
        case .failure(let error):
            viewModel.errorMessage = error.localizedDescription
            viewModel.showError = true
        }
    }

    private func reportWarnings(of url: URL) {
        if let first = viewModel.importWarnings.first {
            ToastManager.postWarning(
                String(localized: "NodeSet opened with warnings"),
                message: String(localized: "\(viewModel.importWarnings.count) items in \(url.lastPathComponent) could not be imported. First: \(first)"))
        }
    }

    private func reportMerge(_ result: NodeSetProject.MergeResult, files: Int) {
        guard viewModel.errorMessage == nil else { return }
        if result.skipped > 0 {
            let examples = result.skippedNodeIds.prefix(3).joined(separator: ", ")
            ToastManager.postWarning(
                String(localized: "Imported into Project"),
                message: String(localized: "\(result.added) nodes added, \(result.skipped) skipped because their NodeId already exists (e.g. \(examples))."))
        } else {
            ToastManager.postSuccess(
                String(localized: "Imported into Project"),
                message: String(localized: "\(result.added) nodes added."))
        }
    }
}

/// Invisible buttons that only provide keyboard shortcuts.
struct HiddenShortcuts<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ZStack { content }
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
    }
}

/// Inline editor for the project's name / namespace URI / version, so the
/// project metadata can be changed after creation (not only in the New sheet).
struct ProjectHeaderEditor: View {
    @Bindable var project: NodeSetProject

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Project Name", text: $project.name)
                .textFieldStyle(.roundedBorder)
                .font(.headline)
            // The model URI is the model namespace entry of the table.
            TextField("Namespace URI", text: $project.namespaceUri)
                .textFieldStyle(.roundedBorder)
                .font(.caption)
            HStack(spacing: 4) {
                Text("v")
                    .font(.caption2).foregroundStyle(.tertiary)
                TextField("Version", text: $project.version)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption2)
                    .frame(width: 70)
            }
        }
    }
}

#Preview {
    ProfessionalNodeSetEditorView()
}
