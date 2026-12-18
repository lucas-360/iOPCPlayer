//
//  CrossServerCompareView.swift
//  OPC_player
//
//  "Compare on Other Servers": the item's browse path (with namespace URIs)
//  is resolved on every other connection via TranslateBrowsePath, and the
//  values are shown side by side (line 1 vs. line 2, primary vs. redundant)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

/// Browse paths across servers whose namespace indices may differ.
@MainActor
enum CrossServerPathResolver {
    /// One browse name, its namespace given by URI.
    nonisolated struct Segment: Equatable, Sendable {
        var namespaceUri: String
        var name: String
    }

    /// Where a path starts and its names below that node.
    nonisolated struct BrowsePath: Equatable, Sendable {
        var start: OPCUANodeId
        var segments: [Segment]

        var text: String { "/" + segments.map(\.name).joined(separator: "/") }
    }

    enum Match: Equatable {
        /// Same browse path below Objects (or Root).
        case browsePath
        /// No path match, but the same node id (nsu form) exists.
        case sameNodeId
    }

    static let maxDepth = 32

    /// `"2:Name"` -> (2, "Name"); no prefix is namespace 0.
    nonisolated static func qualifiedName(from text: String) -> OPCUAQualifiedName {
        if let colon = text.firstIndex(of: ":"), let index = UInt16(text[..<colon]) {
            return OPCUAQualifiedName(namespaceIndex: index, name: String(text[text.index(after: colon)...]))
        }
        return OPCUAQualifiedName(namespaceIndex: 0, name: text)
    }

    /// Browse names for the target table; nil when a namespace is not there.
    nonisolated static func qualifiedNames(_ segments: [Segment], namespaces: [String]) -> [OPCUAQualifiedName]? {
        var names: [OPCUAQualifiedName] = []
        for segment in segments {
            let index: UInt16?
            if segment.namespaceUri == WorkspaceNodeResolver.standardNamespace {
                index = 0
            } else {
                index = namespaces.firstIndex(of: segment.namespaceUri).flatMap { UInt16(exactly: $0) }
            }
            guard let index else { return nil }
            names.append(OPCUAQualifiedName(namespaceIndex: index, name: segment.name))
        }
        return names
    }

    /// The node's path up to Objects (or Root), by inverse hierarchical references.
    static func browsePath(of nodeId: OPCUANodeId, on service: OPCUAService) async throws -> BrowsePath {
        let namespaces = service.namespaceArray
        func segment(_ browseName: String) -> Segment {
            let name = qualifiedName(from: browseName)
            let uri = Int(name.namespaceIndex) < namespaces.count ? namespaces[Int(name.namespaceIndex)]
                : (name.namespaceIndex == 0 ? WorkspaceNodeResolver.standardNamespace : "")
            return Segment(namespaceUri: uri, name: name.name)
        }
        let info = try await service.readNodeInfo(of: nodeId)
        var segments = [segment(info.browseName)]
        var current = nodeId
        var visited: Set<OPCUANodeId> = [nodeId]
        for _ in 0..<maxDepth {
            let parents = try await service.browse(current, referenceType: OPCUANodeId(numericId: 33),
                                                   direction: .inverse, limit: 16)
            let candidates = parents.filter { !visited.contains($0.nodeId) }
            guard let parent = candidates.first(where: { $0.nodeId == .objects || $0.nodeId == .root })
                    ?? candidates.first else { break }
            if parent.nodeId == .objects || parent.nodeId == .root {
                return BrowsePath(start: parent.nodeId, segments: segments)
            }
            segments.insert(segment(parent.browseName), at: 0)
            visited.insert(parent.nodeId)
            current = parent.nodeId
        }
        throw OPCUAError.browseFailed(String(localized: "The node has no browse path from the Objects folder."))
    }

    /// The node on `target`: by browse path first, then by the same node id.
    static func resolve(_ path: BrowsePath?, sourceNode: OPCUANodeId, sourceNamespaces: [String],
                        on target: OPCUAService) async -> Result<(OPCUANodeId, Match), OPCUAError> {
        var problem = String(localized: "Not found")
        if let path {
            if let names = qualifiedNames(path.segments, namespaces: target.namespaceArray) {
                do {
                    if let node = try await target.translateBrowsePath(start: path.start, segments: names).last {
                        return .success((node, .browsePath))
                    }
                } catch {
                    problem = error.localizedDescription
                }
            } else {
                problem = String(localized: "A namespace of the path is not on this server")
            }
        }
        // Twin lines often share their node ids; check that it exists.
        let text = sourceNode.expandedString(namespaces: sourceNamespaces)
        if case .resolved(let node) = WorkspaceNodeResolver.resolve(text, namespaces: target.namespaceArray),
           let value = try? await target.readValue(of: node), !Self.isUnknownNode(value.status) {
            return .success((node, .sameNodeId))
        }
        return .failure(.browseFailed(problem))
    }

    nonisolated static func isUnknownNode(_ status: OPCUAStatusCode) -> Bool {
        let code = status.code & 0xFFFF_0000
        return code == 0x8034_0000 || code == 0x8033_0000   // BadNodeIdUnknown, BadNodeIdInvalid
    }
}

/// Values of the same node on all connections, read once a second.
struct CrossServerCompareView: View {
    let source: ServerConnection
    let item: OPCUAMonitoredItem

    @Environment(ConnectionPool.self) private var pool
    @Environment(\.dismiss) private var dismiss
    @State private var path: CrossServerPathResolver.BrowsePath?
    @State private var pathProblem: String?
    @State private var entries: [Entry] = []
    @State private var isResolving = true

    struct Entry: Identifiable {
        let id: UUID
        let serverName: String
        var nodeId: OPCUANodeId?
        var match: CrossServerPathResolver.Match?
        var problem: String?
        var value: OPCUADataValue?
        let isSource: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            header
            if isResolving {
                ProgressView(String(localized: "Resolving the browse path on the other servers…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(entries) {
                    TableColumn("Server") { entry in
                        Text(verbatim: entry.serverName)
                            .fontWeight(entry.isSource ? .semibold : .regular)
                            .lineLimit(1)
                    }
                    .width(min: 100, ideal: 150)
                    TableColumn("Value") { entry in
                        if let problem = entry.problem {
                            Text(verbatim: problem).foregroundStyle(.secondary).lineLimit(2)
                                .help(Text(verbatim: problem))
                        } else {
                            Text(verbatim: entry.value.map { describe($0, on: entry.id) } ?? "…")
                                .monospacedDigit()
                                .foregroundStyle(entry.value?.status.monitorValueColor ?? .primary)
                                .lineLimit(1)
                        }
                    }
                    .width(min: 100, ideal: 160)
                    TableColumn("Status") { entry in
                        if let value = entry.value {
                            DataQualityIndicator(quality: value.status.monitorQuality, showLabel: true)
                                .help(Text(verbatim: value.status.explained))
                        }
                    }
                    .width(min: 70, ideal: 90)
                    TableColumn("Source Time") { entry in
                        Text(verbatim: entry.value?.sourceTimestamp.map { $0.formatted(date: .omitted, time: .standard) } ?? "")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 70, ideal: 90)
                    TableColumn("NodeId") { entry in
                        HStack(spacing: DesignTokens.Spacing.xs) {
                            Text(verbatim: entry.nodeId?.toString() ?? "")
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if entry.match == .sameNodeId {
                                Text("same NodeId")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .help(Text("The browse path did not match; the same NodeId exists on this server"))
                            }
                        }
                    }
                    .width(min: 100, ideal: 180)
                }
            }
            footer
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(minWidth: 680, idealWidth: 760, minHeight: 360, idealHeight: 420)
        .task { await run() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
            Text("Compare \(item.displayName) on Other Servers")
                .font(.title3.weight(.semibold))
                .lineLimit(2)
            if let path {
                Text(verbatim: path.text)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            } else if let pathProblem {
                Text(verbatim: pathProblem)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("Values are read once a second.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button(String(localized: "Monitor on Other Servers")) { monitorOnOthers() }
                .disabled(!entries.contains { !$0.isSource && $0.nodeId != nil })
                .help(Text("Add the matching nodes to the Data Monitor of their servers, so they follow reconnects and appear in the All Servers Monitor"))
            Button(String(localized: "Done")) { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
    }

    /// With the entry's own connection's types (another server's structures
    /// must not be decoded with the active connection's registry).
    private func describe(_ value: OPCUADataValue, on connection: UUID) -> String {
        guard let registry = pool.connections.first(where: { $0.id == connection })?.viewModel.opcuaService.typeRegistry
        else { return value.value.description }
        return registry.describe(value.value.typedValue)
    }

    private var others: [ServerConnection] {
        pool.connections.filter { $0.id != source.id && $0.viewModel.isConnected }
    }

    private func run() async {
        let sourceService = source.viewModel.opcuaService
        do {
            path = try await CrossServerPathResolver.browsePath(of: item.nodeId, on: sourceService)
        } catch {
            pathProblem = error.localizedDescription
        }
        var resolved = [Entry(id: source.id, serverName: ServerNaming.displayName(for: source.viewModel, in: pool),
                              nodeId: item.nodeId, match: nil, problem: nil, value: item.lastValue, isSource: true)]
        let namespaces = sourceService.namespaceArray
        for connection in others {
            let name = ServerNaming.displayName(for: connection.viewModel, in: pool)
            switch await CrossServerPathResolver.resolve(path, sourceNode: item.nodeId, sourceNamespaces: namespaces,
                                                         on: connection.viewModel.opcuaService) {
            case .success(let (node, match)):
                resolved.append(Entry(id: connection.id, serverName: name, nodeId: node, match: match, isSource: false))
            case .failure(let error):
                resolved.append(Entry(id: connection.id, serverName: name, problem: error.localizedDescription,
                                      isSource: false))
            }
        }
        entries = resolved
        isResolving = false
        // Polled while the sheet is open; cancelled with it.
        while !Task.isCancelled {
            await refreshValues()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func refreshValues() async {
        for index in entries.indices {
            guard let node = entries[index].nodeId,
                  let service = pool.connections.first(where: { $0.id == entries[index].id })?.viewModel.opcuaService,
                  service.isConnected else { continue }
            if let value = try? await service.readValue(of: node), index < entries.count {
                entries[index].value = value
            }
        }
    }

    private func monitorOnOthers() {
        for entry in entries where !entry.isSource {
            guard let node = entry.nodeId,
                  let viewModel = pool.connections.first(where: { $0.id == entry.id })?.viewModel else { continue }
            Task {
                let result = await viewModel.monitorNodes([MonitorRequest(nodeId: node, displayName: item.displayName)])
                if !result.failed.isEmpty {
                    ToastManager.shared.warning(String(localized: "Not monitored on \(entry.serverName)"),
                                                message: result.failed.joined(separator: ", "))
                }
            }
        }
    }
}
