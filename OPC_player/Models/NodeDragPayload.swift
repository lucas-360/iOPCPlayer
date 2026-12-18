//
//  NodeDragPayload.swift
//  OPC_player
//
//  Node drag & drop through NSItemProvider (node payload in-process, NodeId
//  as plain text for other apps)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import UniformTypeIdentifiers
import os

/// Explicit item providers instead of Transferable: SwiftUI's Transferable
/// drop path silently dropped the payload in List-to-view drags on macOS 26/27.
enum NodeDragPayload {
    nonisolated static let typeIdentifier = "com.opcplayer.opcua-node"
    nonisolated static let types: [UTType] = [opcuaNodeUTType]

    private nonisolated static let logger = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "monitor-add")

    static func itemProvider(for info: DraggableNodeInfo) -> NSItemProvider {
        let provider = NSItemProvider()
        let data = (try? JSONEncoder().encode(info)) ?? Data()
        provider.registerDataRepresentation(forTypeIdentifier: typeIdentifier, visibility: .ownProcess) { completion in
            completion(data, nil)
            return nil
        }
        // Text editors and Terminal get the NodeId (nothing sensitive, stays local).
        let text = Data(info.expanded.map { $0.nodeId.toString() }.joined(separator: "\n").utf8)
        provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier,
                                            visibility: .all) { completion in
            completion(text, nil)
            return nil
        }
        provider.suggestedName = info.displayName
        return provider
    }

    /// Decodes dropped providers (groups expanded); `completion` runs on the
    /// main actor once all of them are loaded. False when nothing matches.
    static func load(_ providers: [NSItemProvider], completion: @escaping @MainActor ([DraggableNodeInfo]) -> Void) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(typeIdentifier) }
        guard !matching.isEmpty else {
            logger.notice("drop: no node payload in \(providers.count) provider(s)")
            return false
        }
        let collector = DropCollector(remaining: matching.count, completion: completion)
        for provider in matching {
            _ = provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, error in
                let info = data.flatMap { try? JSONDecoder().decode(DraggableNodeInfo.self, from: $0) }
                if info == nil {
                    logger.error("drop: payload not decoded: \(error?.localizedDescription ?? "no data", privacy: .public)")
                }
                Task { @MainActor in collector.add(info) }
            }
        }
        return true
    }
}

@MainActor
private final class DropCollector {
    private var remaining: Int
    private var nodes: [DraggableNodeInfo] = []
    private let completion: @MainActor ([DraggableNodeInfo]) -> Void

    init(remaining: Int, completion: @escaping @MainActor ([DraggableNodeInfo]) -> Void) {
        self.remaining = remaining
        self.completion = completion
    }

    func add(_ info: DraggableNodeInfo?) {
        if let info { nodes.append(contentsOf: info.expanded) }
        remaining -= 1
        if remaining == 0 { completion(nodes) }
    }
}
