import XCTest
@testable import nutrition_tracker

@MainActor final class DailyWidgetTests: XCTestCase {
    func testSnapshotMatchesSelectedNutritionSource() {
        let now = Date(timeIntervalSince1970: 1_791_475_200)
        let nutrition = CompanionTestFixture.history(on: now)
        let health = HealthSnapshot()
        let resolved = TrackingBridge.nutrition(on: now, manual: nutrition, health: health)
        let widget = DailyWidgetPublisher.makeSnapshot(nutrition: nutrition, health: health, accountScope: "local", now: now)
        XCTAssertEqual(widget.energy, resolved.values.energy)
        XCTAssertEqual(widget.protein, resolved.values.protein)
        XCTAssertEqual(widget.carbohydrates, resolved.values.carbohydrates)
        XCTAssertEqual(widget.fat, resolved.values.fat)
        XCTAssertEqual(widget.hasConflict, resolved.hasConflict)
    }

    func testDayExpiresAtProfileMidnightAcrossDaylightSaving() throws {
        var nutrition = NutritionSnapshot()
        nutrition.profile.timeZoneIdentifier = "America/New_York"
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-01T12:00:00Z"))
        let widget = DailyWidgetPublisher.makeSnapshot(nutrition: nutrition, health: HealthSnapshot(), accountScope: "local", now: now)
        XCTAssertEqual(widget.dayEnd.timeIntervalSince(widget.dayStart), 25 * 3600)
        XCTAssertTrue(widget.isCurrent(at: widget.dayEnd.addingTimeInterval(-1)))
        XCTAssertFalse(widget.isCurrent(at: widget.dayEnd))
        XCTAssertFalse(widget.isCurrent(at: widget.dayStart.addingTimeInterval(-1)))
        XCTAssertEqual(widget.energy, 0)
    }

    func testClearingSharedSnapshotRemovesPreviousAccountData() throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let widget = DailyWidgetPublisher.makeSnapshot(nutrition: NutritionSnapshot(), health: HealthSnapshot(), accountScope: "local")
        try DailyWidgetSnapshot.write(widget, to: url)
        XCTAssertEqual(try JSONDecoder().decode(DailyWidgetSnapshot.self, from: Data(contentsOf: url)), widget)
        try DailyWidgetSnapshot.write(nil, to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
    func testProgressClampsWithoutInventingMissingGoals() {
        XCTAssertEqual(DailyWidgetSnapshot.progress(2500, goal: 2000), 1)
        XCTAssertEqual(DailyWidgetSnapshot.progress(-10, goal: 2000), 0)
        XCTAssertEqual(DailyWidgetSnapshot.progress(1000, goal: 2000), 0.5)
        XCTAssertNil(DailyWidgetSnapshot.progress(1000, goal: nil))
        XCTAssertNil(DailyWidgetSnapshot.progress(nil, goal: 2000))
        XCTAssertNil(DailyWidgetSnapshot.progress(1000, goal: 0))
    }

    func testWidgetUsesCapturedGoalRatherThanNewerGoal() {
        let now = Date.now
        var nutrition = CompanionTestFixture.history(on: now)
        nutrition.goals.append(NutritionGoalVersion(id: UUID(), effectiveDay: nutrition.profile.dayID(for: now),
            effectiveDate: now, goals: NutritionGoals(energy: 3000, protein: 200, carbohydrates: 300, fat: 90),
            createdAt: now.addingTimeInterval(100)))
        let widget = DailyWidgetPublisher.makeSnapshot(nutrition: nutrition, health: HealthSnapshot(), accountScope: "local", now: now)
        XCTAssertEqual(widget.energyGoal, 2000)
        XCTAssertEqual(widget.proteinGoal, 100)
        XCTAssertEqual(widget.carbohydratesGoal, 250)
        XCTAssertEqual(widget.fatGoal, 60)
    }

    func testOldWidgetCacheStillDecodesWithoutGoals() throws {
        let widget = DailyWidgetPublisher.makeSnapshot(nutrition: NutritionSnapshot(), health: HealthSnapshot(), accountScope: "local")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(widget)) as? [String: Any])
        for key in ["energyGoal", "proteinGoal", "carbohydratesGoal", "fatGoal"] { object.removeValue(forKey: key) }
        let decoded = try JSONDecoder().decode(DailyWidgetSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.energyGoal)
        XCTAssertNil(decoded.energyProgress)
    }

    func testLockedHealthCacheDoesNotReplaceSelectedHealthTotals() {
        let now = Date.now
        var nutrition = CompanionTestFixture.history(on: now)
        XCTAssertTrue(DailyWidgetPublisher.canPublish(nutrition: nutrition, healthCacheAvailable: false, now: now))
        nutrition.intakeResolutions = [IntakeResolution(dayID: nutrition.profile.dayID(for: now), selection: .health)]
        XCTAssertFalse(DailyWidgetPublisher.canPublish(nutrition: nutrition, healthCacheAvailable: false, now: now))
        XCTAssertTrue(DailyWidgetPublisher.canPublish(nutrition: nutrition, healthCacheAvailable: true, now: now))
    }

}
