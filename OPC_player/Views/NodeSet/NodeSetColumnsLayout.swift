//
//  NodeSetColumnsLayout.swift
//  OPC_player
//
//  Sidebar, node list and detail of the NodeSet Browser and NodeSet Editor.
//  Author: Lucas Abdulwahed
//

import SwiftUI

/// When the NodeSet columns stack (kept apart from the generic view so the
/// geometry closure needs nothing from it).
nonisolated enum NodeSetColumnsMetrics {
    static let sidebarMinWidth: CGFloat = 150
    /// Node ids, display names and data types need about this much to stay on
    /// one line (German labels included).
    static let nodeListMinWidth: CGFloat = 260
    static let detailMinWidth: CGFloat = 320

    /// Stacked minimums. With the Data Monitor docked at the side the content
    /// keeps only 360 pt, and both stacked columns plus the divider must fit
    /// into that. Rows shorten ids and names in the middle on one line, so
    /// the narrower list stays readable.
    static let stackedListMinWidth: CGFloat = 189
    static let stackedDetailMinWidth: CGFloat = 170
    static let stackedWidth: CGFloat = stackedListMinWidth + stackedDetailMinWidth + 1

    /// Minimum widths of the side by side columns plus the dividers. At the
    /// minimum window size with the app sidebar shown the columns stack, so
    /// the node list is not squeezed to a width that breaks ids mid-word.
    static let sideBySideWidth: CGFloat = sidebarMinWidth + nodeListMinWidth + detailMinWidth + 2

    static func stacks(forWidth width: CGFloat) -> Bool {
        width < sideBySideWidth
    }
}

/// Three columns side by side when the content area is wide enough. When it
/// is narrower (minimum window size, Data Monitor docked at the side, wide
/// app sidebar) the sidebar sits above the node list in one column, so every
/// column keeps a usable width instead of the detail being cut off.
///
/// A plain split view, not a nested NavigationSplitView: inside the main
/// window's detail column the nested one collapsed its first column and
/// misplaced the list header at the minimum window size.
struct NodeSetColumnsLayout<Sidebar: View, NodeList: View, Detail: View>: View {
    private let sidebar: Sidebar
    private let nodeList: NodeList
    private let detail: Detail

    @State private var isStacked = false

    init(@ViewBuilder sidebar: () -> Sidebar,
         @ViewBuilder nodeList: () -> NodeList,
         @ViewBuilder detail: () -> Detail) {
        self.sidebar = sidebar()
        self.nodeList = nodeList()
        self.detail = detail()
    }

    var body: some View {
        HSplitView {
            if isStacked {
                VSplitView {
                    sidebar
                        .frame(minHeight: 120, idealHeight: 220, maxHeight: .infinity)
                    nodeList
                        .frame(minHeight: 200, maxHeight: .infinity, alignment: .top)
                }
                .frame(minWidth: NodeSetColumnsMetrics.stackedListMinWidth, idealWidth: 280, maxWidth: 400, maxHeight: .infinity)
            } else {
                sidebar
                    .frame(minWidth: NodeSetColumnsMetrics.sidebarMinWidth, idealWidth: 200, maxWidth: 300, maxHeight: .infinity)
                nodeList
                    .frame(minWidth: NodeSetColumnsMetrics.nodeListMinWidth, idealWidth: 300, maxWidth: 460,
                           maxHeight: .infinity, alignment: .top)
            }
            detail
                .frame(minWidth: isStacked ? NodeSetColumnsMetrics.stackedDetailMinWidth : NodeSetColumnsMetrics.detailMinWidth, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
        }
        // The flexible frame takes the offered width whatever the columns
        // need, so the measurement below sees the space actually available.
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: Bool.self) { proxy in
            NodeSetColumnsMetrics.stacks(forWidth: proxy.size.width)
        } action: { stacked in
            isStacked = stacked
        }
    }
}
