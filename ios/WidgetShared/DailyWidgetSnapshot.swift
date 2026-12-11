import Foundation

/// Only the displayed daily totals are shared with the extension, never credentials or diary entries.
struct DailyWidgetSnapshot: Codable, Equatable {
    static let appGroup = "group.com.pedrozunino.bocado"
    static let kind = "BocadoDailyNutrition"
    var dayStart: Date
    var dayEnd: Date
    var updatedAt: Date
    var energy: Double?
    var protein: Double?
    var carbohydrates: Double?
    var fat: Double?
    var hasConflict = false
    var energyGoal: Double? = nil
    var proteinGoal: Double? = nil
    var carbohydratesGoal: Double? = nil
    var fatGoal: Double? = nil
    var ownerID: String? = nil
    var serverRevision: Int? = nil
    var source: String? = nil

    static func progress(_ value: Double?, goal: Double?) -> Double? {
        guard let value, value.isFinite, let goal, goal.isFinite, goal > 0 else { return nil }
        return min(max(value / goal, 0), 1)
    }

    var energyProgress: Double? { Self.progress(energy, goal: energyGoal) }
    var remainingEnergy: Double? {
        guard let energy, let energyGoal, energyGoal > 0 else { return nil }
        return max(energyGoal - energy, 0)
    }

    func isCurrent(at date: Date) -> Bool { date >= dayStart && date < dayEnd }

    static var fileURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent("daily-widget.json")
    }

    static func read() -> Self? {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    static func write(_ snapshot: Self?, to url: URL? = fileURL) throws {
        guard let url else { return }
        // Coordinate app and extension writes so an older foreground cache
        // cannot race a newer independent widget response.
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var writeError: Error?
        coordinator.coordinate(writingItemAt: url, options: [], error: &coordinationError) { target in
            do {
                if let snapshot {
                    if let data = try? Data(contentsOf: target), let previous = try? JSONDecoder().decode(Self.self, from: data),
                       previous.ownerID == snapshot.ownerID, previous.dayStart == snapshot.dayStart,
                       let revision = previous.serverRevision, revision > (snapshot.serverRevision ?? -1) { return }
                    try JSONEncoder().encode(snapshot).write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } else if FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.removeItem(at: target)
                }
            } catch { writeError = error }
        }
        if let error = coordinationError ?? writeError as NSError? { throw error }
    }
}
