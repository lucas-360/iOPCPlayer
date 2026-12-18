//
//  TestHelpers.swift
//  OPC_playerTests
//
//  Shared test factories for creating test data without OPC UA server.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
@testable import OPC_player

// Test Node Factory

@MainActor
enum TestNodeFactory {

    static func makeBrowseTreeNode(
        nodeId: OPCUANodeId = OPCUANodeId(numericId: 100),
        browseName: String = "TestNode",
        displayName: String = "Test Node",
        nodeClass: OPCUANodeClass = .object,
        typeDefinition: OPCUANodeId? = nil
    ) -> BrowseTreeNode {
        BrowseTreeNode(
            nodeId: nodeId,
            browseName: browseName,
            displayName: displayName,
            nodeClass: nodeClass,
            typeDefinition: typeDefinition
        )
    }

    static func makeVariableNode(
        nodeId: OPCUANodeId = OPCUANodeId(namespaceIndex: 2, numericId: 1001),
        displayName: String = "Temperature"
    ) -> BrowseTreeNode {
        BrowseTreeNode(
            nodeId: nodeId,
            browseName: displayName,
            displayName: displayName,
            nodeClass: .variable
        )
    }

    static func makeMethodNode(
        nodeId: OPCUANodeId = OPCUANodeId(namespaceIndex: 2, numericId: 2001),
        displayName: String = "StartProcess",
        parent: BrowseTreeNode? = nil
    ) -> BrowseTreeNode {
        let node = BrowseTreeNode(
            nodeId: nodeId,
            browseName: displayName,
            displayName: displayName,
            nodeClass: .method
        )
        node.parent = parent
        return node
    }

    static func makeChildNodes(parent: BrowseTreeNode, count: Int) -> [BrowseTreeNode] {
        (0..<count).map { i in
            let child = BrowseTreeNode(
                nodeId: OPCUANodeId(numericId: UInt32(200 + i)),
                browseName: "Child\(i)",
                displayName: "Child \(i)",
                nodeClass: i % 2 == 0 ? .object : .variable
            )
            child.parent = parent
            return child
        }
    }

    static func makeVariant(boolValue: Bool = true) -> OPCUAVariant {
        OPCUAVariant(value: boolValue, type: .boolean)
    }

    static func makeDoubleVariant(value: Double = 23.5) -> OPCUAVariant {
        OPCUAVariant(value: value, type: .double)
    }

    static func makeFavoriteNode(
        nodeId: OPCUANodeId = OPCUANodeId(namespaceIndex: 2, numericId: 42),
        displayName: String = "Favorite",
        nodeClass: OPCUANodeClass = .variable,
        path: String = "Objects/TestFolder/Favorite"
    ) -> FavoriteNode {
        FavoriteNode(nodeId: nodeId, displayName: displayName,
                     nodeClass: nodeClass, path: path)
    }
}
