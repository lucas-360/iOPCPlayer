//
//  BrowserSelection.swift
//  OPC_player
//
//  Node browser multi-selection helpers and drag payloads
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

extension DraggableNodeInfo {
    /// Drag container item id: the node id string (same for every row of a node).
    nonisolated var browserDragKey: String { nodeId.toString() }
}

extension BrowseTreeNode {
    var draggableInfo: DraggableNodeInfo {
        DraggableNodeInfo(nodeId: nodeId, displayName: displayName, nodeClass: nodeClass)
    }

    /// Node classes the Data Monitor can take (objects expand to their variables).
    var isMonitorable: Bool {
        nodeClass == .variable || nodeClass == .object || nodeClass == .view
    }
}

/// Lookups over the loaded part of the browse tree.
enum BrowserTree {
    /// Nodes with the given ids in tree order (depth first).
    static func nodes(withIDs ids: Set<BrowseTreeNode.ID>, in roots: [BrowseTreeNode]) -> [BrowseTreeNode] {
        guard !ids.isEmpty else { return [] }
        var result: [BrowseTreeNode] = []
        var stack = Array(roots.reversed())
        while let node = stack.popLast(), result.count < ids.count {
            if ids.contains(node.id) { result.append(node) }
            stack.append(contentsOf: node.children.reversed())
        }
        return result
    }

    static func node(withID id: BrowseTreeNode.ID, in roots: [BrowseTreeNode]) -> BrowseTreeNode? {
        nodes(withIDs: [id], in: roots).first
    }

    /// First loaded node with the given node id string.
    static func node(withKey key: String, in roots: [BrowseTreeNode]) -> BrowseTreeNode? {
        var stack = Array(roots.reversed())
        while let node = stack.popLast() {
            if node.nodeId.toString() == key { return node }
            stack.append(contentsOf: node.children.reversed())
        }
        return nil
    }

    /// Row order of the visible (expanded) tree.
    static func visibleIDs(in roots: [BrowseTreeNode]) -> [BrowseTreeNode.ID] {
        var result: [BrowseTreeNode.ID] = []
        var stack = Array(roots.reversed())
        while let node = stack.popLast() {
            result.append(node.id)
            if node.isExpanded { stack.append(contentsOf: node.children.reversed()) }
        }
        return result
    }

    /// Number of loaded nodes (every row the tree could show).
    static func loadedCount(in roots: [BrowseTreeNode]) -> Int {
        var count = 0
        var stack = roots
        while let node = stack.popLast() {
            count += 1
            stack.append(contentsOf: node.children)
        }
        return count
    }

    /// Payload entries without duplicate node ids, order kept.
    static func uniqued(_ infos: [DraggableNodeInfo]) -> [DraggableNodeInfo] {
        var seen: Set<String> = []
        return infos.filter { seen.insert($0.browserDragKey).inserted }
    }
}
