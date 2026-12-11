import Charts
import SwiftUI

private enum ProgressWeightRange: Int, CaseIterable, Identifiable {
    case days7 = 7
    case days30 = 30
    case days90 = 90
    case days365 = 365

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .days7: "Week"
        case .days30: "Month"
        case .days90: "90 days"
        case .days365: "Year"
        }
    }
}

private struct ResolvedActivityCandidate: Identifiable {
    let source: String
    let title: String
    let date: Date
    let durationMinutes: Double?
    let durationObservationCount: Int
    let activeEnergyKcal: Double?
    let energyObservationCount: Int
    let detail: String
    let recordCount: Int
    var id: String { source }
}

private struct ResolvedActivityDay: Identifiable {
    let dayID: String
    let date: Date
    let candidates: [ResolvedActivityCandidate]
    let selection: String?

    var id: String { dayID }
    var selected: ResolvedActivityCandidate? { selection.flatMap { source in candidates.first { $0.source == source } } }
    var hasConflict: Bool { candidates.count > 1 }
    var isUnresolved: Bool { hasConflict && selected == nil }
}

private struct ProgressWeightInput: Equatable {
    let observations: [WeightObservation]
    let choices: [String: WeightConflictChoice]
    let timeZone: TimeZone
}

struct TrackingProgressView: View {
    @Environment(HealthWeightUpload.self) private var weightUpload
    @Environment(AccountSession.self) private var account
    @Environment(NutritionStore.self) private var nutrition
    @Environment(HealthSyncModel.self) private var health
    @Environment(\.legacyHistory) private var history
    @Environment(\.locale) private var locale
    @State private var weightTimeline = ProgressWeightTimeline()

    private var calendar: Calendar { nutrition.snapshot.profile.calendar }
    private var now: Date { .now }
    private var today: Date { calendar.startOfDay(for: now) }
    private var analytics: ProgressAnalytics { ProgressAnalytics(timeZone: calendar.timeZone) }

    private var weightObservations: [WeightObservation] {
        let local = TrackingBridge.accountWeights(manual: nutrition.snapshot, health: health.snapshot).map { value in
            WeightObservation(
                id: weightID(value), date: value.recordedAt, kg: value.kilograms,
                source: "tracking:\(value.source.rawValue)"
            )
        }
        let imported = health.snapshot.samples.filter { $0.metric == .weight }.map { value in
            WeightObservation(
                id: healthWeightID(value), date: value.endDate, kg: value.value,
                source: healthSourceKey(value)
            )
        }
        return (local + imported).filter {
            let day = calendar.startOfDay(for: $0.date)
            return day <= today
        }
    }

    private var weightInput: ProgressWeightInput {
        let choices = nutrition.snapshot.weightConflictSelections.mapValues { selected in
            selected == "__exclude__" ? WeightConflictChoice.exclude : .include(observationID: selected)
        }
        return ProgressWeightInput(observations: weightObservations, choices: choices, timeZone: calendar.timeZone)
    }

    private var weightResolution: WeightResolution { weightTimeline.resolution }

    private var activityDays: [ResolvedActivityDay] {
        var dayCandidates = [String: [ResolvedActivityCandidate]]()
        let localEntries = nutrition.snapshot.activities.filter { isValid($0) }
        for source in [TrackingSource.manual, .spreadsheet] {
            let grouped = Dictionary(grouping: localEntries.filter { $0.source == source }) { nutrition.dayID(for: $0.recordedAt) }
            for (dayID, entries) in grouped {
                guard let date = entries.map(\.recordedAt).min() else { continue }
                let durations = entries.compactMap(\.durationMinutes).filter { $0.isFinite && $0 >= 0 }
                let energies = entries.compactMap(\.activeEnergy).filter { $0.isFinite && $0 >= 0 }
                let kind = Array(Set(entries.map(\.kind))).sorted().joined(separator: ", ")
                let candidate = ResolvedActivityCandidate(
                    source: source.rawValue,
                    title: source == .manual ? "Manual activity" : "Spreadsheet activity",
                    date: date,
                    durationMinutes: durations.isEmpty ? nil : durations.reduce(0, +),
                    durationObservationCount: durations.count,
                    activeEnergyKcal: energies.isEmpty ? nil : energies.reduce(0, +),
                    energyObservationCount: energies.count,
                    detail: kind.isEmpty ? "Activity" : kind,
                    recordCount: entries.count
                )
                dayCandidates[dayID, default: []].append(candidate)
            }
        }

        let dailyHealth = health.snapshot.dailyValues.filter {
            $0.metric == .exerciseMinutes || $0.metric == .activeEnergy
        }
        let healthByDay = Dictionary(grouping: dailyHealth) { nutrition.dayID(for: $0.date) }
        for (dayID, values) in healthByDay {
            let exerciseValues = values.filter { $0.metric == .exerciseMinutes && $0.value.isFinite && $0.value >= 0 }
            let energyValues = values.filter { $0.metric == .activeEnergy && $0.value.isFinite && $0.value >= 0 }
            guard !exerciseValues.isEmpty || !energyValues.isEmpty else { continue }
            let sourceNames = Set(values.flatMap(\.sourceNames)).sorted().joined(separator: ", ")
            let candidate = ResolvedActivityCandidate(
                source: "health",
                title: "Apple Health daily activity",
                date: values.map(\.date).min() ?? today,
                durationMinutes: exerciseValues.sorted { $0.date < $1.date }.last?.value,
                durationObservationCount: exerciseValues.isEmpty ? 0 : 1,
                activeEnergyKcal: energyValues.sorted { $0.date < $1.date }.last?.value,
                energyObservationCount: energyValues.isEmpty ? 0 : 1,
                detail: sourceNames.isEmpty ? "Merged daily Health statistics" : sourceNames,
                recordCount: 1
            )
            dayCandidates[dayID, default: []].append(candidate)
        }

        return dayCandidates.compactMap { dayID, candidates in
            guard let date = candidates.map(\.date).min() else { return nil }
            let sorted = candidates.sorted { $0.source < $1.source }
            let saved = nutrition.snapshot.activitySourceSelections[dayID]
            let selection = saved.flatMap { key in sorted.contains(where: { $0.source == key }) ? key : nil }
                ?? (sorted.count == 1 ? sorted.first?.source : nil)
            return ResolvedActivityDay(dayID: dayID, date: date, candidates: sorted, selection: selection)
        }.sorted { $0.date > $1.date }
    }

    private var weeklyIntakes: [DailyIntakeObservation] {
        (0..<WeeklyReviewSummary.reviewWindowDays).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -(WeeklyReviewSummary.reviewWindowDays - 1 - offset), to: today) else { return nil }
            let dayID = nutrition.dayID(for: date)
            let day = nutrition.snapshot.days.first { $0.id == dayID }
            let daySummary = day?.summaries.last
            let bridge = TrackingBridge.nutrition(on: date, manual: nutrition.snapshot, health: health.snapshot, accountScope: history.accountScope)
            let historical = nutrition.snapshot.historicalSummaries.filter { $0.dayID == dayID }
            let historicalIsComplete: Bool = {
                guard daySummary == nil, bridge.selection == .historical,
                      historical.count == 1, historical[0].isComplete else { return false }
                let values = historical[0].nutrients
                return values.isValid && [values.energy, values.protein, values.carbohydrates, values.fat].allSatisfy { $0?.isFinite == true }
            }()
            let explicitlyComplete = daySummary?.intakeSource == .historical && daySummary?.completeness == .complete
            let isComplete = explicitlyComplete || historicalIsComplete
            return DailyIntakeObservation(
                date: date,
                caloriesKcal: bridge.values.energy,
                proteinGrams: bridge.values.protein,
                carbohydratesGrams: bridge.values.carbohydrates,
                fatGrams: bridge.values.fat,
                isComplete: isComplete
            )
        }
    }

    private var resolvedActivityDays: [ResolvedActivityDay] {
        let start = calendar.date(byAdding: .day, value: -13, to: today) ?? today
        return activityDays.filter { $0.date >= start && $0.date < (calendar.date(byAdding: .day, value: 1, to: today) ?? today) }
    }

    private var weeklyActivityObservations: [ActivityObservation] {
        resolvedActivityDays.compactMap { day in
            guard let selected = day.selected,
                  selected.durationMinutes != nil || selected.activeEnergyKcal != nil else { return nil }
            return ActivityObservation(
                id: "\(day.dayID)-\(selected.source)", date: day.date,
                durationMinutes: selected.durationMinutes, activeEnergyKcal: selected.activeEnergyKcal,
                source: selected.source
            )
        }
    }

    private var weeklyReview: WeeklyReviewSummary {
        analytics.weeklyReview(
            endingAt: now,
            weights: weightResolution,
            activities: weeklyActivityObservations,
            intakes: weeklyIntakes
        )
    }

    var body: some View {
        NavigationStack {
            List {
                if let errorKey = nutrition.errorKey { Section { OperationErrorView(key: errorKey) } }
                if let errorKey = health.errorKey { Section { OperationErrorView(key: errorKey) } }

                ProgressWeightSection(timeline: weightTimeline, calendar: calendar, today: today)
                weeklyReviewSection
            }
            .listStyle(.insetGrouped)
            .refreshable {
                await health.refreshIfConnected()
                await weightUpload.sync(account: account, health: health)
                await nutrition.refresh(account: account)
            }
            .navigationTitle("Progress")
            .onChange(of: weightInput, initial: true) { _, input in
                weightTimeline = ProgressWeightTimeline(analytics: ProgressAnalytics(timeZone: input.timeZone),
                                                        observations: input.observations, choices: input.choices)
            }
        }
    }

    private var weeklyReviewSection: some View {
        let review = weeklyReview
        return Section {
            Text(review.startDate, format: .dateTime.day().month())
                + Text(" – ")
                + Text(review.endDate, format: .dateTime.day().month().year())

            nutrientReviewRow(title: "Average calories", average: review.averageCaloriesKcalPerObservedDay, unit: "kcal/day")
            nutrientReviewRow(title: "Average protein", average: review.averageProteinGramsPerObservedDay, unit: "g/day")

            nutrientReviewRow(title: "Average carbohydrates", average: review.averageCarbohydratesGramsPerObservedDay, unit: "g/day")
            nutrientReviewRow(title: "Average fat", average: review.averageFatGramsPerObservedDay, unit: "g/day")

            LabeledContent("Mean observed weight") {
                if let kg = review.meanWeightKg { Text("\(kg.formatted(.number.precision(.fractionLength(1)).locale(locale))) kg") }
                else { Text("Unknown").foregroundStyle(.secondary) }
            }
            weightChangeReviewRow(title: "Total weight change", change: review.totalWeightChangeKg)
            weightChangeReviewRow(title: "7-day mean change", change: review.movingMeanWeightChangeKg)
            nutrientReviewRow(title: "Average active energy", average: averageActiveEnergy(review.activity), unit: "kcal/day")
        } header: { Text("14-day review") } footer: {
            Text("Averages use days with recorded data within this period.")
        }
    }

    private func weightChangeReviewRow(title: LocalizedStringKey, change: Double?) -> some View {
        LabeledContent(title) {
            if let change {
                Text("\(change.formatted(.number.sign(strategy: .always()).precision(.fractionLength(1)).locale(locale))) kg")
            } else { Text("Unknown").foregroundStyle(.secondary) }
        }
    }

    private func averageActiveEnergy(_ activity: ActivitySummary) -> Double? {
        guard let energy = activity.activeEnergyKcal, activity.activeEnergyObservationCount > 0 else { return nil }
        return energy / Double(activity.activeEnergyObservationCount)
    }

    private func nutrientReviewRow(title: LocalizedStringKey, average: Double?, unit: LocalizedStringKey) -> some View {
        LabeledContent(title) {
            if let average {
                (Text(average, format: .number.precision(.fractionLength(0...1))) + Text(" ") + Text(unit))
            } else { Text("Unknown").foregroundStyle(.secondary) }
        }
    }

    private func weightID(_ entry: ManualWeightEntry) -> String { "\(entry.source.rawValue)-\(entry.id.uuidString)" }
    private func healthWeightID(_ record: HealthSampleRecord) -> String { "health-\(record.id.uuidString)" }
    private func healthSourceKey(_ record: HealthSampleRecord) -> String {
        let sourceID = record.sourceBundleIdentifier.isEmpty ? record.sourceName : record.sourceBundleIdentifier
        return "health:\(sourceID)"
    }

    private func isValid(_ value: ManualActivityEntry) -> Bool {
        (value.durationMinutes.map { $0.isFinite && $0 >= 0 } ?? true)
            && (value.activeEnergy.map { $0.isFinite && $0 >= 0 } ?? true)
    }

}

private extension ProgressWeightPlotPoint {
    var dateLabel: Text { Text(day, format: .dateTime.day().month().year()) }
    var meanLabel: Text { Text("7-day moving average") }
    var weightLabel: Text { Text("\(kilograms, format: .number.precision(.fractionLength(1))) kilograms") }
}

private struct ProgressWeightSection: View {
    let timeline: ProgressWeightTimeline
    let calendar: Calendar
    let today: Date

    @Environment(\.locale) private var locale
    @State private var selectedRange: ProgressWeightRange = .days30
    @State private var selectedWeightDate: Date?
    @State private var viewportPosition: Date?
    @State private var scroll = ProgressWeightScroll()

    private let weightColor = Color("NutritionGreen")

    private var weightWindow: ProgressChartWindow {
        window(for: selectedRange, at: viewportPosition)
    }

    private var rangeStart: Date { weightWindow.start }
    private var rangeEnd: Date { weightWindow.end }

    private var chartScrollPosition: Binding<Date> {
        let latestStart = weightWindow.latestStart
        return Binding(
            get: { scroll.position ?? viewportPosition ?? latestStart },
            set: { position in
                if selectedWeightDate != nil && scroll.position != position {
                    selectedWeightDate = nil
                }
                scroll.track(position) { position in
                    let start = window(for: selectedRange, at: position).start
                    if start != weightWindow.start { viewportPosition = start }
                }
            }
        )
    }

    private func window(for range: ProgressWeightRange, at position: Date?) -> ProgressChartWindow {
        ProgressChartWindow(days: range.rawValue, position: position,
                            earliest: timeline.resolution.rawObservations.first?.date, today: today, calendar: calendar)
    }

    private func jump(to position: Date?) {
        scroll.jump(to: position)
        viewportPosition = position
    }

    private func selectRange(_ range: ProgressWeightRange) {
        guard range != selectedRange else { return }
        let previous = window(for: selectedRange, at: scroll.position ?? viewportPosition)
        let newStart = calendar.date(byAdding: .day, value: -range.rawValue, to: previous.end)
        selectedWeightDate = nil
        jump(to: previous.isLatest ? nil : window(for: range, at: newStart).start)
        selectedRange = range
    }

    private var weightDomain: ClosedRange<Double> {
        let values = rangedWeights.map(\.observation.kg) + rangedAverages.map(\.averageKg)
        if values.isEmpty, let nearest = timeline.resolution.dailyWeights.min(by: {
            abs($0.date.timeIntervalSince(rangeStart)) < abs($1.date.timeIntervalSince(rangeStart))
        }) {
            return ProgressChartScale.weightDomain(values: [nearest.observation.kg])
        }
        return ProgressChartScale.weightDomain(values: values)
    }

    private var highlightedWeight: DailyWeight? {
        guard let selectedWeightDate else { return nil }
        return rangedWeights.min { abs(chartDate($0.date).timeIntervalSince(selectedWeightDate)) < abs(chartDate($1.date).timeIntervalSince(selectedWeightDate)) }
    }

    private func chartDate(_ date: Date) -> Date {
        calendar.date(bySettingHour: 12, minute: 0, second: 0, of: date) ?? date
    }

    private var weightAxisStride: Int {
        switch selectedRange {
        case .days7: 1
        case .days30: 7
        case .days90: 21
        case .days365: 3
        }
    }

    private var rangedWeights: [DailyWeight] {
        let window = weightWindow
        return timeline.resolution.dailyWeights.filter { window.contains($0.date) }
    }

    private var rangedAverages: [MovingWeightAverage] {
        let window = weightWindow
        return timeline.averages.filter { window.contains($0.date) }
    }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 22) {
                weightChartHeader
                Picker("Range", selection: Binding(get: { selectedRange }, set: selectRange)) {
                    ForEach(ProgressWeightRange.allCases) { range in Text(LocalizedStringKey(range.title)).tag(range) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("progress.weight.range")

                weightPeriodHeader

                if timeline.resolution.dailyWeights.isEmpty {
                    progressEmptyState(
                        title: "No weight data in this range",
                        description: "Connect Apple Health or review your saved readings.",
                        systemImage: "scalemass"
                    )
                } else {
                    weightChart
                    weightChartLegend
                    Text("Swipe to explore history · Tap a reading for details")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 8)
            .listRowSeparator(.hidden)

        } header: { Text("Weight") }
        .onDisappear { scroll.jump(to: scroll.position) }
    }

    private var weightChartHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LocalizedStringKey(highlightedWeight == nil ? "Latest weight" : "Selected weight"))
                .font(.subheadline).foregroundStyle(.secondary)
            if let point = highlightedWeight ?? rangedWeights.last {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) {
                        weightHeadline(point)
                        Spacer(minLength: 16)
                        weightChange
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        weightHeadline(point)
                        weightChange
                    }
                }
                Text(point.date, format: .dateTime.day().month(.abbreviated).year())
                    .font(.caption).foregroundStyle(.secondary)
            } else if !timeline.resolution.dailyWeights.isEmpty {
                Text("No weight data in this range").font(.headline)
            }
        }
    }

    private var weightPeriodHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            (Text(rangeStart, format: .dateTime.day().month(.abbreviated))
             + Text(" – ")
             + Text(weightWindow.lastDay, format: .dateTime.day().month(.abbreviated).year()))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("progress.weight.period")
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if !weightWindow.isLatest {
                Button("Latest") {
                    selectedWeightDate = nil
                    jump(to: weightWindow.latestStart)
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderless)
                .accessibilityIdentifier("progress.weight.latest")
            }
        }
    }

    private func weightHeadline(_ point: DailyWeight) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(point.observation.kg, format: .number.precision(.fractionLength(1)))
                .font(.system(.largeTitle, design: .rounded, weight: .semibold))
                .monospacedDigit()
                .accessibilityIdentifier("progress.weight.value")
            Text("kg").font(.title3).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var weightChange: some View {
        if let first = rangedWeights.first, let last = rangedWeights.last, rangedWeights.count > 1 {
            let change = last.observation.kg - first.observation.kg
            VStack(alignment: .leading, spacing: 4) {
                Text("Change in range").font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(change.formatted(.number.sign(strategy: .always()).precision(.fractionLength(1)).locale(locale))) kg")
                    .font(.subheadline.weight(.semibold)).monospacedDigit()
            }
        }
    }

    private var plotDate: PlottableProjection<ProgressWeightPlotPoint, Date> { .value("Date", \.date) }
    private var plotMean: PlottableProjection<ProgressWeightPlotPoint, Double> { .value("7-day mean", \.kilograms) }
    private var plotSegment: PlottableProjection<ProgressWeightPlotPoint, Int> { .value("Mean segment", \.segment) }

    private func meanFill(baseline: Double) -> some ChartContent {
        let floor: PlottableProjection<ProgressWeightPlotPoint, Double> = .value("Baseline", baseline)
        return AreaPlot(timeline.averagePoints, x: plotDate, yStart: floor, yEnd: plotMean, series: plotSegment)
            .foregroundStyle(LinearGradient(colors: [weightColor.opacity(0.18), weightColor.opacity(0.01)], startPoint: .top, endPoint: .bottom))
            .accessibilityHidden(true)
    }

    private var meanLine: some ChartContent {
        let line = LinePlot(timeline.averagePoints, x: plotDate, y: plotMean, series: plotSegment)
        return line
            .accessibilityLabel(\.meanLabel)
            .accessibilityValue(\.weightLabel)
            .foregroundStyle(weightColor)
            .lineStyle(StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            .interpolationMethod(.linear)
    }

    private var dailyPoints: some ChartContent {
        let weight: PlottableProjection<ProgressWeightPlotPoint, Double> = .value("Weight", \.kilograms)
        return PointPlot(timeline.weightPoints, x: plotDate, y: weight)
            .accessibilityLabel(\.dateLabel)
            .accessibilityValue(\.weightLabel)
            .foregroundStyle(Color.secondary.opacity(0.65))
            .symbolSize(selectedRange == .days365 ? 16 : 30)
    }

    private var weightChart: some View {
        let domain = weightDomain
        return Chart {
            meanFill(baseline: domain.lowerBound)
            meanLine
            dailyPoints
            if let point = highlightedWeight {
                RuleMark(x: .value("Date", chartDate(point.date)))
                    .foregroundStyle(weightColor.opacity(0.35))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .accessibilityHidden(true)
                PointMark(x: .value("Date", chartDate(point.date)), y: .value("Weight", point.observation.kg))
                    .foregroundStyle(weightColor)
                    .symbolSize(80)
                    .accessibilityHidden(true)
            }
        }
        .chartYScale(domain: domain)
        .chartXScale(domain: weightWindow.historyStart...(calendar.date(byAdding: .day, value: 1, to: today) ?? today))
        .chartScrollableAxes(.horizontal)
        .chartXVisibleDomain(length: window(for: selectedRange, at: nil).duration)
        .chartScrollPosition(x: chartScrollPosition)
        .chartScrollTargetBehavior(.valueAligned(matching: DateComponents(hour: 0, minute: 0, second: 0), majorAlignment: .page))
        .chartXSelection(value: $selectedWeightDate)
        .chartGesture { proxy in
            SpatialTapGesture().onEnded { proxy.selectXValue(at: $0.location.x) }
        }
        .chartLegend(.hidden)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) {
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 4]))
                    .foregroundStyle(Color.secondary.opacity(0.2))
                AxisValueLabel(format: FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1)))
                    .font(.caption2)
            }
        }
        .chartXAxis {
            if selectedRange == .days7 {
                AxisMarks(values: weightWindow.nearbyWeekAxisDates) { value in
                    if let date = value.as(Date.self) {
                        AxisValueLabel {
                            Text(date, format: .dateTime.weekday(.abbreviated))
                                .font(.caption2).fixedSize()
                        }
                    }
                }
            } else {
                AxisMarks(values: .stride(by: selectedRange == .days365 ? .month : .day, count: weightAxisStride, calendar: calendar)) { value in
                    if let date = value.as(Date.self) {
                        AxisValueLabel {
                            Group {
                                if selectedRange == .days365 {
                                    Text(date, format: .dateTime.month(.abbreviated))
                                } else {
                                    Text(date, format: .dateTime.day().month(.abbreviated))
                                }
                            }
                            .font(.caption2).fixedSize()
                        }
                    }
                }
            }
        }
        .frame(height: 220)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityLabel("Daily weight and 7-day moving average")
        .accessibilityIdentifier("progress.weight.chart")
        // Apply new bounds in one update, keeping the same chart and plots.
        .transaction {
            $0.animation = nil
            $0.disablesAnimations = true
        }
    }

    private var weightChartLegend: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) { dailyWeightLegend; meanWeightLegend }
            VStack(alignment: .leading, spacing: 10) { dailyWeightLegend; meanWeightLegend }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private var dailyWeightLegend: some View {
        HStack(spacing: 6) {
            Circle().fill(Color.secondary.opacity(0.65)).frame(width: 6, height: 6)
            Text("Daily weight").fixedSize(horizontal: false, vertical: true)
        }
    }

    private var meanWeightLegend: some View {
        HStack(spacing: 6) {
            Capsule().fill(weightColor).frame(width: 18, height: 3)
            Text("7-day mean").fixedSize(horizontal: false, vertical: true)
        }
    }

    private func progressEmptyState(
        title: LocalizedStringKey,
        description: LocalizedStringKey,
        systemImage: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: systemImage)
                .font(.headline)
            Text(description)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
        .listRowBackground(Color.clear)
    }

}
