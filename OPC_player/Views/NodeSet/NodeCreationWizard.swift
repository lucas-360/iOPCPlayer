//
//  NodeCreationWizard.swift
//  OPC_player
//
//  Wizard-based node creation flow with guided steps and validation
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct NodeCreationWizard: View {
    var viewModel: NodeSetEditorViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var currentStep = 0
    @State private var selectedNodeClass: EditableNodeClass = .object
    @State private var displayName = ""
    @State private var browseName = ""
    @State private var nodeId = ""
    @State private var description = ""
    @State private var parentNodeId = ""
    @State private var dataType = "Double"
    @State private var valueRank = -1
    @State private var accessLevel: UInt8 = 0x03 // Read + Write
    @State private var isAbstract = false
    /// Hierarchical reference from the parent ("" = default for the class).
    @State private var placementReference = ""
    /// HasTypeDefinition target of an Object / Variable ("" = default).
    @State private var typeDefinition = ""
    @State private var validationIssues: [ValidationBanner.ValidationIssue] = []

    private let steps: [LocalizedStringKey] = ["Type", "Identity", "Properties", "Review"]

    var body: some View {
        VStack(spacing: 0) {
            header

            Divider()

            // Step indicator
            WizardStepIndicator(steps: steps, currentStep: currentStep)

            Divider()

            ScrollView {
                stepContent
                    .padding(DesignTokens.Spacing.lg)
            }

            Divider()

            footer
        }
        .frame(minWidth: 600, minHeight: 550)
        .onChange(of: displayName) { _, newValue in
            if browseName.isEmpty || browseName == generateBrowseName(from: displayName) {
                browseName = generateBrowseName(from: newValue)
            }
        }
    }

    // Header

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                Text("Create New Node")
                    .font(.title2)
                    .fontWeight(.bold)

                Text(stepDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Cancel") {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(DesignTokens.Spacing.lg)
        .liquidGlassBackground(.card, in: Rectangle())
    }

    private var stepDescription: LocalizedStringKey {
        switch currentStep {
        case 0: return "Choose the type of node you want to create"
        case 1: return "Define the node's unique identity"
        case 2: return "Configure node-specific properties"
        case 3: return "Review and create your node"
        default: return ""
        }
    }

    // Step Content

    @ViewBuilder
    private var stepContent: some View {
        switch currentStep {
        case 0: nodeTypeStep
        case 1: identityStep
        case 2: propertiesStep
        case 3: reviewStep
        default: EmptyView()
        }
    }

    // Step 1: Node Type

    private var nodeTypeStep: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            Text("Select Node Type")
                .font(.headline)

            LazyVGrid(columns: [
                GridItem(.flexible()),
                GridItem(.flexible())
            ], spacing: DesignTokens.Spacing.md) {
                ForEach(EditableNodeClass.allCases) { nodeClass in
                    let isSelected = selectedNodeClass == nodeClass
                    // Real button: keyboard focusable and announced by VoiceOver.
                    Button {
                        withAnimation(DesignTokens.Animation.fast) {
                            selectedNodeClass = nodeClass
                        }
                    } label: {
                        NodeTypeCard(nodeClass: nodeClass, isSelected: isSelected)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }

            // Type description
            GroupBox {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    HStack {
                        Image(systemName: selectedNodeClass.iconName)
                            .font(.title2)
                            .foregroundStyle(selectedNodeClass.color)

                        Text(selectedNodeClass.rawValue)
                            .font(.headline)
                    }

                    Text(nodeClassDescription(selectedNodeClass))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func nodeClassDescription(_ nodeClass: EditableNodeClass) -> LocalizedStringKey {
        switch nodeClass {
        case .object:
            return "Objects are used to organize other nodes and represent real-world entities. They can contain variables, methods, and other objects."
        case .variable:
            return "Variables hold data values that can be read and optionally written. They have a data type and can store single values or arrays."
        case .method:
            return "Methods represent operations that can be invoked on the server. They can have input and output arguments."
        case .objectType:
            return "Object Types define the structure and behavior that instances of the type will have. They are used as blueprints for objects."
        case .variableType:
            return "Variable Types define the structure of variable instances, including their data type and value constraints."
        case .referenceType:
            return "Reference Types define the semantics of relationships between nodes, such as HasComponent or HasProperty."
        case .dataType:
            return "Data Types define the structure of values, including simple types like Int32 and complex structured types."
        case .view:
            return "Views provide an alternative way to organize and browse nodes, often used for filtering or organizing large address spaces."
        }
    }

    // Step 2: Identity

    private var identityStep: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            Text("Node Identity")
                .font(.headline)

            VStack(spacing: DesignTokens.Spacing.md) {
                ValidatedTextField(
                    label: "Display Name",
                    text: $displayName,
                    placeholder: "Enter display name…",
                    validation: { value in
                        if value.isEmpty {
                            return .invalid("Display name is required")
                        }
                        return .valid
                    },
                    helpText: "Human-readable name shown in the UI"
                )

                ValidatedTextField(
                    label: "Browse Name",
                    text: $browseName,
                    placeholder: "Enter browse name…",
                    validation: { value in
                        if value.isEmpty {
                            return .invalid("Browse name is required")
                        }
                        if value.contains(" ") {
                            return .warning("Browse names typically don't contain spaces")
                        }
                        return .valid
                    },
                    helpText: "Qualified name used for browsing (auto-generated from display name)"
                )

                ValidatedTextField(
                    label: "Node ID",
                    text: $nodeId,
                    placeholder: "e.g., ns=2;s=MyNode or leave empty for auto-generation",
                    validation: { value in
                        if !value.isEmpty && !isValidNodeIdFormat(value) {
                            return .invalid("Invalid NodeId format. Use: ns=X;i=Y or ns=X;s=Name")
                        }
                        return .valid
                    },
                    helpText: "Unique identifier for this node (optional, generated automatically when left empty)"
                )

                ValidatedTextField(
                    label: "Description",
                    text: $description,
                    placeholder: "Optional description…",
                    helpText: "Documentation for this node"
                )

                ValidatedTextField(
                    label: isTypeClass ? "Supertype" : "Parent Node ID",
                    text: $parentNodeId,
                    placeholder: isTypeClass ? "e.g., i=58 (BaseObjectType)" : "e.g., i=85 (Objects) or ns=1;i=1001",
                    validation: { value in
                        if !value.isEmpty && !isValidNodeIdFormat(value) {
                            return .invalid("Invalid NodeId format")
                        }
                        return .valid
                    },
                    helpText: isTypeClass
                        ? "The type this type is derived from (HasSubtype); empty = the base type"
                        : "The node this node is placed under (an inverse hierarchical reference is created)"
                )

                HStack {
                    Menu {
                        ForEach(parentChoices, id: \.nodeId) { choice in
                            Button(choice.label) { parentNodeId = choice.nodeId }
                        }
                    } label: {
                        Label(isTypeClass ? "Choose Supertype" : "Choose Parent", systemImage: "list.bullet")
                    }
                    .fixedSize()

                    if !isTypeClass {
                        Picker("Reference", selection: $placementReference) {
                            Text("Default (\(NodeSetEditorViewModel.defaultPlacement(for: selectedNodeClass, propertyLike: isPropertyLike)))").tag("")
                            ForEach(["Organizes", "HasComponent", "HasProperty", "HasOrderedComponent"], id: \.self) { type in
                                Text(verbatim: type).tag(type)
                            }
                        }
                        .fixedSize()
                        .disabled(parentNodeId.isEmpty)
                    }
                }
            }
        }
    }

    private var isTypeClass: Bool {
        switch selectedNodeClass {
        case .objectType, .variableType, .referenceType, .dataType: return true
        case .object, .variable, .method, .view: return false
        }
    }

    /// A variable typed as PropertyType is placed with HasProperty.
    private var isPropertyLike: Bool {
        selectedNodeClass == .variable && typeDefinition == "i=68"
    }

    /// Parents for instances (Objects folder and the set's objects / types),
    /// supertypes of the same class for types.
    private var parentChoices: [(nodeId: String, label: String)] {
        let nodes = viewModel.selectedNodeSet?.nodes ?? []
        func label(_ node: EditableNode) -> String {
            let name = node.displayName.isEmpty ? node.browseName : node.displayName
            return "\(name)  (\(node.nodeId))"
        }
        switch selectedNodeClass {
        case .objectType:
            return [("i=58", "BaseObjectType"), ("i=61", "FolderType")]
                + nodes.filter { $0.nodeClass == .objectType }.map { ($0.nodeId, label($0)) }
        case .variableType:
            return [("i=62", "BaseVariableType"), ("i=63", "BaseDataVariableType")]
                + nodes.filter { $0.nodeClass == .variableType }.map { ($0.nodeId, label($0)) }
        case .referenceType:
            return [("i=31", "References"), ("i=33", "HierarchicalReferences"), ("i=32", "NonHierarchicalReferences")]
                + nodes.filter { $0.nodeClass == .referenceType }.map { ($0.nodeId, label($0)) }
        case .dataType:
            return [("i=24", "BaseDataType"), ("i=22", "Structure"), ("i=29", "Enumeration")]
                + nodes.filter { $0.nodeClass == .dataType }.map { ($0.nodeId, label($0)) }
        case .object, .variable, .method, .view:
            let parents: Set<EditableNodeClass> = selectedNodeClass == .variable
                ? [.object, .objectType, .variable, .variableType, .view]
                : [.object, .objectType, .view]
            return [("i=85", "Objects")] + nodes.filter { parents.contains($0.nodeClass) }.map { ($0.nodeId, label($0)) }
        }
    }

    /// Type definitions for objects / variables (standard and the set's types).
    private var typeDefinitionChoices: [(nodeId: String, label: String)] {
        let nodes = viewModel.selectedNodeSet?.nodes ?? []
        if selectedNodeClass == .variable {
            return [("i=63", "BaseDataVariableType"), ("i=68", "PropertyType")]
                + nodes.filter { $0.nodeClass == .variableType }.map { ($0.nodeId, $0.displayName) }
        }
        return [("i=58", "BaseObjectType"), ("i=61", "FolderType")]
            + nodes.filter { $0.nodeClass == .objectType }.map { ($0.nodeId, $0.displayName) }
    }

    private var typeDefinitionSection: some View {
        PropertySection(title: "Type Definition", icon: "square.stack.3d.up") {
            Picker("Type Definition", selection: $typeDefinition) {
                Text("Default").tag("")
                ForEach(typeDefinitionChoices, id: \.nodeId) { choice in
                    Text(verbatim: choice.label).tag(choice.nodeId)
                }
            }
            .labelsHidden()
        }
    }

    // Step 3: Properties

    private var propertiesStep: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            Text("Node Properties")
                .font(.headline)

            switch selectedNodeClass {
            case .variable, .variableType:
                variablePropertiesView
            case .method:
                methodPropertiesView
            case .objectType, .referenceType, .dataType:
                typePropertiesView
            default:
                objectPropertiesView
            }
        }
    }

    private var variablePropertiesView: some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            PropertySection(title: "Data Type", icon: "doc.text") {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    DataTypeSelector(selection: $dataType)

                    Text("The OPC UA data type for this variable's value")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            PropertySection(title: "Value Rank", icon: "square.grid.2x2") {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    Picker("Value Rank", selection: $valueRank) {
                        Text("Scalar (-1)").tag(-1)
                        Text("Any (-2)").tag(-2)
                        Text("ScalarOrOneDimension (-3)").tag(-3)
                        Text("OneDimension (1)").tag(1)
                        Text("TwoDimensions (2)").tag(2)
                    }
                    .labelsHidden()

                    Text("Determines if the value is a scalar or array")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            if selectedNodeClass == .variableType {
                typeAbstractSection
            } else {
                typeDefinitionSection
            }

            if selectedNodeClass == .variable {
                PropertySection(title: "Access Level", icon: "lock.shield") {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                        HStack(spacing: DesignTokens.Spacing.lg) {
                            Toggle("Read", isOn: Binding(
                                get: { accessLevel & 0x01 != 0 },
                                set: { accessLevel = $0 ? accessLevel | 0x01 : accessLevel & ~0x01 }
                            ))

                            Toggle("Write", isOn: Binding(
                                get: { accessLevel & 0x02 != 0 },
                                set: { accessLevel = $0 ? accessLevel | 0x02 : accessLevel & ~0x02 }
                            ))

                            Toggle("History", isOn: Binding(
                                get: { accessLevel & 0x04 != 0 },
                                set: { accessLevel = $0 ? accessLevel | 0x04 : accessLevel & ~0x04 }
                            ))
                        }

                        Text("Permissions for reading, writing, and accessing historical data")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private var methodPropertiesView: some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            PropertySection(title: "Method Configuration", icon: "function") {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    Text("Input and output arguments can be configured after creating the node.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: DesignTokens.Spacing.lg) {
                        StatisticsMiniCard(title: "Inputs", value: "0", icon: "arrow.right.circle", color: .blue)
                        StatisticsMiniCard(title: "Outputs", value: "0", icon: "arrow.left.circle", color: .green)
                    }
                }
            }

            PropertySection(title: "Method Behavior", icon: "gearshape") {
                Text("Methods can be marked as executable based on runtime conditions. Configure these settings in the node editor after creation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var typePropertiesView: some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            typeAbstractSection
        }
    }

    private var typeAbstractSection: some View {
        PropertySection(title: "Abstract", icon: "square.stack.3d.up") {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                Toggle("Is Abstract", isOn: $isAbstract)

                Text("Abstract types cannot be instantiated directly and must be subtyped")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    /// Node classes that carry the IsAbstract attribute.
    private var supportsIsAbstract: Bool {
        switch selectedNodeClass {
        case .objectType, .variableType, .referenceType, .dataType: return true
        case .object, .variable, .method, .view: return false
        }
    }

    private var objectPropertiesView: some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            PropertySection(title: "Object Configuration", icon: "cube") {
                Text("Objects organize other nodes. Additional properties can be configured after creation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if selectedNodeClass == .object {
                typeDefinitionSection
            }
        }
    }

    // Step 4: Review

    private var reviewStep: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            Text("Review Your Node")
                .font(.headline)

            // Validation issues
            if !validationIssues.isEmpty {
                ValidationBanner(issues: validationIssues)
            }

            // Summary card
            GroupBox {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                    HStack {
                        NodeClassBadge(nodeClass: selectedNodeClass, size: .large)
                        Spacer()
                    }

                    Divider()

                    ReviewRow(label: "Display Name", value: displayName)
                    ReviewRow(label: "Browse Name", value: browseName)
                    ReviewRow(label: "Node ID", value: nodeIdReviewValue)

                    if !description.isEmpty {
                        ReviewRow(label: "Description", value: description)
                    }

                    if !parentNodeId.isEmpty {
                        ReviewRow(label: isTypeClass ? "Supertype" : "Parent Node ID", value: parentNodeId)
                        if !isTypeClass {
                            ReviewRow(label: "Reference", value: effectivePlacement)
                        }
                    }
                    if !typeDefinition.isEmpty && (selectedNodeClass == .object || selectedNodeClass == .variable) {
                        ReviewRow(label: "Type Definition", value: typeDefinition)
                    }

                    if supportsIsAbstract {
                        ReviewRow(
                            label: "Is Abstract",
                            value: isAbstract ? String(localized: "Yes") : String(localized: "No")
                        )
                    }

                    if selectedNodeClass == .variable || selectedNodeClass == .variableType {
                        Divider()
                        ReviewRow(label: "Data Type", value: dataType)
                        ReviewRow(label: "Value Rank", value: valueRankDescription(valueRank))

                        if selectedNodeClass == .variable {
                            ReviewRow(label: "Access Level", value: accessLevelDescription(accessLevel))
                        }
                    }
                }
            }
        }
        .onAppear {
            validateAll()
        }
    }

    /// Shows the NodeId that will actually be used, including the generated one.
    private var nodeIdReviewValue: String {
        guard nodeId.isEmpty else { return nodeId }
        guard let generated = generateNodeId() else { return String(localized: "(auto-generated)") }
        return String(localized: "\(generated) (auto-generated)")
    }

    // Same keys as the Value Rank picker, so review and picker read identically.
    private func valueRankDescription(_ rank: Int) -> String {
        switch rank {
        case -1: return String(localized: "Scalar (-1)")
        case -2: return String(localized: "Any (-2)")
        case -3: return String(localized: "ScalarOrOneDimension (-3)")
        case 1: return String(localized: "OneDimension (1)")
        case 2: return String(localized: "TwoDimensions (2)")
        default: return "\(rank)"
        }
    }

    private func accessLevelDescription(_ level: UInt8) -> String {
        var parts: [String] = []
        if level & 0x01 != 0 { parts.append(String(localized: "Read")) }
        if level & 0x02 != 0 { parts.append(String(localized: "Write")) }
        if level & 0x04 != 0 { parts.append(String(localized: "History")) }
        return parts.isEmpty ? String(localized: "None") : parts.formatted(.list(type: .and))
    }

    // Footer

    private var footer: some View {
        HStack {
            if currentStep > 0 {
                Button("Back") {
                    withAnimation(DesignTokens.Animation.normal) {
                        currentStep -= 1
                    }
                }
            }

            Spacer()

            if currentStep < steps.count - 1 {
                Button("Next") {
                    withAnimation(DesignTokens.Animation.normal) {
                        currentStep += 1
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canProceed)
            } else {
                Button("Create Node") {
                    createNode()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(validationIssues.contains { $0.severity == .error } || displayName.isEmpty)
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .background(.regularMaterial)
    }

    private var canProceed: Bool {
        switch currentStep {
        case 0: return true // Always can proceed from type selection
        case 1: return !displayName.isEmpty && !browseName.isEmpty
        case 2: return true
        default: return true
        }
    }

    // Helpers

    private func generateBrowseName(from displayName: String) -> String {
        displayName.replacingOccurrences(of: " ", with: "")
    }

    private func isValidNodeIdFormat(_ value: String) -> Bool {
        // Optional ns=N; prefix, then numeric, string, GUID or ByteString identifier.
        let pattern = "^(ns=\\d+;)?(i=\\d+|s=.+|g=[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}|b=[A-Za-z0-9+/]+={0,2})$"
        return value.range(of: pattern, options: .regularExpression) != nil
    }

    /// A NodeId without ns= prefix or with ns=0 lives in the reserved OPC Foundation namespace.
    private func isInReservedNamespace(_ value: String) -> Bool {
        !value.hasPrefix("ns=") || value.hasPrefix("ns=0;")
    }

    private func validateAll() {
        validationIssues.removeAll()

        // ValidationBanner.ValidationIssue.message/field are plain String, so
        // localize here via String(localized:) instead of a LocalizedStringKey.
        let identity = String(localized: "Identity")
        if displayName.isEmpty {
            validationIssues.append(.init(severity: .error, message: String(localized: "Display name is required"), field: identity))
        }

        if browseName.isEmpty {
            validationIssues.append(.init(severity: .error, message: String(localized: "Browse name is required"), field: identity))
        }

        if nodeId.isEmpty {
            // Auto-generation needs a non-reserved namespace; never fall back to ns=0.
            if targetNamespaceIndex == nil {
                validationIssues.append(.init(severity: .error, message: String(localized: "No namespace with index > 0 is available. Add a namespace or enter a NodeId."), field: identity))
            }
        } else if !isValidNodeIdFormat(nodeId) {
            validationIssues.append(.init(severity: .error, message: String(localized: "Invalid NodeId format"), field: identity))
        } else if isInReservedNamespace(nodeId) {
            validationIssues.append(.init(severity: .warning, message: String(localized: "Namespace 0 is reserved for the OPC Foundation. Use a namespace with index > 0."), field: identity))
        }

        if let resolved = effectiveNodeId,
           viewModel.selectedNodeSet?.nodes.contains(where: { $0.nodeId == resolved }) == true {
            validationIssues.append(.init(severity: .error, message: String(localized: "A node with this NodeId already exists."), field: identity))
        }

        if !parentNodeId.isEmpty && !isValidNodeIdFormat(parentNodeId) {
            validationIssues.append(.init(severity: .error, message: String(localized: "The parent NodeId is not valid."), field: identity))
        } else if selectedNodeClass == .method && parentNodeId.isEmpty {
            // A method is only callable as component of an object or type.
            validationIssues.append(.init(severity: .error, message: String(localized: "A method needs a parent (object or object type)."), field: identity))
        } else if !parentNodeId.isEmpty, !isTypeClass,
                  viewModel.selectedNodeSet?.nodes.contains(where: { $0.nodeId == parentNodeId }) != true,
                  (NodeSetStandardIds.namespaceIndex(ofNodeId: parentNodeId) ?? 0) > 0 {
            validationIssues.append(.init(severity: .warning, message: String(localized: "The parent is not part of this NodeSet."), field: identity))
        }
    }

    private var effectivePlacement: String {
        placementReference.isEmpty
            ? NodeSetEditorViewModel.defaultPlacement(for: selectedNodeClass, propertyLike: isPropertyLike)
            : placementReference
    }

    private func createNode() {
        // Re-validate: the NodeSet may have changed since the review step appeared.
        validateAll()
        guard !validationIssues.contains(where: { $0.severity == .error }),
              let resolvedNodeId = effectiveNodeId else { return }

        let node = EditableNode(
            nodeId: resolvedNodeId,
            browseName: qualifiedBrowseName(for: resolvedNodeId),
            displayName: displayName,
            nodeClass: selectedNodeClass
        )

        node.nodeDescription = description
        if selectedNodeClass == .variable || selectedNodeClass == .variableType {
            node.dataType = dataType
            node.valueRank = valueRank
        }
        if selectedNodeClass == .variable {
            node.accessLevel = accessLevel
            node.userAccessLevel = accessLevel
        }
        if supportsIsAbstract {
            node.isAbstract = isAbstract
        }
        if !typeDefinition.isEmpty && (selectedNodeClass == .object || selectedNodeClass == .variable) {
            node.setTypeDefinition(typeDefinition)
        }

        // Places the node under its parent (inverse hierarchical reference)
        // or below its supertype (HasSubtype).
        viewModel.addNode(node, parent: parentNodeId, referenceType: isTypeClass ? "" : effectivePlacement)
        dismiss()
    }

    /// In NodeSet XML a BrowseName without "n:" prefix is in namespace 0, so a
    /// typed name without prefix gets the namespace of the node's NodeId.
    /// Only a numeric "n:" counts as prefix; "Tank:Level" is a plain name.
    private func qualifiedBrowseName(for nodeId: String) -> String {
        if let colon = browseName.firstIndex(of: ":"), UInt16(browseName[..<colon]) != nil { return browseName }
        guard let namespace = NodeSetStandardIds.namespaceIndex(ofNodeId: nodeId), namespace > 0 else {
            return browseName
        }
        return "\(namespace):\(browseName)"
    }

    /// The model namespace, else the first namespace with index > 0 (index 0
    /// is the reserved OPC Foundation namespace).
    private var targetNamespaceIndex: Int? {
        guard let nodeSet = viewModel.selectedNodeSet else { return nil }
        if nodeSet.modelNamespaceIndex > 0,
           nodeSet.namespaceUris.contains(where: { $0.index == nodeSet.modelNamespaceIndex }) {
            return nodeSet.modelNamespaceIndex
        }
        return nodeSet.namespaceUris.first(where: { $0.index > 0 })?.index
    }

    /// Entered NodeId, or the generated one; nil when none can be generated.
    private var effectiveNodeId: String? {
        nodeId.isEmpty ? generateNodeId() : nodeId
    }

    private func generateNodeId() -> String? {
        guard let namespace = targetNamespaceIndex else { return nil }
        return "ns=\(namespace);s=\(browseName)"
    }
}

// Supporting Views

struct NodeTypeCard: View {
    let nodeClass: EditableNodeClass
    let isSelected: Bool

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: nodeClass.iconName)
                .font(.title)
                .foregroundStyle(nodeClass.color)

            Text(nodeClass.rawValue)
                .font(.caption)
                .fontWeight(.medium)
        }
        .frame(maxWidth: .infinity)
        .padding(DesignTokens.Spacing.md)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md).fill(nodeClass.color.opacity(0.15))
            } else {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md).fill(.regularMaterial)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                .strokeBorder(isSelected ? nodeClass.color : Color.secondary.opacity(0.2), lineWidth: isSelected ? 2 : 1)
        )
        // Whole card is clickable when used as a plain-style button label.
        .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
    }
}

struct ReviewRow: View {
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                // Fixed column, but localized labels may wrap instead of clipping.
                .frame(width: 120, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)

            Text(verbatim: value)
                .font(.caption)
                .fontWeight(.medium)
                .textSelection(.enabled)

            Spacer()
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    NodeCreationWizard(viewModel: NodeSetEditorViewModel())
}
