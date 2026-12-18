//
//  NodeReferencesView.swift
//  OPC_player
//
//  References tab: every reference type in both directions, filterable,
//  rendered lazily and page by page
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct NodeReferencesView: View {
    @Environment(MainViewModel.self) private var viewModel
    @State private var typeFilter: OPCUANodeId?
    @State private var direction: DirectionFilter = .all
    @State private var filterText = ""
    @State private var visibleCount = NodeReferencesView.pageSize

    /// Rows rendered per page ("Show More" adds the next page).
    static let pageSize = 200

    enum DirectionFilter: String, CaseIterable, Identifiable {
        case all, forward, inverse
        var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .all: return "All"
            case .forward: return "Forward"
            case .inverse: return "Inverse"
            }
        }
    }

    private var references: [NodeReference] { viewModel.nodeReferences }

    /// Reference types present on this node, with their counts.
    private var typeCounts: [(id: OPCUANodeId, name: String, count: Int)] {
        var counts: [OPCUANodeId: (String, Int)] = [:]
        for reference in references {
            counts[reference.referenceTypeId, default: (reference.referenceTypeName, 0)].1 += 1
        }
        return counts.map { ($0.key, $0.value.0, $0.value.1) }.sorted { $0.name < $1.name }
    }

    private var filtered: [NodeReference] {
        let needle = filterText.trimmingCharacters(in: .whitespaces).lowercased()
        return references.filter { reference in
            if let typeFilter, reference.referenceTypeId != typeFilter { return false }
            switch direction {
            case .all: break
            case .forward: if !reference.isForward { return false }
            case .inverse: if reference.isForward { return false }
            }
            guard !needle.isEmpty else { return true }
            return reference.targetDisplayName.lowercased().contains(needle)
                || reference.targetBrowseName.lowercased().contains(needle)
                || reference.targetNodeId.toString().lowercased().contains(needle)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            if viewModel.isLoadingReferences {
                HStack {
                    Spacer()
                    ProgressView("Loading references…")
                    Spacer()
                }
                .padding()
            } else if references.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("No references found")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding()
            } else {
                filterBar
                let rows = filtered
                Text("\(rows.count) of \(references.count) references")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows.prefix(visibleCount)) { reference in
                        ReferenceRow(reference: reference) {
                            Task { await viewModel.browseVM.navigateToNode(reference.targetNodeId) }
                        }
                        .contextMenu { menu(for: reference) }
                        Divider()
                    }
                }
                if rows.count > visibleCount {
                    Button("Show \(min(Self.pageSize, rows.count - visibleCount)) More") {
                        visibleCount += Self.pageSize
                    }
                    .controlSize(.small)
                }
            }
        }
        // New node or filter: start at the first page again.
        .onChange(of: viewModel.selectedNode?.nodeId) { _, _ in
            visibleCount = Self.pageSize
            typeFilter = nil
        }
        .onChange(of: filterText) { _, _ in visibleCount = Self.pageSize }
    }

    /// One row where it fits, then two; in a narrow detail column (minimum
    /// window size) every control gets its own row and the type picker
    /// shrinks to the column instead of pushing the tab content sideways.
    private var filterBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                typePicker(fixed: true)
                directionPicker
                searchField
            }
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    typePicker(fixed: true)
                    directionPicker
                }
                searchField
            }
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                typePicker(fixed: false)
                directionPicker
                searchField
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func typePicker(fixed: Bool) -> some View {
        let picker = Picker("Reference Type", selection: $typeFilter) {
            Text("All Types (\(references.count))").tag(OPCUANodeId?.none)
            Divider()
            ForEach(typeCounts, id: \.id) { entry in
                Text(verbatim: "\(entry.name) (\(entry.count))").tag(OPCUANodeId?.some(entry.id))
            }
        }
        if fixed {
            picker.fixedSize()
        } else {
            picker.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
    }

    private var directionPicker: some View {
        Picker("Direction", selection: $direction) {
            ForEach(DirectionFilter.allCases) { filter in
                Text(filter.title).tag(filter)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel(Text("Direction"))
    }

    private var searchField: some View {
        TextField("Filter", text: $filterText, prompt: Text("Filter targets"))
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 120, maxWidth: 220)
    }

    @ViewBuilder
    private func menu(for reference: NodeReference) -> some View {
        Button("Show in Tree", systemImage: "arrow.right.circle") {
            Task { await viewModel.browseVM.navigateToNode(reference.targetNodeId) }
        }
        if [.variable, .object, .view].contains(reference.targetNodeClass) {
            AddToMonitorMenuItems(viewModel: viewModel, nodes: [
                DraggableNodeInfo(nodeId: reference.targetNodeId, displayName: reference.targetDisplayName,
                                  nodeClass: reference.targetNodeClass)
            ])
        }
        Divider()
        Button("Copy Node ID", systemImage: "doc.on.doc") {
            NodeClipboard.copy(reference.targetNodeId.toString())
        }
        Button("Copy Node ID (nsu=)") {
            NodeClipboard.copy(NodeClipboard.expandedId(reference.targetNodeId, in: viewModel))
        }
        Button("Copy Reference Type") {
            NodeClipboard.copy(reference.referenceTypeName)
        }
    }
}

struct ReferenceRow: View {
    let reference: NodeReference
    let onNavigate: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: reference.directionIcon)
                .foregroundStyle(reference.isForward ? Color.green : Color.orange)
                .frame(width: 20)
                .accessibilityHidden(true)

            Text(reference.referenceTypeName)
                .font(.caption)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.purple.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 4))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: reference.targetNodeClass.iconName)
                        .font(.caption)
                        .foregroundStyle(reference.targetNodeClass.iconColor)
                        .accessibilityHidden(true)

                    Text(reference.targetDisplayName)
                        .fontWeight(.medium)
                        .lineLimit(1)
                }

                Text(reference.targetNodeId.toString())
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            Button("Go", action: onNavigate)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(Text("Navigate to \(reference.targetDisplayName)"))
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(reference.isForward
            ? Text("\(reference.referenceTypeName) to \(reference.targetDisplayName), \(reference.targetNodeClass.displayName)")
            : Text("\(reference.referenceTypeName) from \(reference.targetDisplayName), \(reference.targetNodeClass.displayName)"))
        .accessibilityAction(named: Text("Go")) { onNavigate() }
    }
}
