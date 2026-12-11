import Foundation

/// A calendar-day viewport over the saved history. Its upper bound is exclusive.
struct ProgressChartWindow: Equatable {
    let start: Date
    let end: Date
    let latestStart: Date
    let historyStart: Date
    let calendar: Calendar

    init(days: Int, position: Date?, earliest: Date?, today: Date, calendar: Calendar) {
        self.calendar = calendar
        let today = calendar.startOfDay(for: today)
        latestStart = calendar.date(byAdding: .day, value: -(days - 1), to: today) ?? today
        historyStart = min(earliest.map { calendar.startOfDay(for: $0) } ?? latestStart, latestStart)
        let proposedStart = position.map { date in
            let day = calendar.startOfDay(for: date)
            let nextDay = calendar.date(byAdding: .day, value: 1, to: day) ?? day
            // Native scroll offsets can land a fraction of a second before midnight.
            return nextDay.timeIntervalSince(date) < 1 ? nextDay : day
        } ?? latestStart
        start = min(max(proposedStart, historyStart), latestStart)
        end = calendar.date(byAdding: .day, value: days, to: start) ?? today
    }

    var lastDay: Date { calendar.date(byAdding: .day, value: -1, to: end) ?? start }
    var isLatest: Bool { start == latestStart }
    var duration: TimeInterval { end.timeIntervalSince(start) }
    func contains(_ date: Date) -> Bool { date >= start && date < end }

    /// Daily ticks for the visible week and one week on either side. Asking
    /// Charts for a daily stride over the entire history scales with its age.
    var nearbyWeekAxisDates: [Date] {
        (-7...14).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }
}

struct ProgressWeightPlotPoint {
    let day: Date
    let date: Date
    let kilograms: Double
    let segment: Int

    init(day: Date, kilograms: Double, calendar: Calendar, segment: Int = 0) {
        self.day = day
        self.date = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: day) ?? day
        self.kilograms = kilograms
        self.segment = segment
    }
}

/// Rebuilt only when source data changes, rather than on every scroll frame.
struct ProgressWeightTimeline {
    let resolution: WeightResolution
    let averages: [MovingWeightAverage]
    let weightPoints: [ProgressWeightPlotPoint]
    let averagePoints: [ProgressWeightPlotPoint]

    init(analytics: ProgressAnalytics, observations: [WeightObservation], choices: [String: WeightConflictChoice]) {
        resolution = analytics.resolveWeights(observations, choices: choices)
        averages = analytics.movingAverages(for: resolution)
        weightPoints = resolution.dailyWeights.map {
            ProgressWeightPlotPoint(day: $0.date, kilograms: $0.observation.kg, calendar: analytics.calendar)
        }
        var previous: Date?
        var segment = 0
        averagePoints = averages.map { point in
            // Connect sparse weigh-ins, but leave a gap after roughly two months
            // without observations. This only affects drawing, not the mean.
            if let previous,
               let days = analytics.calendar.dateComponents([.day], from: previous, to: point.date).day,
               days >= 60 {
                segment += 1
            }
            previous = point.date
            return ProgressWeightPlotPoint(day: point.date, kilograms: point.averageKg,
                                           calendar: analytics.calendar, segment: segment)
        }
    }

    init() {
        resolution = WeightResolution(rawObservations: [], dailyWeights: [], conflictGroups: [],
                                      unresolvedConflictGroupIDs: [], unresolvedConflictCount: 0, excludedObservationCount: 0)
        averages = []
        weightPoints = []
        averagePoints = []
    }
}
