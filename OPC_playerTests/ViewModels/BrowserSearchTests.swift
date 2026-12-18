//
//  BrowserSearchTests.swift
//  OPC_playerTests
//
//  Browser logic without a server: BrowsePath text, tree merge on refresh,
//  the tree filter, History/Recents rebinding, value prefill text and
//  address bar input cleanup.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class BrowserSearchTests: XCTestCase {

    // BrowsePath text

    func test_browsePath_parsesNamespacesAndEscapes() throws {
        let segments = try XCTUnwrap(BrowsePathText.parse("/Objects/2:Line1/Motor&/Drive/ 3:Speed "))
        XCTAssertEqual(segments, [
            .init(namespaceIndex: nil, name: "Objects"),
            .init(namespaceIndex: 2, name: "Line1"),
            .init(namespaceIndex: nil, name: "Motor/Drive"),
            .init(namespaceIndex: 3, name: "Speed"),
        ])
        XCTAssertNil(BrowsePathText.parse("/"))
        XCTAssertNil(BrowsePathText.parse("/Objects/Bad&"), "Dangling escape")
    }

    func test_browsePath_escapeRoundTrips() throws {
        for browseName in ["2:Line/1", "Plain", "A&B", "Foo:Bar", "12:Name:Part"] {
            let text = "/" + BrowsePathText.escape(browseName)
            let segment = try XCTUnwrap(BrowsePathText.parse(text)?.first)
            let rebuilt = segment.namespaceIndex.map { "\($0):\(segment.name)" } ?? segment.name
            XCTAssertEqual(rebuilt, browseName, text)
        }
    }

    func test_browsePath_textOfNode() {
        let objects = TestNodeFactory.makeBrowseTreeNode(nodeId: .objects, browseName: "Objects", displayName: "Objects")
        let line = TestNodeFactory.makeBrowseTreeNode(browseName: "2:Line/A", displayName: "Line")
        line.parent = objects
        XCTAssertEqual(BrowsePathText.text(for: line), "/Objects/2:Line&/A")
    }

    func test_looksLikePath() {
        XCTAssertTrue(BrowsePathText.looksLikePath("/Objects/Server"))
        XCTAssertTrue(BrowsePathText.looksLikePath("Objects/Server"))
        XCTAssertFalse(BrowsePathText.looksLikePath("ns=2;s=Line/Motor"), "String NodeIds may contain slashes")
        XCTAssertFalse(BrowsePathText.looksLikePath("nsu=http://example.com/ns/;i=5"))
        XCTAssertFalse(BrowsePathText.looksLikePath("i=85"))
    }

    func test_browsePath_matchesBrowseNameThenDisplayName() {
        let refs = [
            reference(1, browseName: "2:Motor", displayName: "Motor (Line 1)"),
            reference(2, browseName: "3:Motor", displayName: "Motor"),
            reference(3, browseName: "Pump", displayName: "Main Pump"),
        ]
        func match(_ ns: UInt16?, _ name: String) -> OPCUANodeId? {
            BrowsePathText.match(.init(namespaceIndex: ns, name: name), in: refs,
                                 browseName: \.browseName, displayName: \.displayName)?.nodeId
        }
        XCTAssertEqual(match(3, "Motor"), OPCUANodeId(namespaceIndex: 1, numericId: 2))
        XCTAssertEqual(match(nil, "Motor"), OPCUANodeId(namespaceIndex: 1, numericId: 1))
        XCTAssertEqual(match(nil, "Main Pump"), OPCUANodeId(namespaceIndex: 1, numericId: 3))
        XCTAssertNil(match(4, "Motor"))
    }

    // Tree merge (refresh keeps expansion and identity)

    func test_merge_reusesNodesAndKeepsSubtrees() {
        let parent = TestNodeFactory.makeBrowseTreeNode(displayName: "Parent")
        let keep = reference(1, browseName: "1:Keep", displayName: "Keep")
        keep.isExpanded = true
        keep.isLoaded = true
        let grandChild = TestNodeFactory.makeBrowseTreeNode(displayName: "Grand")
        keep.children = [grandChild]
        grandChild.parent = keep
        let gone = reference(2, browseName: "1:Gone", displayName: "Gone")
        let renamed = reference(3, browseName: "1:Old", displayName: "Old")
        renamed.isExpanded = true
        renamed.children = [TestNodeFactory.makeBrowseTreeNode(displayName: "Kept child")]

        let merged = BrowseViewModel.merge(fresh: [
            reference(1, browseName: "1:Keep", displayName: "Keep"),
            reference(3, browseName: "1:New", displayName: "New"),
            reference(4, browseName: "1:Added", displayName: "Added"),
            reference(1, browseName: "1:Keep", displayName: "Keep"),   // second reference to the same node
        ], into: [keep, gone, renamed], parent: parent)

        XCTAssertEqual(merged.map(\.displayName), ["Keep", "New", "Added"])
        XCTAssertTrue(merged[0] === keep, "Unchanged node keeps its identity")
        XCTAssertTrue(keep.isExpanded && keep.isLoaded)
        XCTAssertTrue(keep.children.first === grandChild)
        XCTAssertTrue(merged[0].parent === parent)
        XCTAssertFalse(merged[1] === renamed, "Renamed node is new")
        XCTAssertTrue(merged[1].isExpanded, "…but keeps its expansion")
        XCTAssertEqual(merged[1].children.first?.displayName, "Kept child")
        XCTAssertTrue(merged[1].children.first?.parent === merged[1])
    }

    // Tree filter

    func test_filter_classesCombineWithOr() throws {
        let root = TestNodeFactory.makeBrowseTreeNode(displayName: "Root")
        let variable = TestNodeFactory.makeVariableNode(displayName: "Temperature")
        let method = TestNodeFactory.makeMethodNode(displayName: "Start")
        let folder = TestNodeFactory.makeBrowseTreeNode(nodeId: OPCUANodeId(numericId: 300), displayName: "Empty")
        root.children = [variable, method, folder]
        root.children.forEach { $0.parent = root }

        let both = try XCTUnwrap(ImprovedNodeBrowserView.filterMatches(in: [root], text: "",
                                                                       classes: [.variable, .method]))
        XCTAssertEqual(both, [root.id, variable.id, method.id], "Variables + Methods shows both, not nothing")

        let text = try XCTUnwrap(ImprovedNodeBrowserView.filterMatches(in: [root], text: "temp", classes: nil))
        XCTAssertEqual(text, [root.id, variable.id], "Matches plus ancestors")

        let combined = try XCTUnwrap(ImprovedNodeBrowserView.filterMatches(in: [root], text: "start",
                                                                           classes: [.variable]))
        XCTAssertTrue(combined.isEmpty, "Text and class filter both apply")
        XCTAssertNil(ImprovedNodeBrowserView.filterMatches(in: [root], text: "  ", classes: nil))
    }

    func test_treeHits_deduplicateNodeIds() {
        let shared = OPCUANodeId(namespaceIndex: 2, numericId: 7)
        let rootCopy = TestNodeFactory.makeBrowseTreeNode(nodeId: shared, displayName: "Pump")
        let folder = TestNodeFactory.makeBrowseTreeNode(nodeId: .objects, displayName: "Objects")
        let nested = TestNodeFactory.makeBrowseTreeNode(nodeId: shared, displayName: "Pump")
        nested.parent = folder
        folder.children = [nested]
        let hits = NodeSearchMatcher.treeHits(in: [rootCopy, folder], query: "pump", classes: nil, limit: 10)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.treeRowId, rootCopy.id)
    }

    // History / Recents after a refresh

    func test_rebind_replacesDetachedEntriesAndKeepsTreeNodes() {
        let main = TestEnvironment.mainViewModel()
        let root = TestNodeFactory.makeBrowseTreeNode(nodeId: OPCUANodeId(numericId: 500), displayName: "Root")
        let child = TestNodeFactory.makeVariableNode()
        child.parent = root
        root.children = [child]
        main.rootNodes = [root]

        // An old instance of `child` (as after a reload) and one of a node that is gone.
        let oldChild = TestNodeFactory.makeVariableNode()
        let oldParent = TestNodeFactory.makeBrowseTreeNode(nodeId: OPCUANodeId(numericId: 600), displayName: "Old")
        let removed = TestNodeFactory.makeVariableNode(nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 9999),
                                                       displayName: "Removed")
        removed.parent = oldParent
        oldParent.children = [removed, TestNodeFactory.makeVariableNode(displayName: "Sibling")]
        main.browseHistory = [root, oldChild, removed]
        main.recentNodes = [removed]
        main.selectedNode = oldChild

        main.browseVM.rebindReferences()

        XCTAssertTrue(main.browseHistory[0] === root)
        XCTAssertTrue(main.browseHistory[1] === child, "Same NodeId: the tree's node")
        XCTAssertFalse(main.browseHistory[2] === removed, "Gone node: a light copy")
        XCTAssertNil(main.browseHistory[2].parent)
        XCTAssertTrue(main.browseHistory[2].children.isEmpty)
        XCTAssertEqual(main.browseHistory[2].nodeId, removed.nodeId)
        XCTAssertTrue(main.recentNodes[0] === main.browseHistory[2])
        XCTAssertTrue(main.selectedNode === child)
    }

    func test_forgetNode_dropsSelectionHistoryAndRecents() {
        let main = TestEnvironment.mainViewModel()
        let a = TestNodeFactory.makeVariableNode(nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 1), displayName: "A")
        let b = TestNodeFactory.makeVariableNode(nodeId: OPCUANodeId(namespaceIndex: 2, numericId: 2), displayName: "B")
        main.browseHistory = [a, b]
        main.historyIndex = 1
        main.recentNodes = [b, a]
        main.selectedNode = b

        main.browseVM.forgetNode(b.nodeId)

        XCTAssertNil(main.selectedNode)
        XCTAssertEqual(main.browseHistory.map(\.nodeId), [a.nodeId])
        XCTAssertEqual(main.historyIndex, 0)
        XCTAssertEqual(main.recentNodes.map(\.nodeId), [a.nodeId])
    }

    // Value prefill text

    func test_valueEditText_parsesBack() throws {
        let date = Date(timeIntervalSince1970: 1_760_000_000.25)
        let cases: [(VariantValue, UInt8)] = [
            (.boolean(true), 1), (.int32(-42), 6), (.uint64(.max), 9), (.double(12.5), 11),
            (.float(0.1), 10), (.string("a, b"), 12), (.dateTime(date), 13),
            (.byteString(Data([0x00, 0xAB, 0xFF])), 15), (.statusCode(0x80340000), 19),
        ]
        for (value, type) in cases {
            let text = try XCTUnwrap(ValueEditText.text(for: value), "\(value)")
            let parsed = try OPCUAValueParser.parse(text, builtinType: type)
            XCTAssertEqual(parsed.description, value.description, text)
        }
        let array = try XCTUnwrap(ValueEditText.text(for: .array([.int32(1), .int32(2), .int32(3)])))
        XCTAssertEqual(array, "1; 2; 3")
        XCTAssertEqual(try OPCUAValueParser.parseArray(array, builtinType: 6).count, 3)
        XCTAssertNil(ValueEditText.text(for: .array([.string("a;b")])), "Separator inside an element")
        XCTAssertNil(ValueEditText.text(for: .byteString(Data(count: ValueEditText.maxByteStringLength + 1))))
    }

    // Address bar input

    func test_addressBar_cleansPastedText() {
        XCTAssertEqual(AddressBarView.cleaned("  \"ns=2;s=Pump\"\n"), "ns=2;s=Pump")
        XCTAssertEqual(AddressBarView.cleaned("“i=85”"), "i=85")
        XCTAssertEqual(AddressBarView.cleaned("'/Objects/Server'"), "/Objects/Server")
    }

    /// Return on plain names opens the first suggestion; NodeId-like text
    /// (also invalid) keeps the NodeId handling and its error.
    func test_addressBar_tellsNodeIdsFromNames() {
        XCTAssertTrue(AddressBarView.looksLikeNodeId("ns=2;s=Pump"))
        XCTAssertTrue(AddressBarView.looksLikeNodeId("NSU=urn:x;i=5"))
        XCTAssertTrue(AddressBarView.looksLikeNodeId("i=85"))
        XCTAssertTrue(AddressBarView.looksLikeNodeId("ns=2;s="), "Invalid, but meant as a NodeId")
        XCTAssertFalse(AddressBarView.looksLikeNodeId("Temp"))
        XCTAssertFalse(AddressBarView.looksLikeNodeId("Server Status"))
    }

    // Helpers

    /// A fresh node as built from a browse result.
    private func reference(_ id: UInt32, browseName: String, displayName: String,
                           nodeClass: OPCUANodeClass = .object) -> BrowseTreeNode {
        BrowseTreeNode(nodeId: OPCUANodeId(namespaceIndex: 1, numericId: id), browseName: browseName,
                       displayName: displayName, nodeClass: nodeClass)
    }
}
