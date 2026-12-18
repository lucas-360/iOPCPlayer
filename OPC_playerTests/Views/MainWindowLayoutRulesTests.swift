//
//  MainWindowLayoutRulesTests.swift
//  OPC_playerTests
//
//  The docked Data Monitor moves above the content when the side position
//  does not fit, the status bar texts take only the width they need, and a
//  host label is never shown twice next to a server name
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class MainWindowLayoutRulesTests: XCTestCase {
    func test_sidePanel_movesAboveWhenTooNarrow() {
        // 980 pt window: sidebar 250 and node tree 280 leave 450 pt.
        XCTAssertTrue(MonitorPanelPosition.isTooNarrowForSidePanel(detailWidth: 450, wasTooNarrow: false))
        XCTAssertFalse(MonitorPanelPosition.isTooNarrowForSidePanel(detailWidth: 730, wasTooNarrow: true))
        XCTAssertEqual(MonitorPanelPosition.effective(.trailing, panelShown: true, tooNarrow: true), .top)
        XCTAssertEqual(MonitorPanelPosition.effective(.trailing, panelShown: true, tooNarrow: false), .trailing)
        // The user's choice of the top position always wins.
        XCTAssertEqual(MonitorPanelPosition.effective(.top, panelShown: true, tooNarrow: false), .top)
        XCTAssertEqual(MonitorPanelPosition.effective(.top, panelShown: false, tooNarrow: false), .top)
        // Not measured yet: keep the previous answer.
        XCTAssertFalse(MonitorPanelPosition.isTooNarrowForSidePanel(detailWidth: 0, wasTooNarrow: false))
        XCTAssertTrue(MonitorPanelPosition.isTooNarrowForSidePanel(detailWidth: 0, wasTooNarrow: true))
    }

    func test_sidePanel_hiddenPanelNeverChangesTheLayout() {
        // Without a visible panel a narrow column keeps the chosen position,
        // so the content (node detail tab, drafts) is not rebuilt on resize.
        XCTAssertEqual(MonitorPanelPosition.effective(.trailing, panelShown: false, tooNarrow: true), .trailing)
    }

    func test_sidePanel_switchesBackOnlyWithMargin() {
        let lower = MonitorPanelPosition.sideBySideMinWidth
        let upper = MonitorPanelPosition.sideBySideReturnWidth
        XCTAssertLessThan(lower, upper)
        // Just below the lower limit: too narrow, whatever the previous state.
        XCTAssertTrue(MonitorPanelPosition.isTooNarrowForSidePanel(detailWidth: lower - 1, wasTooNarrow: false))
        // Between the limits the previous answer stays (no flicker while dragging).
        XCTAssertTrue(MonitorPanelPosition.isTooNarrowForSidePanel(detailWidth: lower + 20, wasTooNarrow: true))
        XCTAssertFalse(MonitorPanelPosition.isTooNarrowForSidePanel(detailWidth: lower + 20, wasTooNarrow: false))
        XCTAssertTrue(MonitorPanelPosition.isTooNarrowForSidePanel(detailWidth: upper - 1, wasTooNarrow: true))
        // From the upper limit on the side position comes back.
        XCTAssertFalse(MonitorPanelPosition.isTooNarrowForSidePanel(detailWidth: upper, wasTooNarrow: true))
        // The content minimum lies below the lower limit, so it can be measured.
        XCTAssertLessThan(MonitorPanelPosition.contentMinWidth, lower)
    }

    func test_cappedWidth_neverGrowsPastTheContent() {
        XCTAssertEqual(CappedWidthLayout.width(ideal: 120, proposed: 400, minWidth: 0, maxWidth: 220), 120)
        XCTAssertEqual(CappedWidthLayout.width(ideal: 300, proposed: 400, minWidth: 0, maxWidth: 220), 220)
        XCTAssertEqual(CappedWidthLayout.width(ideal: 300, proposed: 150, minWidth: 90, maxWidth: 220), 150)
        XCTAssertEqual(CappedWidthLayout.width(ideal: 300, proposed: 40, minWidth: 90, maxWidth: 220), 90)
        XCTAssertEqual(CappedWidthLayout.width(ideal: 60, proposed: 40, minWidth: 90, maxWidth: 220), 60,
                       "The minimum never exceeds the content")
        XCTAssertEqual(CappedWidthLayout.width(ideal: 300, proposed: nil, minWidth: 90, maxWidth: 220), 220)
    }

    func test_sidebarNameAndHost_showsTheHostOnce() {
        XCTAssertEqual(MainContentView.nameAndHost("Press 3", hostLabel: "10.0.0.5:4840"), "Press 3 · 10.0.0.5:4840")
        XCTAssertEqual(MainContentView.nameAndHost("localhost:45831", hostLabel: "localhost:45831"), "localhost:45831")
        XCTAssertEqual(MainContentView.nameAndHost("PLC_1 (10.0.0.5:4840)", hostLabel: "10.0.0.5:4840"),
                       "PLC_1 (10.0.0.5:4840)")
    }
}
