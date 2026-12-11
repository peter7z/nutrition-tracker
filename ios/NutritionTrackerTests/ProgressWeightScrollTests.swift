import XCTest
@testable import nutrition_tracker

@MainActor final class ProgressWeightScrollTests: XCTestCase {
    func testContinuousScrollPublishesBeforeStoppingAndIncludesFinalPosition() async throws {
        let scroll = ProgressWeightScroll()
        let start = Date(timeIntervalSince1970: 0)
        let finalPosition = start.addingTimeInterval(12)
        let finalUpdate = expectation(description: "Final scroll position is published")
        var updates: [Date] = []

        for offset in 1...12 {
            scroll.track(start.addingTimeInterval(Double(offset))) { position in
                updates.append(position)
                if position == finalPosition { finalUpdate.fulfill() }
            }
            try await Task.sleep(for: .milliseconds(40))
        }

        XCTAssertFalse(updates.isEmpty, "The viewport must update while scrolling is still in progress")
        await fulfillment(of: [finalUpdate], timeout: 2)
        XCTAssertEqual(updates.last, finalPosition)
        XCTAssertLessThan(updates.count, 12, "Scroll events must be coalesced")
        XCTAssertEqual(scroll.position, finalPosition)
    }

    func testJumpCancelsPendingUpdateAndAllowsNewScroll() async {
        let scroll = ProgressWeightScroll()
        let start = Date(timeIntervalSince1970: 0)
        let cancelled = expectation(description: "Old viewport must not be applied after a jump")
        cancelled.isInverted = true
        scroll.track(start) { _ in cancelled.fulfill() }
        let target = start.addingTimeInterval(100)
        scroll.jump(to: target)
        XCTAssertEqual(scroll.position, target)

        let resumed = expectation(description: "Scroll updates resume after a jump")
        scroll.track(target.addingTimeInterval(1)) { position in
            XCTAssertEqual(position, target.addingTimeInterval(1))
            resumed.fulfill()
        }
        await fulfillment(of: [cancelled, resumed], timeout: 0.5)
    }
}
