//
//  CrossServerTrendLayoutTests.swift
//  OPC_playerTests
//
//  The trend pane of the All Servers Monitor opens and closes with the
//  selection: the split view has to follow the pane's changing limits.
//

import XCTest
import SwiftUI
import AppKit
@testable import OPC_player

@Observable @MainActor
private final class TrendSelection {
    var hasSelection = false
}

/// The window's split view with the monitor's limits, plain colors as content.
private struct TrendSplit: View {
    let selection: TrendSelection

    var body: some View {
        VSplitView {
            Color.clear
                .frame(minHeight: CrossServerTrendMetrics.tableMinHeight)
            Color.clear
                .frame(minHeight: CrossServerTrendMetrics.minHeight(hasSelection: selection.hasSelection),
                       idealHeight: CrossServerTrendMetrics.idealHeight(hasSelection: selection.hasSelection),
                       maxHeight: CrossServerTrendMetrics.maxHeight(hasSelection: selection.hasSelection))
        }
    }
}

@MainActor
final class CrossServerTrendLayoutTests: XCTestCase {

    private func splitView(in view: NSView) -> NSSplitView? {
        if let split = view as? NSSplitView { return split }
        for subview in view.subviews {
            if let split = splitView(in: subview) { return split }
        }
        return nil
    }

    /// Height of the trend pane once the layout settled.
    private func trendHeight(_ split: NSSplitView, window: NSWindow) async throws -> CGFloat {
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()
        }
        return try XCTUnwrap(split.arrangedSubviews.last).frame.height
    }

    func test_minimumWindow_trendPaneFollowsTheSelection() async throws {
        let selection = TrendSelection()
        let host = NSHostingView(rootView: TrendSplit(selection: selection))
        // The monitor window's minimum size.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.layoutIfNeeded()
        let split = try XCTUnwrap(splitView(in: host), "The pane split is an AppKit split view")
        let slim = CrossServerTrendMetrics.maxHeight(hasSelection: false)
        let open = CrossServerTrendMetrics.minHeight(hasSelection: true)

        let initial = try await trendHeight(split, window: window)
        XCTAssertLessThanOrEqual(initial, slim, "Without a selection only the slim bar")

        selection.hasSelection = true
        let selected = try await trendHeight(split, window: window)
        XCTAssertGreaterThanOrEqual(selected, open, "Selecting a row opens the chart at once")
        let table = try XCTUnwrap(split.arrangedSubviews.first).frame.height
        XCTAssertGreaterThanOrEqual(table, CrossServerTrendMetrics.tableMinHeight, "The table keeps its minimum")

        selection.hasSelection = false
        let cleared = try await trendHeight(split, window: window)
        XCTAssertLessThanOrEqual(cleared, slim, "Clearing the selection gives the room back to the table")

        selection.hasSelection = true
        let again = try await trendHeight(split, window: window)
        XCTAssertGreaterThanOrEqual(again, open)
    }
}
