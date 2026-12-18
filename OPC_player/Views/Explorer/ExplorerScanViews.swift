//
//  ExplorerScanViews.swift
//  OPC_player
//
//  Scan status and scan options shared by the explorer windows
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import AppKit
import SwiftUI

/// Why a scan does not cover everything below its root.
enum ExplorerScanIssue: Identifiable, Equatable {
    case nodeLimit(Int)
    case cancelled
    case interrupted
    case itemLimit
    case failed(Int)
    case depthLimited(Int)
    case truncated(Int)

    var id: String {
        switch self {
        case .nodeLimit: return "nodeLimit"
        case .cancelled: return "cancelled"
        case .interrupted: return "interrupted"
        case .itemLimit: return "itemLimit"
        case .failed: return "failed"
        case .depthLimited: return "depthLimited"
        case .truncated: return "truncated"
        }
    }

    var message: String {
        switch self {
        case .nodeLimit(let limit):
            return String(localized: "The scan stopped at its limit of \(limit) browsed nodes.")
        case .cancelled:
            return String(localized: "The scan was stopped before it was complete.")
        case .interrupted:
            return String(localized: "The connection was lost during the scan. It continues after the reconnect.")
        case .itemLimit:
            return String(localized: "The address space has more nodes than the scan can keep. Scan a smaller subtree.")
        case .failed(let count):
            return String(localized: "\(count) nodes could not be browsed; their children are missing.")
        case .depthLimited(let count):
            return String(localized: "\(count) nodes lie below the depth limit and were not browsed.")
        case .truncated(let count):
            return String(localized: "\(count) nodes have more children than the scan reads per node.")
        }
    }

    /// Every gap of a scan that is not running, most important first.
    @MainActor
    static func issues(of crawler: AddressSpaceCrawler) -> [ExplorerScanIssue] {
        guard crawler.hasStarted, !crawler.isRunning else { return [] }
        var issues: [ExplorerScanIssue] = []
        switch crawler.stopReason {
        case .nodeLimit?: issues.append(.nodeLimit(crawler.options.maxNodes))
        case .cancelled?: issues.append(.cancelled)
        case .interrupted?: issues.append(.interrupted)
        case .itemLimit?: issues.append(.itemLimit)
        case nil: break
        }
        if !crawler.failedNodes.isEmpty { issues.append(.failed(crawler.failedNodes.count)) }
        if crawler.depthLimitedCount > 0 { issues.append(.depthLimited(crawler.depthLimitedCount)) }
        if crawler.truncatedNodeCount > 0 { issues.append(.truncated(crawler.truncatedNodeCount)) }
        return issues
    }
}

/// Compact "Scan incomplete" menu with the reasons and what can be done.
struct ExplorerScanIssuesMenu: View {
    let context: ExplorerConnectionContext

    var body: some View {
        let crawler = context.crawler
        let issues = ExplorerScanIssue.issues(of: crawler)
        if !issues.isEmpty {
            Menu {
                ForEach(issues) { issue in
                    Text(verbatim: issue.message)
                }
                Divider()
                if crawler.canResume {
                    Button("Continue Scan", systemImage: "play.circle") {
                        let extra = crawler.stopReason == .nodeLimit ? crawler.options.maxNodes : 0
                        context.resumeScan(extraNodes: extra)
                    }
                }
                if !crawler.failedNodes.isEmpty || crawler.depthLimitedCount > 0 {
                    Button(crawler.depthLimitedCount > 0 ? "Retry and Scan Deeper" : "Retry Failed Nodes",
                           systemImage: "arrow.clockwise") {
                        context.retryFailedNodes(deeper: crawler.depthLimitedCount > 0 ? 4 : 0)
                    }
                }
                if !crawler.failedNodes.isEmpty {
                    Button("Copy Failed NodeIds", systemImage: "doc.on.doc") {
                        let text = crawler.failedNodes.map { "\($0.key)\t\($0.value)" }.sorted().joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                }
            } label: {
                Label("Scan incomplete", systemImage: "exclamationmark.triangle.fill")
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .foregroundStyle(.orange)
            .help(issues.map(\.message).joined(separator: "\n"))
            .accessibilityLabel(Text("Scan incomplete"))
            .accessibilityHint(Text(verbatim: issues.map(\.message).joined(separator: " ")))
        }
    }
}

/// Start node and limits of the shared scan.
struct ExplorerScanOptionsView: View {
    let context: ExplorerConnectionContext
    let kind: ExplorerWindowKind
    let namespaces: [String]

    @Environment(\.dismiss) private var dismiss
    @AppStorage(AddressSpaceCrawler.Options.maxNodesKey) private var maxNodes = AddressSpaceCrawler.Options.defaultMaxNodes
    @AppStorage(AddressSpaceCrawler.Options.maxDepthKey) private var maxDepth = AddressSpaceCrawler.Options.defaultMaxDepth
    @State private var rootText = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            Text("Scan Options")
                .font(.headline)

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("Start Node")
                    .font(.subheadline.weight(.medium))
                HStack {
                    TextField("NodeId", text: $rootText, prompt: Text(verbatim: "i=85"))
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .accessibilityLabel(Text("Start node of the scan"))
                        .onSubmit(apply)
                    Button("Objects") { rootText = OPCUANodeId.objects.toString() }
                        .help("Scan everything below the Objects folder")
                }
                Text("Enter a NodeId such as ns=3;s=PLC_1, or drop a node from the browser on the scan bar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let error {
                    Text(verbatim: error)
                        .font(.caption)
                        .foregroundStyle(Color.statusError)
                }
            }

            Grid(alignment: .leading, horizontalSpacing: DesignTokens.Spacing.md, verticalSpacing: DesignTokens.Spacing.sm) {
                GridRow {
                    Text("Node limit")
                    TextField("Node limit", value: $maxNodes, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                        .accessibilityLabel(Text("Node limit"))
                }
                GridRow {
                    Text("Depth limit")
                    Stepper(value: $maxDepth, in: AddressSpaceCrawler.Options.depthLimitRange) {
                        Text(maxDepth, format: .number)
                            .monospacedDigit()
                    }
                    .accessibilityLabel(Text("Depth limit"))
                    .accessibilityValue(Text(maxDepth, format: .number))
                }
            }
            Text("The node limit counts browsed nodes. A scan that reaches it can be continued.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Scan", action: apply)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(width: 380)
        .onAppear { rootText = context.crawler.options.root.toString() }
    }

    private func apply() {
        maxNodes = min(max(maxNodes, AddressSpaceCrawler.Options.nodeLimitRange.lowerBound),
                       AddressSpaceCrawler.Options.nodeLimitRange.upperBound)
        let text = rootText.trimmingCharacters(in: .whitespacesAndNewlines)
        let root: OPCUANodeId
        if text.isEmpty {
            root = .objects
        } else if let parsed = OPCUANodeId.parse(text, namespaces: namespaces) {
            root = parsed
        } else {
            error = String(localized: "This is not a valid NodeId.")
            return
        }
        error = nil
        dismiss()
        Task { await context.scan(below: root, from: kind) }
    }
}

/// Drop a node from the browser to scan below it.
struct ExplorerRootDropModifier: ViewModifier {
    let context: ExplorerConnectionContext
    let kind: ExplorerWindowKind
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if isTargeted {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: NodeDragPayload.types, isTargeted: $isTargeted) { providers in
                NodeDragPayload.load(providers) { nodes in
                    guard let node = nodes.first,
                          node.opcuaNodeClass == .object || node.opcuaNodeClass == .variable else { return }
                    Task { await context.scan(below: node.nodeId, name: node.displayName, from: kind) }
                }
            }
    }
}

extension View {
    /// Dropping a node starts a scan below it.
    func explorerRootDrop(_ context: ExplorerConnectionContext, kind: ExplorerWindowKind) -> some View {
        modifier(ExplorerRootDropModifier(context: context, kind: kind))
    }
}
