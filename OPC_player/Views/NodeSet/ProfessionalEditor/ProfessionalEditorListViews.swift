//
//  ProfessionalEditorListViews.swift
//  OPC_player
//
//  List views for the Professional NodeSet Editor
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

// Selection plumbing

private typealias SelectedItem = ProfessionalNodeSetEditorViewModel.SelectedItem

/// Native List selection keyed by the item's UUID. The setter maps the row id
/// back to a `SelectedItem`, giving keyboard navigation, VoiceOver selection
/// and the system highlight in every category list.
@MainActor
private func selectionBinding(_ viewModel: ProfessionalNodeSetEditorViewModel) -> Binding<UUID?> {
    Binding(
        get: { viewModel.selectedItem?.id },
        set: { newID in
            guard let newID else {
                viewModel.selectedItem = nil
                return
            }
            guard newID != viewModel.selectedItem?.id, let item = viewModel.item(withId: newID) else { return }
            viewModel.selectedItem = item
        }
    )
}

/// Context menu (Duplicate, Create Instance, Delete) and the Delete key for
/// every category list; deleting asks in the editor view.
private struct ListCommands: ViewModifier {
    let viewModel: ProfessionalNodeSetEditorViewModel

    func body(content: Content) -> some View {
        content
            .contextMenu(forSelectionType: UUID.self) { ids in
                if let id = ids.first, let item = viewModel.item(withId: id) {
                    Button("Duplicate") { viewModel.duplicate(item) }
                    if case .objectType(let type) = item {
                        Button("Create Instance") { viewModel.instantiate(type) }
                    }
                    Divider()
                    Button("Delete…", role: .destructive) { viewModel.pendingDeletionRequest = item.id }
                }
            }
            .onDeleteCommand {
                if let item = viewModel.selectedItem { viewModel.pendingDeletionRequest = item.id }
            }
    }
}

/// Search-empty overlay shared by all category lists.
private struct SearchEmptyOverlay: View {
    let searchText: String
    let isEmpty: Bool

    var body: some View {
        if !searchText.isEmpty && isEmpty {
            ContentUnavailableView.search(text: searchText)
        }
    }
}

@MainActor
private extension ProfessionalNodeSetEditorViewModel {
    /// Nodes matching the search; without a query the list is returned as is
    /// (no per-node work while nothing is searched).
    func filtered(_ nodes: [EditableNode]?) -> [EditableNode] {
        guard let nodes else { return [] }
        guard isSearching else { return nodes }
        return nodes.filter { matchesSearch(displayName: $0.displayName, browseName: $0.browseName, nodeId: $0.nodeId) }
    }

    /// Elements matching the search by their name (what the row shows) and NodeId.
    func filtered<Element>(_ elements: [Element]?, name: (Element) -> String, nodeId: (Element) -> String) -> [Element] {
        guard let elements else { return [] }
        guard isSearching else { return elements }
        return elements.filter { matchesSearch(displayName: name($0), browseName: name($0), nodeId: nodeId($0)) }
    }
}

// Lists

struct TypesListView: View {
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        let objectTypes = viewModel.filtered(viewModel.currentProject?.objectTypes)
        let variableTypes = viewModel.filtered(viewModel.currentProject?.variableTypes)
        let referenceTypes = viewModel.filtered(viewModel.currentProject?.referenceTypes)

        List(selection: selectionBinding(viewModel)) {
            Section("Object Types") {
                ForEach(objectTypes) { type in
                    TypeRow(name: type.displayName, nodeId: type.nodeId,
                            icon: EditableNodeClass.objectType.iconName, color: EditableNodeClass.objectType.color)
                        .tag(type.id)
                }
            }

            Section("Variable Types") {
                ForEach(variableTypes) { type in
                    TypeRow(name: type.displayName, nodeId: type.nodeId,
                            icon: EditableNodeClass.variableType.iconName, color: EditableNodeClass.variableType.color)
                        .tag(type.id)
                }
            }

            Section("Reference Types") {
                ForEach(referenceTypes) { type in
                    TypeRow(name: type.displayName, nodeId: type.nodeId,
                            icon: EditableNodeClass.referenceType.iconName, color: EditableNodeClass.referenceType.color)
                        .tag(type.id)
                }
            }
        }
        .listStyle(.plain)
        .modifier(ListCommands(viewModel: viewModel))
        .overlay {
            SearchEmptyOverlay(
                searchText: viewModel.searchText,
                isEmpty: objectTypes.isEmpty && variableTypes.isEmpty && referenceTypes.isEmpty
            )
        }
    }
}

struct DataTypesListView: View {
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        let project = viewModel.currentProject
        // Imported DataType nodes live in `dataTypes`.
        let dataTypes = viewModel.filtered(project?.dataTypes)
        let structures = viewModel.filtered(project?.structures, name: \.name, nodeId: \.nodeId)
        let enumerations = viewModel.filtered(project?.enumerations, name: \.name, nodeId: \.nodeId)
        let optionSets = viewModel.filtered(project?.optionSets, name: \.name, nodeId: \.nodeId)

        List(selection: selectionBinding(viewModel)) {
            if !dataTypes.isEmpty {
                Section("Imported Data Types") {
                    ForEach(dataTypes) { node in
                        TypeRow(name: node.displayName, nodeId: node.nodeId, icon: "doc.text", color: .cyan)
                            .tag(node.id)
                    }
                }
            }

            Section("Structures") {
                ForEach(structures) { structure in
                    TypeRow(name: structure.name, nodeId: structure.nodeId, icon: "rectangle.3.group", color: .cyan)
                        .tag(structure.id)
                }
            }

            Section("Enumerations") {
                ForEach(enumerations) { enumType in
                    TypeRow(name: enumType.name, nodeId: enumType.nodeId, icon: "list.number", color: .yellow)
                        .tag(enumType.id)
                }
            }

            Section("Option Sets") {
                ForEach(optionSets) { optSet in
                    TypeRow(name: optSet.name, nodeId: optSet.nodeId, icon: "checklist", color: .orange)
                        .tag(optSet.id)
                }
            }
        }
        .listStyle(.plain)
        .modifier(ListCommands(viewModel: viewModel))
        .overlay {
            SearchEmptyOverlay(
                searchText: viewModel.searchText,
                isEmpty: dataTypes.isEmpty && structures.isEmpty && enumerations.isEmpty && optionSets.isEmpty
            )
        }
    }
}

struct MethodsListView: View {
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        let methods = viewModel.filtered(viewModel.currentProject?.methods)

        List(selection: selectionBinding(viewModel)) {
            ForEach(methods) { method in
                MethodRow(method: method)
                    .tag(method.id)
            }
        }
        .listStyle(.plain)
        .modifier(ListCommands(viewModel: viewModel))
        .overlay {
            SearchEmptyOverlay(searchText: viewModel.searchText, isEmpty: methods.isEmpty)
        }
    }
}

struct EventsAlarmsListView: View {
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        // Search the name the row shows (it is also the exported BrowseName).
        let eventTypes = viewModel.filtered(viewModel.currentProject?.eventTypes, name: \.name, nodeId: \.nodeId)
        let alarmTypes = viewModel.filtered(viewModel.currentProject?.alarmTypes, name: \.name, nodeId: \.nodeId)

        List(selection: selectionBinding(viewModel)) {
            Section("Event Types") {
                ForEach(eventTypes) { event in
                    TypeRow(name: event.name, nodeId: event.nodeId, icon: "bell", color: .blue)
                        .tag(event.id)
                }
            }

            Section("Alarm Types") {
                ForEach(alarmTypes) { alarm in
                    TypeRow(name: alarm.name, nodeId: alarm.nodeId, icon: "exclamationmark.triangle", color: .red)
                        .tag(alarm.id)
                }
            }
        }
        .listStyle(.plain)
        .modifier(ListCommands(viewModel: viewModel))
        .overlay {
            SearchEmptyOverlay(searchText: viewModel.searchText, isEmpty: eventTypes.isEmpty && alarmTypes.isEmpty)
        }
    }
}

struct StateMachinesListView: View {
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        let stateMachines = viewModel.filtered(viewModel.currentProject?.stateMachines, name: \.name, nodeId: \.nodeId)

        List(selection: selectionBinding(viewModel)) {
            ForEach(stateMachines) { sm in
                StateMachineRow(stateMachine: sm)
                    .tag(sm.id)
            }
        }
        .listStyle(.plain)
        .modifier(ListCommands(viewModel: viewModel))
        .overlay {
            SearchEmptyOverlay(searchText: viewModel.searchText, isEmpty: stateMachines.isEmpty)
        }
    }
}

struct ProgramsListView: View {
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        let programs = viewModel.filtered(viewModel.currentProject?.programs, name: \.name, nodeId: \.nodeId)

        List(selection: selectionBinding(viewModel)) {
            ForEach(programs) { program in
                ProgramRow(program: program)
                    .tag(program.id)
            }
        }
        .listStyle(.plain)
        .modifier(ListCommands(viewModel: viewModel))
        .overlay {
            SearchEmptyOverlay(searchText: viewModel.searchText, isEmpty: programs.isEmpty)
        }
    }
}

struct InterfacesListView: View {
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        let interfaces = viewModel.filtered(viewModel.currentProject?.interfaces, name: \.name, nodeId: \.nodeId)

        List(selection: selectionBinding(viewModel)) {
            ForEach(interfaces) { iface in
                TypeRow(name: iface.name, nodeId: iface.nodeId, icon: "rectangle.connected.to.line.below", color: .pink)
                    .tag(iface.id)
            }
        }
        .listStyle(.plain)
        .modifier(ListCommands(viewModel: viewModel))
        .overlay {
            SearchEmptyOverlay(searchText: viewModel.searchText, isEmpty: interfaces.isEmpty)
        }
    }
}

struct InstancesListView: View {
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        let objects = viewModel.filtered(viewModel.currentProject?.objects)
        let variables = viewModel.filtered(viewModel.currentProject?.variables)

        List(selection: selectionBinding(viewModel)) {
            Section("Objects") {
                ForEach(objects) { obj in
                    TypeRow(name: obj.displayName, nodeId: obj.nodeId,
                            icon: EditableNodeClass.object.iconName, color: EditableNodeClass.object.color)
                        .tag(obj.id)
                }
            }

            Section("Variables") {
                ForEach(variables) { variable in
                    TypeRow(name: variable.displayName, nodeId: variable.nodeId,
                            icon: EditableNodeClass.variable.iconName, color: EditableNodeClass.variable.color)
                        .tag(variable.id)
                }
            }
        }
        .listStyle(.plain)
        .modifier(ListCommands(viewModel: viewModel))
        .overlay {
            SearchEmptyOverlay(searchText: viewModel.searchText, isEmpty: objects.isEmpty && variables.isEmpty)
        }
    }
}
