import Foundation
import WidgetKit
import OSLog

@MainActor enum DailyWidgetPublisher {
    static func makeSnapshot(nutrition: NutritionSnapshot, health: HealthSnapshot, accountScope: String, now: Date = .now) -> DailyWidgetSnapshot {
        let calendar = nutrition.profile.calendar
        let start = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: 1, to: start)!
        let resolved = TrackingBridge.nutrition(on: now, manual: nutrition, health: health, accountScope: accountScope)
        let goals = NutritionStore.goalVersion(in: nutrition, on: now)?.goals
        let empty = resolved.candidates.isEmpty && !resolved.hasConflict
        return DailyWidgetSnapshot(dayStart: start, dayEnd: end, updatedAt: now,
            energy: empty ? 0 : resolved.values.energy,
            protein: empty ? 0 : resolved.values.protein,
            carbohydrates: empty ? 0 : resolved.values.carbohydrates,
            fat: empty ? 0 : resolved.values.fat, hasConflict: resolved.hasConflict,
            energyGoal: goals?.energy, proteinGoal: goals?.protein,
            carbohydratesGoal: goals?.carbohydrates, fatGoal: goals?.fat,
            ownerID: accountScope.lowercased(), serverRevision: nutrition.serverRevision, source: resolved.selection?.rawValue)
    }

    static func canPublish(nutrition: NutritionSnapshot, healthCacheAvailable: Bool, now: Date = .now) -> Bool {
        guard !healthCacheAvailable else { return true }
        let day = nutrition.profile.dayID(for: now)
        let selected = nutrition.intakeResolutions.first { $0.dayID == day }?.selection
            ?? nutrition.days.first { $0.id == day }?.summaries.last?.intakeSource
        // Never replace selected Health totals with zeros while its file is locked.
        return selected == .manual || selected == .historical
    }

    static func publish(nutrition: NutritionSnapshot, health: HealthSnapshot, owner: String?, healthCacheAvailable: Bool = true) {
        guard owner == nil || canPublish(nutrition: nutrition, healthCacheAvailable: healthCacheAvailable) else { return }
        let snapshot = owner.map { makeSnapshot(nutrition: nutrition, health: health, accountScope: $0.lowercased()) }
        // Ignore changes elsewhere in the diary that do not affect the displayed day.
        if var comparable = snapshot, let previous = DailyWidgetSnapshot.read() {
            comparable.updatedAt = previous.updatedAt
            if comparable == previous { return }
        }
        do {
            try DailyWidgetSnapshot.write(snapshot)
            WidgetCenter.shared.reloadTimelines(ofKind: DailyWidgetSnapshot.kind)
        } catch {
            Logger(subsystem: "com.pedrozunino.bocado", category: "Widget").error("Could not update daily widget: \(error.localizedDescription, privacy: .public)")
        }
    }
}
