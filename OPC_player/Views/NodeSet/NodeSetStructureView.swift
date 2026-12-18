//
//  NodeSetStructureView.swift
//  OPC_player
//
//  Visual structure diagram of a NodeSet: the address-space hierarchy built
//  from the hierarchical references, rendered as an indented tree of coloured
//  node boxes so the user can follow the model while editing it.
//
//  Performance: the tree is flattened once into a depth-tagged list and drawn
//  in a LazyVStack, so only the visible rows are realised — this scales to
//  large NodeSets. A zoom control scales the whole diagram.
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct NodeSetStructureView: View {
    let nodeSet: EditableNodeSet
    var onClose: (() -> Void)? = nil

    @State private var zoom: CGFloat = 1.0
    /// Zoom at the start of the current pinch; nil when no pinch is active.
    @State private var pinchBaseZoom: CGFloat?

    private static func clampZoom(_ value: CGFloat) -> CGFloat {
        min(2.5, max(0.4, value))
    }

    /// Reference types that form the browse hierarchy (forward direction).
    private static let hierarchical: Set<String> = [
        "HasComponent", "HasProperty", "Organizes", "HasSubtype",
        "HasOrderedComponent", "HasNotifier", "HasEventSource"
    ]

    private struct FlatItem: Identifiable {
        let id: String
        let node: EditableNode
        let refType: String
        let depth: Int
    }

    // Flattened once when the view is created (cheap O(n); the expensive part
    // — realising rows — is deferred to the LazyVStack).
    private let items: [FlatItem]

    init(nodeSet: EditableNodeSet, onClose: (() -> Void)? = nil) {
        self.nodeSet = nodeSet
        self.onClose = onClose
        self.items = Self.flatten(nodeSet)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                .foregroundStyle(.tint)
            Text("Structure")
                .font(.headline)
            Text("\(nodeSet.nodes.count) nodes")
                .font(.caption).foregroundStyle(.secondary)

            Spacer()

            // Zoom controls
            Button { zoom = Self.clampZoom(zoom - 0.1) } label: { Image(systemName: "minus.magnifyingglass") }
                .buttonStyle(.borderless)
                .help("Zoom Out")
                .accessibilityLabel(Text("Zoom Out"))
            Text(verbatim: "\(Int(zoom * 100))%")
                .font(.caption.monospacedDigit())
                .frame(width: 42)
            Button { zoom = Self.clampZoom(zoom + 0.1) } label: { Image(systemName: "plus.magnifyingglass") }
                .buttonStyle(.borderless)
                .help("Zoom In")
                .accessibilityLabel(Text("Zoom In"))
            Button("Fit") { zoom = 1.0 }
                .buttonStyle(.borderless)
                .font(.caption)

            if let onClose {
                Divider().frame(height: 16)
                Button { onClose() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Close structure view")
                    .accessibilityLabel(Text("Close structure view"))
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .background(.bar)
    }

    @ViewBuilder
    private var content: some View {
        if items.isEmpty {
            ContentUnavailableView("No structure",
                systemImage: "circle.grid.cross",
                description: Text("Add nodes and hierarchical references to see the structure."))
        } else {
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(items) { item in
                        FlatRow(item: item)
                    }
                }
                .padding(20)
                .scaleEffect(zoom, anchor: .topLeading)
                // Pinch scales relative to the zoom at gesture start (the old
                // gesture reset to the raw magnification on every pinch).
                .gesture(
                    MagnifyGesture()
                        .onChanged { value in
                            let base = pinchBaseZoom ?? zoom
                            pinchBaseZoom = base
                            zoom = Self.clampZoom(base * value.magnification)
                        }
                        .onEnded { _ in pinchBaseZoom = nil }
                )
            }
        }
    }

    // Row

    private struct FlatRow: View {
        let item: NodeSetStructureView.FlatItem

        var body: some View {
            HStack(spacing: 6) {
                if item.depth > 0 {
                    Color.clear.frame(width: CGFloat(item.depth) * 22)
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: 9)).foregroundStyle(.tertiary)
                }
                if !item.refType.isEmpty {
                    Text(item.refType)
                        .font(.badgeText)  // size 9 semibold token (was hard-coded size 8)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(.quaternary.opacity(0.4), in: Capsule())
                }
                Image(systemName: item.node.nodeClass.iconName)
                    .font(.system(size: 11))
                    .foregroundStyle(item.node.nodeClass.color)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.node.displayName.isEmpty ? item.node.browseName : item.node.displayName)
                        .font(.system(size: 12, weight: .medium))
                    Text("\(item.node.nodeClass.rawValue) · \(item.node.nodeId)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(item.node.nodeClass.color.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(item.node.nodeClass.color.opacity(0.25), lineWidth: 1))
        }
    }

    // Tree building (flattened, depth-first)

    private static func flatten(_ nodeSet: EditableNodeSet) -> [FlatItem] {
        let byId: [String: EditableNode] = Dictionary(
            nodeSet.nodes.map { ($0.nodeId, $0) }, uniquingKeysWith: { a, _ in a })

        var childrenOf: [String: [(String, String)]] = [:]
        var hasParent = Set<String>()

        for node in nodeSet.nodes {
            for ref in node.references where hierarchical.contains(ref.referenceType) {
                if ref.isForward, byId[ref.targetNodeId] != nil {
                    childrenOf[node.nodeId, default: []].append((ref.referenceType, ref.targetNodeId))
                    hasParent.insert(ref.targetNodeId)
                } else if !ref.isForward, byId[ref.targetNodeId] != nil {
                    childrenOf[ref.targetNodeId, default: []].append((ref.referenceType, node.nodeId))
                    hasParent.insert(node.nodeId)
                }
            }
            if !node.parentNodeId.isEmpty, byId[node.parentNodeId] != nil {
                let already = childrenOf[node.parentNodeId]?.contains { $0.1 == node.nodeId } ?? false
                if !already { childrenOf[node.parentNodeId, default: []].append(("", node.nodeId)) }
                hasParent.insert(node.nodeId)
            }
        }

        var out: [FlatItem] = []
        out.reserveCapacity(nodeSet.nodes.count)
        var visited = Set<String>()

        func walk(_ node: EditableNode, refType: String, depth: Int) {
            guard !visited.contains(node.nodeId), depth < 128 else { return }
            visited.insert(node.nodeId)
            out.append(FlatItem(id: node.nodeId, node: node, refType: refType, depth: depth))
            for (rt, childId) in childrenOf[node.nodeId] ?? [] {
                if let child = byId[childId] { walk(child, refType: rt, depth: depth + 1) }
            }
        }

        for node in nodeSet.nodes where !hasParent.contains(node.nodeId) {
            walk(node, refType: "", depth: 0)
        }
        // Include any nodes orphaned by reference cycles so nothing is hidden.
        for node in nodeSet.nodes where !visited.contains(node.nodeId) {
            walk(node, refType: "", depth: 0)
        }
        return out
    }
}
