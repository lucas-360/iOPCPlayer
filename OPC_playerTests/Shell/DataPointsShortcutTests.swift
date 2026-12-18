//
//  DataPointsShortcutTests.swift
//  OPC_playerTests
//
//  ⇧⌘D: Window ▸ Data Points gives the key up wherever a NodeSet editor
//  duplicates with it
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class DataPointsShortcutTests: XCTestCase {
    func test_editorTabsOfTheMainWindow_ownTheKey() {
        XCTAssertTrue(DataPointsShortcut.editorOwnsKey(selectedTab: .nodeSetEditor, keyWindowID: nil))
        XCTAssertTrue(DataPointsShortcut.editorOwnsKey(selectedTab: .professionalEditor, keyWindowID: nil))
    }

    func test_professionalEditorWindow_ownsTheKey_whateverTheMainTab() {
        let editorWindow = "\(WindowID.nodeSetEditor)-AppWindow-1"
        XCTAssertTrue(DataPointsShortcut.editorOwnsKey(selectedTab: .browser, keyWindowID: editorWindow))
    }

    func test_otherWindows_openDataPoints() {
        XCTAssertFalse(DataPointsShortcut.editorOwnsKey(selectedTab: .browser, keyWindowID: nil))
        XCTAssertFalse(DataPointsShortcut.editorOwnsKey(selectedTab: .browser,
                                                        keyWindowID: "\(WindowID.monitor)-AppWindow-1"))
    }
}
