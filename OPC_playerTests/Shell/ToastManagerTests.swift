//
//  ToastManagerTests.swift
//  OPC_playerTests
//
//  Toasts are app-wide: identical ones collapse, at most four are visible,
//  the history keeps them, and the legacy NotificationCenter route works
//  without any window.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class ToastManagerTests: XCTestCase {

    func test_identicalToasts_collapseIntoOneWithCount() {
        let manager = ToastManager()
        manager.error("Write failed", message: "BadUserAccessDenied")
        manager.error("Write failed", message: "BadUserAccessDenied")
        manager.error("Write failed", message: "BadUserAccessDenied")
        XCTAssertEqual(manager.toasts.count, 1)
        XCTAssertEqual(manager.toasts.first?.count, 3)
        XCTAssertEqual(manager.history.count, 1)
        XCTAssertEqual(manager.history.first?.count, 3)
    }

    func test_differentMessages_doNotCollapse() {
        let manager = ToastManager()
        manager.error("Write failed", message: "A")
        manager.error("Write failed", message: "B")
        manager.warning("Write failed", message: "A")
        XCTAssertEqual(manager.toasts.count, 3)
    }

    func test_visibleToasts_areCapped_oldestGivesWay() {
        let manager = ToastManager()
        for index in 0..<7 {
            manager.info("Toast \(index)")
        }
        XCTAssertEqual(manager.toasts.count, ToastManager.maxVisible)
        XCTAssertEqual(manager.toasts.first?.title, "Toast 3")
        XCTAssertEqual(manager.toasts.last?.title, "Toast 6")
        XCTAssertEqual(manager.history.count, 7, "The history keeps every toast")
        XCTAssertEqual(manager.history.first?.title, "Toast 6", "Newest first")
    }

    func test_history_isCappedAndCountsUnread() {
        let manager = ToastManager()
        for index in 0..<(ToastManager.historyLimit + 5) {
            manager.info("Toast \(index)")
        }
        XCTAssertEqual(manager.history.count, ToastManager.historyLimit)
        XCTAssertEqual(manager.unreadCount, ToastManager.historyLimit + 5)
        manager.markHistoryRead()
        XCTAssertEqual(manager.unreadCount, 0)
        manager.clearHistory()
        XCTAssertTrue(manager.history.isEmpty)
    }

    func test_dismiss_removesOnlyThatToast() {
        let manager = ToastManager()
        manager.info("One")
        manager.info("Two")
        let first = manager.toasts[0].id
        manager.dismiss(first)
        XCTAssertEqual(manager.toasts.map(\.title), ["Two"])
        XCTAssertEqual(manager.history.count, 2)
    }

    func test_hovering_keepsToastBeyondItsDuration() async throws {
        let manager = ToastManager()
        manager.show(ToastNotification(type: .info, title: "Short", duration: 0.1))
        let id = try XCTUnwrap(manager.toasts.first?.id)
        manager.setHovering(true, for: id)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(manager.toasts.count, 1, "Hover pauses the auto-dismiss")
        manager.setHovering(false, for: id)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(manager.toasts.isEmpty, "Leaving restarts the timer")
    }

    func test_staticPostHelpers_reachSharedManagerDirectly() {
        let shared = ToastManager.shared
        let before = shared.history.count
        let title = "Direct \(UUID().uuidString)"
        ToastManager.postWarning(title, message: "m")
        XCTAssertEqual(shared.history.count, before + 1)
        XCTAssertEqual(shared.history.first?.title, title)
        XCTAssertEqual(shared.history.first?.type, .warning)
    }

    func test_legacyNotification_becomesToastWithoutAWindow() {
        let shared = ToastManager.shared
        let title = "Legacy \(UUID().uuidString)"
        NotificationCenter.default.post(name: .showToast, object: nil,
                                        userInfo: ["type": "error", "title": title, "message": "x"])
        XCTAssertEqual(shared.history.first?.title, title)
        XCTAssertEqual(shared.history.first?.type, .error)
        XCTAssertEqual(shared.history.filter { $0.title == title }.count, 1, "Shown once, not per window")
    }

    func test_copyText_joinsTitleAndMessage() {
        let toast = ToastNotification(type: .error, title: "Connection failed", message: "Host unreachable\n\nCheck the network.")
        XCTAssertEqual(toast.copyText, "Connection failed\nHost unreachable\n\nCheck the network.")
    }
}
