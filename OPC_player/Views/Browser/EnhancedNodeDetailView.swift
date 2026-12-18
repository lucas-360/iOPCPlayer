//
//  EnhancedNodeDetailView.swift
//  OPC_player
//
//  Enhanced node detail view with tabs for attributes, references, and more
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit

struct EnhancedNodeDetailView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState
    @State private var selectedTab: DetailTab = .attributes
    @State private var recordedHistory: RecordedHistoryRequest?

    enum DetailTab: String, CaseIterable {
        case attributes = "Attributes"
        case value = "Value"
        case method = "Method"
        case references = "References"
        case info = "Info"

        var icon: String {
            switch self {
            case .attributes: return "list.bullet.rectangle"
            case .value: return "number"
            case .method: return "function"
            case .references: return "arrow.triangle.branch"
            case .info: return "info.circle"
            }
        }

        /// Localized tab title (rawValue stays the English key for logic/tags).
        var label: LocalizedStringKey {
            switch self {
            case .attributes: return "Attributes"
            case .value:      return "Value"
            case .method:     return "Method"
            case .references: return "References"
            case .info:       return "Info"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let node = viewModel.selectedNode {
                // Navigation (Back/Forward, path, favorites) lives in the
                // address bar above; the header shows the node itself.
                nodeHeader(node)

                if viewModel.browseVM.isDetached(node) && !viewModel.browseVM.isRevealing {
                    detachedNote
                }

                tabBar

                Divider()

                tabContent(node)
            } else {
                emptyView
            }
        }
        // The detail column gets about 450 pt at the minimum window size
        // (sidebar 250, node tree 280);
        // the tab bar and the reference filters fall back to compact forms.
        .frame(minWidth: 300)
        .onChange(of: viewModel.selectedNode?.nodeId) { _, _ in
            // Auto-switch to the Method tab when a method node is selected
            if viewModel.selectedNode?.nodeClass == .method {
                selectedTab = .method
            } else if selectedTab == .method {
                // Switch away from method tab if non-method node selected
                selectedTab = .attributes
            }
        }
        .sheet(item: $recordedHistory) { request in
            RecordedNodeHistoryView(nodeId: request.nodeId, displayName: request.displayName,
                                    endpointUrl: request.endpointUrl)
        }
    }

    // Header

    private func nodeHeader(_ node: BrowseTreeNode) -> some View {
        NodeHeaderView(displayName: node.displayName, nodeClass: node.nodeClass, nodeId: node.nodeId) {
            if viewModel.isLoading || viewModel.browseVM.isRevealing {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(Text("Loading"))
            }
        }
    }

    private var detachedNote: some View {
        Label("This node is not shown in the tree: no hierarchical path to Objects, Types or Views was found.",
              systemImage: "info.circle")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.xs)
            .background(Color.secondary.opacity(0.06))
    }

    /// Returns the tabs that should be visible for the currently selected node.
    private var visibleTabs: [DetailTab] {
        guard let node = viewModel.selectedNode else {
            return DetailTab.allCases.filter { $0 != .method }
        }
        if node.nodeClass == .method {
            // For method nodes, show Method tab instead of Value
            return [.attributes, .method, .references, .info]
        } else {
            return DetailTab.allCases.filter { $0 != .method }
        }
    }

    // Tab Bar

    /// Icon and title per tab; where the detail column is too narrow for
    /// the titles (minimum window size, German) only the icons are shown,
    /// so a title never breaks inside a word.
    private var tabBar: some View {
        ViewThatFits(in: .horizontal) {
            tabRow(showsTitles: true)
            tabRow(showsTitles: false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Node Details"))
    }

    private func tabRow(showsTitles: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(visibleTabs, id: \.self) { tab in
                tabButton(tab, showsTitle: showsTitles)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
    }

    private func tabButton(_ tab: DetailTab, showsTitle: Bool) -> some View {
        Button {
            withAnimation(DesignTokens.Animation.snappy) {
                selectedTab = tab
            }
        } label: {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: tab.icon)
                        .font(.system(size: 11, weight: selectedTab == tab ? .semibold : .regular))
                    if showsTitle {
                        Text(tab.label)
                            .font(.system(size: 12, weight: selectedTab == tab ? .semibold : .medium))
                            .lineLimit(1)
                    }
                }
                .fixedSize()
                .foregroundStyle(selectedTab == tab ? Color.accentColor : .secondary)
                .padding(.horizontal, showsTitle ? 14 : 10)
                .padding(.vertical, 9)

                // Active tab underline indicator
                Rectangle()
                    .fill(selectedTab == tab ? Color.accentColor : Color.clear)
                    .frame(height: 2)
                    .clipShape(Capsule())
            }
        }
        .buttonStyle(.plain)
        .help(Text(tab.label))
        .accessibilityLabel(Text(tab.label))
        // Custom tab bar: expose the active tab to VoiceOver.
        .accessibilityAddTraits(selectedTab == tab ? [.isSelected] : [])
    }

    // Tab Content

    @ViewBuilder
    private func tabContent(_ node: BrowseTreeNode) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch selectedTab {
                case .attributes:
                    attributesContent
                case .value:
                    valueContent
                case .method:
                    MethodCallView()
                case .references:
                    NodeReferencesView()
                case .info:
                    infoContent
                }
            }
            .padding()
        }
    }

    // Attributes Tab

    private var attributesContent: some View {
        Group {
            if let info = viewModel.selectedNodeInfoIfCurrent {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Spacer()
                        CopyAttributesButton(info: info,
                                             value: info.nodeClass == .variable ? viewModel.selectedNodeValue : nil)
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                    }
                    ForEach(NodeAttributeTable.sections(for: info)) { section in
                        AttributeSection(title: section.title) {
                            ForEach(section.rows) { row in
                                AttributeRow(label: row.name, value: row.value)
                            }
                        }
                    }
                }
            } else {
                loadingPlaceholder
            }
        }
    }

    // Value Tab

    private var valueContent: some View {
        Group {
            if let info = viewModel.selectedNodeInfoIfCurrent, info.nodeClass == .variable {
                VStack(alignment: .leading, spacing: 16) {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("Current Value")
                                    .font(.headline)
                                Spacer()
                                Button {
                                    Task { await viewModel.refreshCurrentValue() }
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                }
                                .buttonStyle(.bordered)
                                .disabled(viewModel.isRefreshingValue)
                                .help(Text("Refresh Value"))
                                .accessibilityLabel(Text("Refresh Value"))
                            }

                            if let dataValue = viewModel.selectedNodeValue {
                                // Value display (structures/arrays as a tree, enums with names)
                                NodeValueDisplay(dataValue: dataValue, info: info)

                                // ByteStrings that hold an image are shown as one.
                                if case .byteString(let data) = dataValue.value.typedValue, !data.isEmpty {
                                    ByteStringImageView(data: data)
                                }

                                Divider()

                                statusRow(dataValue)
                            } else {
                                Text("No value available")
                                    .foregroundStyle(.secondary)
                            }

                            writeSection(info)
                        }
                        .padding()
                    }

                    if MainViewModel.hasServerHistory(info) {
                        historyBox(info)
                    }
                }
            } else if viewModel.selectedNodeInfoIfCurrent == nil && viewModel.selectedNode?.nodeClass == .variable {
                loadingPlaceholder
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "number.square")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("Value information is only available for Variable nodes")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Status (Good green, Uncertain yellow, Bad red) and both timestamps.
    private func statusRow(_ dataValue: OPCUADataValue) -> some View {
        let color: Color = dataValue.status.isBad ? .statusError
            : (dataValue.status.isUncertain ? .statusWarning : .statusConnected)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
                    // Decorative: the status text beside it already conveys the state.
                    .accessibilityHidden(true)

                Text(dataValue.status.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)

                Spacer()

                // Kept on screen during a reconnect, but no longer current.
                if viewModel.isReconnecting {
                    Label("Stale (reconnecting)", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption)
                        .foregroundStyle(Color.statusWarning)
                        .help("The connection is being restored; this value may be outdated.")
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignTokens.Spacing.lg) { timestamps(dataValue) }
                VStack(alignment: .leading, spacing: 2) { timestamps(dataValue) }
            }
        }
    }

    @ViewBuilder
    private func timestamps(_ dataValue: OPCUADataValue) -> some View {
        Label {
            Text("Source: \(dataValue.sourceTimestamp.map(NodeAttributeTable.timestamp) ?? NodeAttributeTable.missing)")
        } icon: {
            Image(systemName: "clock")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help("SourceTimestamp: when the device measured the value")

        Label {
            Text("Server: \(dataValue.serverTimestamp.map(NodeAttributeTable.timestamp) ?? NodeAttributeTable.missing)")
        } icon: {
            Image(systemName: "server.rack")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help("ServerTimestamp: when the server received the value")
    }

    @ViewBuilder
    private func writeSection(_ info: OPCUANodeInfo) -> some View {
        if info.isWritable {
            Divider()
            // Fresh editor state per node (draft, toggle, receipt).
            WriteValueView(info: info, currentValue: viewModel.selectedNodeValue)
                .id(info.nodeId)
        } else if info.isWritableByServer {
            Divider()
            Label("Writable, but not for the current user (UserAccessLevel).", systemImage: "lock")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func historyBox(_ info: OPCUANodeInfo) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label("Historical Data Available", systemImage: "chart.line.uptrend.xyaxis")
                    .font(.subheadline)
                    .fontWeight(.medium)

                Text("The server keeps a history of this node. Server History reads it from the server; the recorded history shows what this app stored locally.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Button("Read Server History") {
                        BrowserNodeActions.openServerHistory([(info.nodeId, info.displayName)],
                                                             in: navigationState)
                    }
                    Button("Recorded History…") {
                        recordedHistory = RecordedHistoryRequest(nodeId: info.nodeId.toString(),
                                                                 displayName: info.displayName,
                                                                 endpointUrl: viewModel.opcuaService.endpointUrl)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding()
        }
    }

    // Info Tab

    private var infoContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Type definition
            if let node = viewModel.selectedNode, let typeDef = node.typeDefinition {
                AttributeSection(title: "Type Definition") {
                    HStack {
                        Image(systemName: "cube.transparent")
                            .foregroundStyle(.purple)
                            .accessibilityHidden(true)
                        Text(typeDef.toString())
                            .textSelection(.enabled)
                        Spacer()
                        Button("Go to Type") {
                            Task { await viewModel.browseVM.navigateToNode(typeDef) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            // Parent info
            if let node = viewModel.selectedNode, let parent = node.parent {
                AttributeSection(title: "Parent Node") {
                    HStack {
                        Image(systemName: parent.nodeClass.iconName)
                            .foregroundStyle(parent.nodeClass.iconColor)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading) {
                            Text(parent.displayName)
                                .fontWeight(.medium)
                            Text(parent.nodeId.toString())
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Go to Parent") {
                            Task { await viewModel.selectNode(parent) }
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Navigate to parent node: \(parent.displayName)")
                        .controlSize(.small)
                    }
                }
            }

            if let node = viewModel.selectedNode {
                AttributeSection(title: "Browse Path") {
                    HStack(alignment: .top) {
                        Text(verbatim: BrowsePathText.text(for: node))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Copy") { NodeClipboard.copy(BrowsePathText.text(for: node)) }
                            .controlSize(.small)
                            .accessibilityLabel(Text("Copy Browse Path"))
                    }
                    AttributeRow(label: "ExpandedNodeId",
                                 value: NodeClipboard.expandedId(node.nodeId, in: viewModel))
                }
            }

            // Server info
            if let serverInfo = viewModel.serverInfo {
                AttributeSection(title: "Server Information") {
                    AttributeRow(localized: "Application Name", value: serverInfo.applicationName)
                    AttributeRow(localized: "Application URI", value: serverInfo.applicationUri)
                    AttributeRow(localized: "Product URI", value: serverInfo.productUri)
                    AttributeRow(localized: "Namespaces", value: "\(viewModel.namespaceArray.count)")
                }
            }
        }
    }

    // Empty State

    private var emptyView: some View {
        EmptyStateView(
            icon: "cursorarrow.click.2",
            title: "Select a Node",
            message: "Choose a node from the browser on the left to view its details, attributes, and references."
        )
    }

    @ViewBuilder
    private var loadingPlaceholder: some View {
        if let node = viewModel.selectedNode {
            NodeInfoPlaceholder(node: node)
        }
    }
}

// Supporting Views

struct AttributeSection<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            // Section header
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text(title)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)

                Spacer()
            }
            .padding(.bottom, 2)

            content

        }
        .padding(DesignTokens.Spacing.md)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                .strokeBorder(Color.primary.opacity(0.05), lineWidth: 0.5)
        )
    }
}

struct AttributeRow: View {
    private let labelText: Text
    let value: String

    /// Verbatim label for technical OPC UA attribute names (NodeId, BrowseName, …).
    init(label: String, value: String) {
        self.labelText = Text(verbatim: label)
        self.value = value
    }

    /// Localized label for descriptive rows (Description, Application Name, …).
    init(localized label: LocalizedStringKey, value: String) {
        self.labelText = Text(label)
        self.value = value
    }

    var body: some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
            labelText
                .font(.caption)
                .foregroundStyle(.secondary)
                // minWidth (not a hard width) keeps longer labels unclipped.
                .frame(minWidth: 150, alignment: .leading)

            Text(value)
                .font(.caption)
                .textSelection(.enabled)
                .foregroundStyle(value == NodeAttributeTable.missing ? .tertiary : .primary)

            Spacer()
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// Name, node class and NodeId of the selected node, the same in the Node
/// Browser detail and on the Attributes tab. `accessory` holds trailing
/// buttons or a progress indicator.
struct NodeHeaderView<Accessory: View>: View {
    let displayName: String
    let nodeClass: OPCUANodeClass
    let nodeId: OPCUANodeId
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            ZStack {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                    .fill(nodeClass.iconColor.opacity(0.12))
                    .frame(width: 46, height: 46)

                RoundedRectangle(cornerRadius: DesignTokens.Radius.sm)
                    .fill(nodeClass.iconColor.opacity(0.06))
                    .frame(width: 36, height: 36)

                Image(systemName: nodeClass.iconName)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(nodeClass.iconColor)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(displayName)
                    .font(.title3)
                    .fontWeight(.semibold)
                    .lineLimit(1)

                HStack(spacing: DesignTokens.Spacing.sm) {
                    // The node class stays whole; the node ID shortens first.
                    Badge(verbatim: nodeClass.displayName, color: nodeClass.iconColor, style: .subtle)
                        .layoutPriority(1)
                        .accessibilityLabel("Node type: \(nodeClass.displayName)")

                    Text(nodeId.toString())
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)

                    Spacer(minLength: 0)
                }
            }

            Spacer(minLength: 0)

            accessory
        }
        .padding(DesignTokens.Spacing.lg)
        .background(.bar)
    }
}

/// Image preview of a ByteString value. Decoded off the main actor, once
/// per value, and only for data that starts like a known image format.
private struct ByteStringImageView: View {
    let data: Data
    @State private var image: NSImage?

    /// Larger values are not decoded (a variable can hold megabytes).
    private nonisolated static let maxDecodeSize = 16 * 1024 * 1024

    /// Cheap identity for `.task(id:)` (no full-data comparison per render).
    /// Head and tail: a new image of the same size usually shares the
    /// header bytes, but not the end of the compressed data.
    private struct Key: Equatable {
        let count: Int
        let head: Data
        let tail: Data
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1))
                    .accessibilityLabel(Text("Image value"))
            }
        }
        .task(id: Key(count: data.count, head: Data(data.prefix(64)), tail: Data(data.suffix(64)))) {
            image = await Self.decode(data)
        }
    }

    @concurrent
    private static func decode(_ data: Data) async -> NSImage? {
        guard data.count <= maxDecodeSize, looksLikeImage(data) else { return nil }
        return NSImage(data: data)
    }

    /// PNG, JPEG, GIF, TIFF, BMP or HEIF/AVIF signatures.
    nonisolated static func looksLikeImage(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(12))
        func starts(_ signature: [UInt8]) -> Bool { bytes.starts(with: signature) }
        if starts([0x89, 0x50, 0x4E, 0x47]) || starts([0xFF, 0xD8, 0xFF]) || starts([0x47, 0x49, 0x46, 0x38])
            || starts([0x49, 0x49, 0x2A, 0x00]) || starts([0x4D, 0x4D, 0x00, 0x2A]) || starts([0x42, 0x4D]) {
            return true
        }
        // ISO base media: "ftyp" at offset 4.
        return bytes.count >= 8 && bytes[4...7].elementsEqual([0x66, 0x74, 0x79, 0x70])
    }
}

// Value Display

/// Current value: simple values large and monospaced, structures and arrays
/// as an expandable tree, enumerations with their names.
private struct NodeValueDisplay: View {
    let dataValue: OPCUADataValue
    let info: OPCUANodeInfo

    var body: some View {
        let display = dataValue.value.typedValue.displayValue(forDataType: info.dataType?.toString())
        Group {
            if display.hasChildren {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    HStack {
                        Spacer()
                        typeBadge(display)
                    }
                    VariantValueTree(value: display, typeName: "")
                }
            } else {
                HStack {
                    Text(verbatim: display.description)
                        .font(.system(.title2, design: .monospaced))
                        .textSelection(.enabled)

                    Spacer()

                    typeBadge(display)
                }
            }
        }
        // Resolve custom types so the value decodes (views refresh via the registry).
        .task(id: info.nodeId) {
            let registry = CustomTypeRegistry.shared
            if let dataType = info.dataType {
                await registry.prepare(dataType)
            }
            await registry.prepare(dataValue.value.typedValue)
        }
    }

    private func typeBadge(_ display: VariantValue) -> some View {
        Text(verbatim: typeLabel(display))
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.blue.opacity(0.1))
            .clipShape(.rect(cornerRadius: 4))
    }

    /// Type with the value's shape: `Double`, `Double[]`, `Double[3×4]`.
    private func typeLabel(_ display: VariantValue) -> String {
        let variant = dataValue.value
        let builtin = variant.builtinType.displayName
            + MethodValueFormatting.shapeSuffix(isArray: variant.isArray, arrayDimensions: variant.arrayDimensions)
        if case .structure(let s) = display { return s.typeName }
        guard let dataType = info.dataType else { return builtin }
        let id = dataType.toString()
        let rank: Int32 = variant.isArray ? 1 : -1
        switch CustomTypeRegistry.shared.layout(for: id) {
        case .structure?, .enumeration?:
            return MethodValueFormatting.typeLabel(id, valueRank: rank, arrayDimensions: variant.arrayDimensions)
        default:
            if dataType.namespaceIndex != 0 {
                return MethodValueFormatting.typeLabel(id, valueRank: rank, arrayDimensions: variant.arrayDimensions)
            }
            return builtin
        }
    }
}

#Preview {
    EnhancedNodeDetailView()
        .environment(MainViewModel())
        .environment(NavigationState())
        .frame(minWidth: 600, minHeight: 800)
}
