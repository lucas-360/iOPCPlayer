//
//  ProfessionalEditorCommonViews.swift
//  OPC_player
//
//  Common editor components for the Professional NodeSet Editor
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct EditorHeader: View {
    let title: LocalizedStringKey
    let icon: String
    let color: Color

    var body: some View {
        HStack {
            Image(systemName: icon)
                .foregroundStyle(color)
                .font(.title2)

            Text(title)
                .font(.title2)
                .fontWeight(.bold)

            Spacer()
        }
    }
}

struct LabeledField<Content: View>: View {
    let label: LocalizedStringKey
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top) {
            Text(label)
                .foregroundStyle(.secondary)
                // minWidth (not a hard width) so longer localized labels aren't clipped.
                .frame(minWidth: 120, alignment: .leading)
            content
        }
    }
}

/// NodeId entry that commits on Return or when the field loses focus (not
/// per keystroke): the commit renames the NodeId together with every
/// reference to it, or is refused and the field shows the old value again.
struct NodeIdField: View {
    let nodeId: String
    /// Applies a new NodeId; false = refused (the field resets).
    let commit: (String) -> Bool

    @State private var draft = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("Node ID", text: $draft, prompt: Text(verbatim: "ns=1;i=1000"))
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
            .focused($isFocused)
            .onAppear { draft = nodeId }
            .onChange(of: nodeId) { _, newValue in
                if !isFocused { draft = newValue }
            }
            .onSubmit(apply)
            .onChange(of: isFocused) { _, focused in
                if !focused { apply() }
            }
            .onDisappear(perform: apply)
            .help("Press Return to apply. References to this node are updated as well.")
    }

    private func apply() {
        guard draft != nodeId else { return }
        if !commit(draft) { draft = nodeId }
    }
}

// Labels of model enums in the editor. The stored and exported values stay
// the OPC UA names; only what the modeler reads follows the app language.

extension NodeSetModellingRule {
    var localizedLabel: String {
        switch self {
        case .mandatory:             return String(localized: "Mandatory")
        case .optional:              return String(localized: "Optional")
        case .mandatoryPlaceholder:  return String(localized: "Mandatory Placeholder")
        case .optionalPlaceholder:   return String(localized: "Optional Placeholder")
        case .exposesItsArray:       return String(localized: "Exposes Its Array")
        }
    }
}

extension ModellingRule {
    var localizedLabel: String {
        switch self {
        case .mandatory:             return String(localized: "Mandatory")
        case .optional:              return String(localized: "Optional")
        case .mandatoryPlaceholder:  return String(localized: "Mandatory Placeholder")
        case .optionalPlaceholder:   return String(localized: "Optional Placeholder")
        case .exposesItsArray:       return String(localized: "Exposes Its Array")
        }
    }
}

extension EditableProgram.ProgramType {
    var localizedLabel: String {
        switch self {
        case .program:       return String(localized: "Program")
        case .functionBlock: return String(localized: "Function Block")
        case .function:      return String(localized: "Function")
        }
    }
}

extension EditableProgram.ProgramState {
    var localizedLabel: String {
        switch self {
        case .ready:     return String(localized: "Ready")
        case .running:   return String(localized: "Running")
        // Own keys: the generic "Suspended" already reads like "Halted" in
        // some languages, and a program row must tell the two states apart.
        case .suspended: return String(localized: "program.state.suspended", defaultValue: "Suspended",
                                       comment: "OPC UA program state: paused, can be resumed")
        case .halted:    return String(localized: "program.state.halted", defaultValue: "Halted",
                                       comment: "OPC UA program state: stopped, must be reset")
        }
    }
}

/// Picker for the OPC UA Modeling Rule on an instance declaration. Reads
/// and writes `EditableNode.modellingRule`. When set, the NodeSetExporter
/// auto-emits the `HasModellingRule` reference with the correct namespace-0
/// NodeId (i=78 / i=80 / i=11508 / i=11509 / i=83).
struct ModellingRulePicker: View {
    @Bindable var node: EditableNode

    var body: some View {
        Picker("Modeling Rule", selection: $node.modellingRule) {
            Text("— (no rule)").tag(NodeSetModellingRule?.none)
            ForEach(NodeSetModellingRule.allCases, id: \.self) { rule in
                Text(rule.localizedLabel).tag(Optional(rule))
            }
        }
        .pickerStyle(.menu)
        // Always shown inside a labeled row or titled group.
        .labelsHidden()
    }
}

/// Picker over standard choices and project / specification types that
/// writes a NodeId through `set` (supertype or type definition). A value
/// that is in neither list stays visible as "Current: …".
struct TypeReferencePicker: View {
    let title: LocalizedStringKey
    let selection: String
    let standard: [(nodeId: String, label: String)]
    let custom: [(nodeId: String, label: String)]
    let resolve: @MainActor (String) -> String
    let set: @MainActor @Sendable (String) -> Void

    var body: some View {
        let known = Set(standard.map(\.nodeId) + custom.map(\.nodeId))
        Picker(title, selection: Binding(get: { selection }, set: set)) {
            if selection.isEmpty {
                Text("None").tag("")
            } else if !known.contains(selection) {
                Text("Current: \(resolve(selection))").tag(selection)
            }
            ForEach(standard, id: \.nodeId) { entry in
                Text(verbatim: entry.label).tag(entry.nodeId)
            }
            if !custom.isEmpty {
                Divider()
                ForEach(custom, id: \.nodeId) { entry in
                    Text(verbatim: entry.label).tag(entry.nodeId)
                }
            }
        }
        .labelsHidden()
    }
}

/// Members of a type: its components and properties (forward references
/// and children placed under it), with buttons to open or remove them and a
/// menu that creates new children with ModellingRule Mandatory.
struct ComponentsEditor: View {
    @Bindable var node: EditableNode
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Components and properties for this type")
                .font(.caption)
                .foregroundStyle(.secondary)

            let children = viewModel.children(of: node)
            ForEach(children) { child in
                HStack {
                    Image(systemName: child.nodeClass.iconName)
                        .foregroundStyle(child.nodeClass.color)
                    Button {
                        if let item = viewModel.item(for: child) { viewModel.selectedItem = item }
                    } label: {
                        Text(verbatim: child.displayName.isEmpty ? child.browseName : child.displayName)
                            .font(.caption)
                    }
                    .buttonStyle(.link)
                    if let rule = child.modellingRule {
                        Text(rule.localizedLabel)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        if let item = viewModel.item(for: child) { viewModel.pendingDeletionRequest = item.id }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Delete component")
                    .accessibilityLabel(Text("Delete component"))
                }
            }

            Menu {
                ForEach(ProfessionalNodeSetEditorViewModel.ChildKind.allCases) { kind in
                    Button(kind.label) { viewModel.addChild(to: node, kind: kind) }
                }
            } label: {
                Label("Add Component", systemImage: "plus.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Create a child node with ModellingRule Mandatory")
        }
    }
}

struct ReferencesEditor: View {
    @Bindable var node: EditableNode
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(node.references) { ref in
                EditableReferenceRow(reference: ref, node: node, viewModel: viewModel)
            }

            Button {
                viewModel.addReference(to: node)
            } label: {
                Label("Add Reference", systemImage: "plus.circle")
            }
        }
    }
}

struct EditableReferenceRow: View {
    @Bindable var reference: EditableReference
    var node: EditableNode
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel

    var body: some View {
        // One row when there is room; in a narrow editor the target NodeId
        // moves to its own line instead of shrinking to nothing.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 8) {
                directionIcon
                typeSelector
                forwardToggle
                targetField
                    .frame(minWidth: 140, idealWidth: 180, maxWidth: .infinity)
                deleteButton
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    directionIcon
                    typeSelector
                    forwardToggle
                    Spacer(minLength: 0)
                    deleteButton
                }
                targetField
            }
        }
    }

    private var directionIcon: some View {
        Image(systemName: reference.isForward ? "arrow.right.circle" : "arrow.left.circle")
            .foregroundStyle(reference.isForward ? .green : .orange)
            .accessibilityHidden(true)
    }

    // Free text plus quick picks: standard, project and specification
    // ReferenceTypes (stored as NodeId) can all be chosen.
    private var typeSelector: some View {
        ReferenceTypeSelector(selection: $reference.referenceType, custom: viewModel.referenceTypeChoices)
            .frame(minWidth: 140, idealWidth: 180, maxWidth: 220)
    }

    /// Fixed size: the label never breaks inside the word.
    private var forwardToggle: some View {
        Toggle("Forward", isOn: $reference.isForward)
            .fixedSize()
    }

    private var targetField: some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField("Target NodeId", text: $reference.targetNodeId)
                .textFieldStyle(.roundedBorder)
            // Live resolution so the modeler sees what the NodeId points to.
            if !reference.targetNodeId.isEmpty {
                Text(viewModel.resolvedLabel(forNodeId: reference.targetNodeId))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var deleteButton: some View {
        Button(role: .destructive) {
            viewModel.deleteReference(reference, from: node)
        } label: {
            Image(systemName: "trash")
        }
        .buttonStyle(.borderless)
        .help("Delete reference")
        .accessibilityLabel(Text("Delete reference"))
    }
}

/// DisplayName field whose BrowseName follows while it is derived.
struct DisplayNameField: View {
    @Bindable var node: EditableNode

    var body: some View {
        TextField("Display Name", text: Binding(
            get: { node.displayName },
            set: { node.rename(displayName: $0) }
        ))
        .textFieldStyle(.roundedBorder)
    }
}

/// Basic properties shared by the node editors.
struct NodeBasicFields: View {
    @Bindable var node: EditableNode
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel
    var showsDescription = true

    var body: some View {
        LabeledField(label: "Node ID") {
            NodeIdField(nodeId: node.nodeId) { viewModel.renameNodeId(from: node.nodeId, to: $0) }
        }

        LabeledField(label: "Browse Name") {
            TextField("Browse Name", text: $node.browseName)
                .textFieldStyle(.roundedBorder)
        }

        LabeledField(label: "Display Name") {
            DisplayNameField(node: node)
        }

        if showsDescription {
            LabeledField(label: "Description") {
                TextField("Description", text: $node.nodeDescription, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
            }
        }
    }
}
