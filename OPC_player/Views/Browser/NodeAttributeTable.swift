//
//  NodeAttributeTable.swift
//  OPC_player
//
//  Attribute rows of a node, shared by the Attributes tab and the browser's
//  detail pane ("—" for attributes the server did not report)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct NodeAttributeSection: Identifiable {
    let id: String
    let title: LocalizedStringKey
    let rows: [NodeAttributeRow]
}

struct NodeAttributeRow: Identifiable {
    /// Technical OPC UA attribute name (shown verbatim).
    let name: String
    let value: String
    var id: String { name }
}

enum NodeAttributeTable {
    /// Placeholder for attributes the server did not return.
    static let missing = "—"

    static func sections(for info: OPCUANodeInfo) -> [NodeAttributeSection] {
        let reported = info.reportedAttributes
        func value(_ attribute: UInt32, _ text: @autoclosure () -> String) -> String {
            reported.contains(attribute) ? text() : missing
        }

        var sections = [NodeAttributeSection(id: "basic", title: "Basic Attributes", rows: [
            NodeAttributeRow(name: "NodeId", value: info.nodeId.toString()),
            NodeAttributeRow(name: "NodeClass", value: info.nodeClass.displayName),
            NodeAttributeRow(name: "BrowseName", value: info.browseName),
            NodeAttributeRow(name: "DisplayName", value: info.displayName),
            NodeAttributeRow(name: "Description", value: value(5, info.description.isEmpty ? missing : info.description)),
            NodeAttributeRow(name: "WriteMask", value: value(6, hex32(info.writeMask))),
            NodeAttributeRow(name: "UserWriteMask", value: value(7, hex32(info.userWriteMask))),
        ])]

        switch info.nodeClass {
        case .variable, .variableType:
            var rows = [
                NodeAttributeRow(name: "DataType", value: value(14, info.dataTypeString)),
                NodeAttributeRow(name: "ValueRank", value: value(15, valueRankString(info.valueRank))),
                NodeAttributeRow(name: "ArrayDimensions", value: value(16, info.arrayDimensions.isEmpty
                    ? "[]" : "[" + info.arrayDimensions.map(String.init).joined(separator: ", ") + "]")),
            ]
            if info.nodeClass == .variable {
                rows += [
                    NodeAttributeRow(name: "AccessLevel", value: value(17, accessLevelString(info.accessLevel))),
                    NodeAttributeRow(name: "UserAccessLevel", value: value(18, accessLevelString(info.userAccessLevel))),
                    NodeAttributeRow(name: "MinimumSamplingInterval",
                                     value: value(19, samplingIntervalString(info.minimumSamplingInterval))),
                    NodeAttributeRow(name: "Historizing", value: value(20, yesNo(info.historizing))),
                ]
            } else {
                rows.append(NodeAttributeRow(name: "IsAbstract", value: value(8, yesNo(info.isAbstract))))
            }
            sections.append(NodeAttributeSection(id: "variable", title: info.nodeClass == .variable
                                                 ? "Variable Attributes" : "Type Attributes", rows: rows))
        case .method:
            sections.append(NodeAttributeSection(id: "method", title: "Method Attributes", rows: [
                NodeAttributeRow(name: "Executable", value: value(21, yesNo(info.executable))),
                NodeAttributeRow(name: "UserExecutable", value: value(22, yesNo(info.userExecutable))),
            ]))
        case .object:
            sections.append(NodeAttributeSection(id: "object", title: "Object Attributes", rows: [
                NodeAttributeRow(name: "EventNotifier",
                                 value: info.eventNotifier.map(eventNotifierString) ?? missing),
            ]))
        case .view:
            sections.append(NodeAttributeSection(id: "view", title: "View Attributes", rows: [
                NodeAttributeRow(name: "ContainsNoLoops", value: info.containsNoLoops.map(yesNo) ?? missing),
                NodeAttributeRow(name: "EventNotifier",
                                 value: info.eventNotifier.map(eventNotifierString) ?? missing),
            ]))
        case .objectType, .dataType:
            sections.append(NodeAttributeSection(id: "type", title: "Type Attributes", rows: [
                NodeAttributeRow(name: "IsAbstract", value: value(8, yesNo(info.isAbstract))),
            ]))
        case .referenceType:
            sections.append(NodeAttributeSection(id: "type", title: "Type Attributes", rows: [
                NodeAttributeRow(name: "IsAbstract", value: value(8, yesNo(info.isAbstract))),
                NodeAttributeRow(name: "Symmetric", value: info.symmetric.map(yesNo) ?? missing),
                NodeAttributeRow(name: "InverseName", value: info.inverseName.map { $0.isEmpty ? missing : $0 } ?? missing),
            ]))
        default:
            break
        }
        return sections
    }

    /// Rows of the current value (Value, type, status, both timestamps).
    static func valueRows(_ dataValue: OPCUADataValue) -> [NodeAttributeRow] {
        [
            NodeAttributeRow(name: "Value", value: dataValue.value.description),
            NodeAttributeRow(name: "Type", value: dataValue.value.builtinType.displayName),
            NodeAttributeRow(name: "StatusCode", value: dataValue.status.description),
            NodeAttributeRow(name: "SourceTimestamp", value: dataValue.sourceTimestamp.map(timestamp) ?? missing),
            NodeAttributeRow(name: "ServerTimestamp", value: dataValue.serverTimestamp.map(timestamp) ?? missing),
        ]
    }

    /// Tab-separated "Attribute / Value" table for the clipboard.
    static func clipboardText(_ sections: [NodeAttributeSection], value: OPCUADataValue?) -> String {
        var rows = sections.flatMap(\.rows)
        if let value { rows += valueRows(value) }
        return rows.map { "\($0.name)\t\(NodeClipboard.sanitized($0.value))" }.joined(separator: "\n")
    }

    // Formatting

    static func hex32(_ value: UInt32) -> String {
        String(format: "0x%08X", value)
    }

    static func timestamp(_ date: Date) -> String {
        date.formatted(.dateTime.year().month().day().hour().minute().second().secondFraction(.fractional(3)))
    }

    /// -1 = indeterminate, 0 = continuous (Part 3), fractions kept.
    static func samplingIntervalString(_ interval: Double) -> String {
        if interval < 0 { return String(localized: "Indeterminate (\(interval.formatted()))") }
        if interval == 0 { return String(localized: "Continuous (0)") }
        return "\(interval.formatted(.number.precision(.fractionLength(0...3)))) ms"
    }

    /// Localized meaning with the raw number (Part 3: -3 … n).
    static func valueRankString(_ rank: Int32) -> String {
        switch rank {
        case -3: return String(localized: "Scalar or One Dimension (-3)")
        case -2: return String(localized: "Any (-2)")
        case -1: return String(localized: "Scalar (-1)")
        case 0: return String(localized: "One or More Dimensions (0)")
        case 1: return String(localized: "One Dimension (1)")
        case 2...: return String(localized: "\(Int(rank)) Dimensions")
        default: return "\(rank)"
        }
    }

    static func accessLevelString(_ level: UInt8) -> String {
        var parts: [String] = []
        if level & 0x01 != 0 { parts.append("CurrentRead") }
        if level & 0x02 != 0 { parts.append("CurrentWrite") }
        if level & 0x04 != 0 { parts.append("HistoryRead") }
        if level & 0x08 != 0 { parts.append("HistoryWrite") }
        if level & 0x10 != 0 { parts.append("SemanticChange") }
        if level & 0x20 != 0 { parts.append("StatusWrite") }
        if level & 0x40 != 0 { parts.append("TimestampWrite") }
        let hex = String(format: "0x%02X", level)
        return parts.isEmpty ? String(localized: "None (\(hex))") : parts.joined(separator: " | ") + " (\(hex))"
    }

    static func eventNotifierString(_ bits: UInt8) -> String {
        var parts: [String] = []
        if bits & 0x01 != 0 { parts.append("SubscribeToEvents") }
        if bits & 0x04 != 0 { parts.append("HistoryRead") }
        if bits & 0x08 != 0 { parts.append("HistoryWrite") }
        let hex = String(format: "0x%02X", bits)
        return parts.isEmpty ? String(localized: "None (\(hex))") : parts.joined(separator: " | ") + " (\(hex))"
    }

    static func yesNo(_ value: Bool) -> String {
        value ? String(localized: "Yes") : String(localized: "No")
    }
}

extension MainViewModel {
    /// Attributes of the selected node; nil while they belong to another node.
    var selectedNodeInfoIfCurrent: OPCUANodeInfo? {
        guard let info = selectedNodeInfo, let node = selectedNode, info.nodeId == node.nodeId else { return nil }
        return info
    }

    /// Latest value of the selected variable (never a previous node's value).
    var selectedNodeValue: OPCUADataValue? {
        guard let info = selectedNodeInfoIfCurrent else { return nil }
        return currentNodeValue ?? info.value
    }

    /// The node offers server history (Historizing or AccessLevel.HistoryRead).
    static func hasServerHistory(_ info: OPCUANodeInfo) -> Bool {
        info.historizing || info.accessLevel & 0x04 != 0
    }
}

/// "Copy All" for an attribute table.
struct CopyAttributesButton: View {
    let info: OPCUANodeInfo
    let value: OPCUADataValue?

    var body: some View {
        Button {
            NodeClipboard.copy(NodeAttributeTable.clipboardText(NodeAttributeTable.sections(for: info), value: value))
            ToastManager.shared.success(String(localized: "toast.copied"),
                                        message: String(localized: "toast.copied.message"))
        } label: {
            Label("Copy All", systemImage: "doc.on.doc")
        }
        .help("Copy all attributes as a table")
    }
}

/// Shown while the selected node's attributes are missing: a spinner while
/// they are read, the error with a retry when the read failed (a deleted
/// node or a dropped connection must not leave an endless spinner).
struct NodeInfoPlaceholder: View {
    @Environment(MainViewModel.self) private var viewModel
    let node: BrowseTreeNode

    var body: some View {
        if let error = viewModel.browseVM.infoLoadError(for: node) {
            VStack(spacing: DesignTokens.Spacing.sm) {
                Label("Node information could not be read", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try Again") {
                    Task { await viewModel.browseVM.reloadDetails(for: node) }
                }
                .controlSize(.small)
            }
            .padding()
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .contain)
        } else {
            ProgressView("Loading node information…")
                .padding()
                .frame(maxWidth: .infinity)
        }
    }
}
