//
//  SubscriptionEditorValidationTests.swift
//  OPC_playerTests
//
//  New/Edit Subscription sheet input checks and the add target after a restore
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class SubscriptionEditorValidationTests: XCTestCase {
    private func validate(interval: Double = 500, lifetime: Int = 300, keepAlive: Int = 10,
                          notifications: Int = 0) -> SubscriptionEditorSheet.Problem? {
        SubscriptionEditorSheet.validate(publishingInterval: interval, lifetimeCount: lifetime,
                                         maxKeepAliveCount: keepAlive, maxNotificationsPerPublish: notifications)
    }

    func test_validInput_hasNoProblem() {
        XCTAssertNil(validate())
        XCTAssertNil(validate(interval: 0, lifetime: Int(UInt32.max), keepAlive: 1, notifications: Int(UInt32.max)))
    }

    func test_interval_outOfRangeOrNotFinite() {
        for interval in [1e19, -1, .nan, .infinity, -.infinity, 3_600_001] {
            XCTAssertEqual(validate(interval: interval), .interval, "\(interval)")
        }
    }

    func test_counts_beyondUInt32() {
        XCTAssertEqual(validate(lifetime: Int(UInt32.max) + 1), .countRange)
        XCTAssertEqual(validate(notifications: -1), .countRange)
        XCTAssertEqual(validate(keepAlive: Int.max), .countRange)
        XCTAssertEqual(validate(keepAlive: 0), .keepAlive)
    }

    /// Runs on every body pass, so it must not trap for any typed value.
    func test_labelAndSlider_acceptAnyInterval() {
        XCTAssertEqual(SubscriptionEditorSheet.sliderValue(for: .nan), 50)
        XCTAssertEqual(SubscriptionEditorSheet.sliderValue(for: 1e19), 10_000)
        XCTAssertEqual(SubscriptionEditorSheet.sliderValue(for: -.infinity), 50)
        XCTAssertEqual(SubscriptionEditorSheet.sliderValue(for: 250), 250)
        XCTAssertEqual(SubscriptionEditorSheet.intervalLabel(for: .nan), "–")
        XCTAssertFalse(SubscriptionEditorSheet.intervalLabel(for: 1e19).isEmpty)
        XCTAssertFalse(SubscriptionEditorSheet.intervalLabel(for: -1e300).isEmpty)
    }

    func test_lifetimeWarning_withoutOverflow() {
        XCTAssertTrue(SubscriptionEditorSheet.lifetimeTooShort(lifetimeCount: 20, maxKeepAliveCount: 10))
        XCTAssertFalse(SubscriptionEditorSheet.lifetimeTooShort(lifetimeCount: 30, maxKeepAliveCount: 10))
        XCTAssertTrue(SubscriptionEditorSheet.lifetimeTooShort(lifetimeCount: Int.max, maxKeepAliveCount: Int.max))
        XCTAssertFalse(SubscriptionEditorSheet.lifetimeTooShort(lifetimeCount: 0, maxKeepAliveCount: Int.min))
    }

    // Add target after a restore

    func test_addTarget_followsRemap_andFallsBackToDefault() {
        var remap = MonitoredItemRemap(sequence: 2)
        remap.subscriptions[1] = 5
        // Dropped on subscription 1 before the restore; it is 5 now, while
        // the new session reuses id 1 for another subscription.
        XCTAssertEqual(MonitorAddCoordinator.resolveTarget(1, remap: remap, liveSubscriptionIds: [1, 5], defaultId: 1), 5)
        // No restore while waiting: the id stays.
        XCTAssertEqual(MonitorAddCoordinator.resolveTarget(1, remap: nil, liveSubscriptionIds: [1, 5], defaultId: 5), 1)
        // The target is gone: the default subscription takes the items.
        XCTAssertEqual(MonitorAddCoordinator.resolveTarget(3, remap: nil, liveSubscriptionIds: [5], defaultId: 5), 5)
        XCTAssertNil(MonitorAddCoordinator.resolveTarget(3, remap: nil, liveSubscriptionIds: [], defaultId: nil))
    }
}
