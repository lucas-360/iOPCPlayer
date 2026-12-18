//
//  AttributesView.swift
//  OPC_player
//
//  View for displaying all attributes of a selected node
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct AttributesView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState

    var body: some View {
        VStack(spacing: 0) {
            if let info = viewModel.selectedNodeInfoIfCurrent {
                let value = viewModel.selectedNodeValue
                attributeHeader(info, value: value)

                Divider()

                List {
                    ForEach(NodeAttributeTable.sections(for: info)) { section in
                        Section(section.title) {
                            ForEach(section.rows) { row in
                                AttributeRowView(name: row.name, value: row.value)
                            }
                        }
                    }

                    if info.nodeClass == .variable, let value {
                        Section("Value") {
                            ForEach(NodeAttributeTable.valueRows(value)) { row in
                                AttributeRowView(name: row.name, value: row.value)
                            }
                        }
                    }
                }
            } else if let node = viewModel.selectedNode {
                NodeInfoPlaceholder(node: node)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyState
            }
        }
    }

    /// The same header as the Node Browser detail, with Copy and Refresh.
    private func attributeHeader(_ info: OPCUANodeInfo, value: OPCUADataValue?) -> some View {
        NodeHeaderView(displayName: info.displayName, nodeClass: info.nodeClass, nodeId: info.nodeId) {
            CopyAttributesButton(info: info, value: info.nodeClass == .variable ? value : nil)
                .buttonStyle(.bordered)
                .controlSize(.small)

            if info.nodeClass == .variable {
                Button(action: { Task { await viewModel.refreshCurrentValue() } }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.isRefreshingValue)
                .help(Text("Refresh Value"))
                .accessibilityLabel(Text("Refresh Value"))
            }
        }
    }

    // The node tree is hidden on this tab, so offer the way back to it.
    private var emptyState: some View {
        EmptyStateView(
            icon: "list.bullet.rectangle",
            title: "No Node Selected",
            message: "Select a node in the Node Browser; its attributes then appear here.",
            actionTitle: "Open Node Browser"
        ) {
            navigationState.selectedTab = .browser
        }
    }
}

// Attribute Row View

struct AttributeRowView: View {
    /// Technical OPC UA attribute name, shown verbatim.
    let name: String
    let value: String

    var body: some View {
        HStack(alignment: .top) {
            Text(verbatim: name)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(minWidth: 160, alignment: .leading)

            Spacer()

            Text(value)
                .font(.subheadline)
                .textSelection(.enabled)
                .multilineTextAlignment(.trailing)
                .foregroundStyle(value == NodeAttributeTable.missing ? .tertiary : .primary)
        }
        .padding(.vertical, 1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityValue(Text(value == NodeAttributeTable.missing ? String(localized: "Not reported") : value))
    }
}

#Preview {
    AttributesView()
        .environment(MainViewModel())
        .environment(NavigationState())
}
