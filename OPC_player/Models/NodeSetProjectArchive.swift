//
//  NodeSetProjectArchive.swift
//  OPC_player
//
//  A Professional-Editor project is saved as a normal NodeSet2.xml. The
//  modeled elements that the NodeSet only contains in lowered form are added
//  as one `<Extension>` of the UANodeSet (compressed JSON), which other tools
//  ignore. Opening such a file restores structures, state machines, alarms,
//  … as editable elements, so save → reopen loses nothing.
//  Author: Lucas Abdulwahed
//

import Compression
import Foundation

nonisolated enum NodeSetProjectArchive {

    static let elementName = "iOPCPlayerProject"
    static let namespaceUri = "urn:iopcplayer:nodeset-project"

    /// Limits for the payload of an opened file (untrusted): base64
    /// characters and decompressed JSON bytes. A payload beyond them is
    /// ignored, the file then opens as plain nodes. Far above real projects.
    static let maxPayloadLength = 16 * 1024 * 1024
    static let maxModelSize = 64 * 1024 * 1024

    /// `extensionsXml` (a `<Extensions>` element or nil) with `model` as one
    /// `<Extension>`; an earlier embedded model is replaced.
    static func embed(_ model: NodeSetProjectModel, into extensionsXml: String?) -> String? {
        guard let payload = encode(model) else { return extensionsXml }
        let extensionXml = "<Extension><\(elementName) xmlns=\"\(namespaceUri)\" Version=\"\(model.formatVersion)\" Encoding=\"zlib-base64\">\(payload)</\(elementName)></Extension>"
        let rest = removingEmbedded(from: extensionsXml)
        guard let rest, let close = rest.range(of: "</Extensions>", options: .backwards) else {
            return "<Extensions>\(extensionXml)</Extensions>"
        }
        return rest.replacingCharacters(in: close, with: extensionXml + "</Extensions>")
    }

    /// The embedded model (nil if none or unreadable) and the remaining
    /// `<Extensions>` content (nil when nothing else is left).
    static func extract(from extensionsXml: String?) -> (model: NodeSetProjectModel?, remainingExtensions: String?) {
        guard let extensionsXml, extensionsXml.contains(elementName) else { return (nil, extensionsXml) }
        var model: NodeSetProjectModel?
        if let start = extensionsXml.range(of: "<\(elementName)"),
           let openEnd = extensionsXml[start.upperBound...].range(of: ">"),
           let close = extensionsXml[openEnd.upperBound...].range(of: "</\(elementName)>") {
            let payload = extensionsXml[openEnd.upperBound..<close.lowerBound]
            model = decode(String(payload).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return (model, removingEmbedded(from: extensionsXml))
    }

    /// Ids of the nodes the elements of `model` were exported as, plus the
    /// standard children the exporter derived from them (arguments, enum
    /// strings, encodings). Nil when the nodes no longer match the model
    /// (file changed by another tool): then the model must not be used.
    @MainActor
    static func loweredNodes(of model: NodeSetProjectModel, in nodes: [EditableNode]) -> Set<UUID>? {
        guard model.formatVersion <= NodeSetProjectModel.currentFormatVersion,
              !model.exportedNodes.isEmpty || isEmptyModel(model) else { return nil }
        var byNodeId: [String: EditableNode] = [:]
        for node in nodes where byNodeId[node.nodeId] == nil { byNodeId[node.nodeId] = node }
        var result = Set<UUID>()
        for (nodeId, browseName) in model.exportedNodes {
            guard let node = byNodeId[nodeId], node.browseName == browseName else { return nil }
            result.insert(node.id)
        }
        let owners = Set(model.exportedNodes.keys)
        for node in nodes where NodeSetDerivedKind(browseName: node.browseName) != nil || isDerivedEncoding(node) {
            let ownerIds = [node.parentNodeId] + node.references.filter { !$0.isForward }.map(\.targetNodeId)
            if ownerIds.contains(where: owners.contains) { result.insert(node.id) }
        }
        return result
    }

    private static func isEmptyModel(_ model: NodeSetProjectModel) -> Bool {
        model.structures.isEmpty && model.enumerations.isEmpty && model.optionSets.isEmpty && model.eventTypes.isEmpty
            && model.alarmTypes.isEmpty && model.stateMachines.isEmpty && model.programs.isEmpty
            && model.interfaces.isEmpty
    }

    @MainActor
    private static func isDerivedEncoding(_ node: EditableNode) -> Bool {
        let (ns, name) = NodeSetXML.splitBrowseName(node.browseName)
        return ns == 0 && (name == "Default XML" || name == "Default JSON")
    }

    // Encoding

    static func encode(_ model: NodeSetProjectModel) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let json = try? encoder.encode(model),
              let compressed = try? (json as NSData).compressed(using: .zlib) else { return nil }
        return (compressed as Data).base64EncodedString()
    }

    static func decode(_ payload: String) -> NodeSetProjectModel? {
        guard payload.utf8.count <= maxPayloadLength,
              let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters),
              let json = inflate(data, limit: maxModelSize) else { return nil }
        return try? JSONDecoder().decode(NodeSetProjectModel.self, from: json)
    }

    private struct SizeLimitExceeded: Error {}

    /// zlib (raw deflate, as written by `NSData.compressed(using: .zlib)`)
    /// decompressed in chunks; nil when corrupt or larger than `limit`, so a
    /// small crafted payload cannot allocate gigabytes.
    static func inflate(_ data: Data, limit: Int) -> Data? {
        var output = Data()
        do {
            let filter = try OutputFilter(.decompress, using: .zlib) { chunk in
                guard let chunk else { return }
                guard output.count + chunk.count <= limit else { throw SizeLimitExceeded() }
                output.append(chunk)
            }
            try filter.write(data)
            try filter.finalize()
        } catch {
            return nil
        }
        return output
    }

    /// `extensionsXml` without the embedded `<Extension>`; nil when empty.
    private static func removingEmbedded(from extensionsXml: String?) -> String? {
        guard var xml = extensionsXml else { return nil }
        let pattern = "<Extension>\\s*<\(elementName)[\\s\\S]*?</\(elementName)>\\s*</Extension>"
        while let range = xml.range(of: pattern, options: .regularExpression) {
            xml.removeSubrange(range)
        }
        let trimmed = xml.trimmingCharacters(in: .whitespacesAndNewlines)
        let empty = trimmed.range(of: "^<Extensions(\\s[^>]*)?(/>|>\\s*</Extensions>)$", options: .regularExpression) != nil
        return empty || trimmed.isEmpty ? nil : xml
    }
}
