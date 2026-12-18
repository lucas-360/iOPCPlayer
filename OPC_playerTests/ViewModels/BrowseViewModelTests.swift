//
//  BrowseViewModelTests.swift
//  OPC_playerTests
//
//  Tests for BrowseViewModel navigation history and node management
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
class BrowseViewModelTests: XCTestCase {

    // BrowseTreeNode

    func test_browseTreeNode_initialState() {
        let node = TestNodeFactory.makeBrowseTreeNode(
            displayName: "TestObj",
            nodeClass: .object
        )
        XCTAssertEqual(node.displayName, "TestObj")
        XCTAssertEqual(node.nodeClass, .object)
        XCTAssertTrue(node.children.isEmpty)
        XCTAssertFalse(node.isExpanded)
        XCTAssertFalse(node.isLoaded)
        XCTAssertNil(node.parent)
    }

    func test_browseTreeNode_parentChild() {
        let parent = TestNodeFactory.makeBrowseTreeNode(displayName: "Parent")
        let children = TestNodeFactory.makeChildNodes(parent: parent, count: 3)
        parent.children = children

        XCTAssertEqual(parent.children.count, 3)
        for child in children {
            XCTAssertEqual(child.parent?.nodeId, parent.nodeId)
        }
    }

    func test_browseTreeNode_path() {
        let root = TestNodeFactory.makeBrowseTreeNode(displayName: "Root")
        let child = TestNodeFactory.makeBrowseTreeNode(displayName: "Child")
        child.parent = root
        let grandchild = TestNodeFactory.makeBrowseTreeNode(displayName: "GrandChild")
        grandchild.parent = child

        let path = grandchild.path
        XCTAssertEqual(path.count, 3)
        XCTAssertEqual(path[0].displayName, "Root")
        XCTAssertEqual(path[1].displayName, "Child")
        XCTAssertEqual(path[2].displayName, "GrandChild")
    }

    // History Menu (goToHistory)

    /// Three distinct history entries, current index at the end.
    @MainActor
    private static func makeMainViewModelWithHistory() -> (MainViewModel, [BrowseTreeNode]) {
        let mainVM = TestEnvironment.mainViewModel()
        let nodes = (0..<3).map { i in
            TestNodeFactory.makeBrowseTreeNode(
                nodeId: OPCUANodeId(namespaceIndex: 2, numericId: UInt32(500 + i)),
                displayName: "H\(i)"
            )
        }
        mainVM.browseHistory = nodes
        mainVM.historyIndex = nodes.count - 1
        return (mainVM, nodes)
    }

    /// Regression: with < 10 entries the history menu computed a negative
    /// index and selectNode's prefix(historyIndex + 1) trapped.
    func test_goToHistory_firstOfThree_noCrash_historyUnchanged() async {
        await Task { @MainActor in
            let (mainVM, nodes) = Self.makeMainViewModelWithHistory()
            let ids = nodes.map(\.nodeId)
            await mainVM.browseVM.goToHistory(at: 0)
            XCTAssertEqual(mainVM.browseHistory.map(\.nodeId), ids,
                           "History must be neither truncated nor extended")
            XCTAssertEqual(mainVM.historyIndex, 0)
            XCTAssertTrue(mainVM.selectedNode === nodes[0])
            XCTAssertTrue(mainVM.canGoForward)
            XCTAssertFalse(mainVM.canGoBack)
        }.value
    }

    func test_goToHistory_clampsOutOfRangeIndices() async {
        let result: (low: Int, high: Int, count: Int) = await Task { @MainActor in
            let (mainVM, nodes) = Self.makeMainViewModelWithHistory()
            await mainVM.browseVM.goToHistory(at: -7)   // old menu math for 3 entries
            let low = mainVM.historyIndex
            await mainVM.browseVM.goToHistory(at: 99)
            let high = mainVM.historyIndex
            XCTAssertTrue(mainVM.selectedNode === nodes[2])
            return (low, high, mainVM.browseHistory.count)
        }.value
        XCTAssertEqual(result.low, 0)
        XCTAssertEqual(result.high, 2)
        XCTAssertEqual(result.count, 3)
    }

    func test_goToHistory_emptyHistory_isNoOp() async {
        let result: (index: Int, hasSelection: Bool) = await Task { @MainActor in
            let mainVM = TestEnvironment.mainViewModel()
            await mainVM.browseVM.goToHistory(at: 0)
            return (mainVM.historyIndex, mainVM.selectedNode != nil)
        }.value
        XCTAssertEqual(result.index, -1)
        XCTAssertFalse(result.hasSelection)
    }

    /// selectNode must tolerate a corrupt (negative) historyIndex written by
    /// older view code instead of trapping in prefix(_:).
    func test_selectNode_withNegativeHistoryIndex_doesNotCrash() async {
        let result: (count: Int, index: Int, lastMatches: Bool) = await Task { @MainActor in
            let (mainVM, _) = Self.makeMainViewModelWithHistory()
            mainVM.historyIndex = -7
            let fresh = TestNodeFactory.makeBrowseTreeNode(
                nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 999), displayName: "Fresh")
            await mainVM.browseVM.selectNode(fresh)
            return (mainVM.browseHistory.count,
                    mainVM.historyIndex,
                    mainVM.browseHistory.last === fresh)
        }.value
        XCTAssertTrue(result.lastMatches)
        XCTAssertEqual(result.index, result.count - 1)
        XCTAssertLessThanOrEqual(result.count, BrowseViewModel.maxHistoryCount)
    }

    func test_goBackAndForward_shareHistoryPath() async {
        let result: (afterBack: Int, afterForward: Int, count: Int) = await Task { @MainActor in
            let (mainVM, _) = Self.makeMainViewModelWithHistory()
            await mainVM.browseVM.goBack()
            let afterBack = mainVM.historyIndex
            await mainVM.browseVM.goForward()
            return (afterBack, mainVM.historyIndex, mainVM.browseHistory.count)
        }.value
        XCTAssertEqual(result.afterBack, 1)
        XCTAssertEqual(result.afterForward, 2)
        XCTAssertEqual(result.count, 3)
    }
}
