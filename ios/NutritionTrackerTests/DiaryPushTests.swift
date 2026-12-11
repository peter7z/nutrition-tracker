import XCTest
@testable import nutrition_tracker

@MainActor final class DiaryPushTests: XCTestCase {
    func testOnlyExpectedSilentDiaryInvalidationsTriggerRefresh() {
        XCTAssertTrue(DiaryPushEvent.isDiaryChange([
            "aps": ["content-available": 1], "bocado": ["event": "diary-changed"]]))
        XCTAssertFalse(DiaryPushEvent.isDiaryChange(["aps": ["content-available": 1]]))
        XCTAssertFalse(DiaryPushEvent.isDiaryChange([
            "aps": ["alert": "text"], "bocado": ["event": "diary-changed"]]))
        XCTAssertFalse(DiaryPushEvent.isDiaryChange([
            "aps": ["content-available": 1], "bocado": ["event": "other"]]))
    }

    func testReleaseDevelopmentProvisioningStillUsesSandboxAPNs() throws {
        for (entitlement, expected) in [("development", "sandbox"), ("production", "production")] {
            let xml = try PropertyListSerialization.data(fromPropertyList: ["Entitlements": ["aps-environment": entitlement]],
                format: .xml, options: 0)
            let cms = Data([0x30, 0x80, 0xFF]) + xml + Data([0x00, 0x00])
            XCTAssertEqual(DiaryPushRegistration.environment(profile: cms), expected)
        }
        // App Store installations don't carry an embedded development profile.
        XCTAssertEqual(DiaryPushRegistration.environment(profile: nil), "production")
        XCTAssertEqual(DiaryPushRegistration.environment(profile: Data("invalid".utf8)), "production")
    }
}
