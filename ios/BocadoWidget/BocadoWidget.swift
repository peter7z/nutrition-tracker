import SwiftUI
import WidgetKit

struct DailyEntry: TimelineEntry {
    let date: Date
    let snapshot: DailyWidgetSnapshot?
}

struct DailyProvider: TimelineProvider {
    func placeholder(in context: Context) -> DailyEntry { sample }
    func getSnapshot(in context: Context, completion: @escaping (DailyEntry) -> Void) {
        completion(context.isPreview ? sample : DailyEntry(date: .now, snapshot: DailyWidgetSnapshot.read()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<DailyEntry>) -> Void) {
        Task { @MainActor in
            let client = WidgetRemoteClient()
            let snapshot = await client.refresh()
            await client.registerCurrentPushInfo()
            let now = Date.now
            var entries = [DailyEntry(date: now, snapshot: snapshot)]
            if let snapshot, snapshot.isCurrent(at: now) {
                entries.append(DailyEntry(date: snapshot.dayEnd, snapshot: snapshot))
            }
            completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(30 * 60))))
        }
    }
    private var sample: DailyEntry {
        let now = Date.now
        return DailyEntry(date: now, snapshot: DailyWidgetSnapshot(dayStart: Calendar.current.startOfDay(for: now),
            dayEnd: Calendar.current.startOfDay(for: now).addingTimeInterval(86400), updatedAt: now,
            energy: 998, protein: 49.5, carbohydrates: 115.8, fat: 37.5,
            energyGoal: 2000, proteinGoal: 150, carbohydratesGoal: 215, fatGoal: 60))
    }
}

struct DailyWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: DailyEntry
    @Environment(\.colorScheme) private var colorScheme
    private var green: Color {
        colorScheme == .dark ? Color(red: 0.42, green: 0.78, blue: 0.64) : Color(red: 0.16, green: 0.45, blue: 0.35)
    }
    private let proteinColor = Color(red: 0.20, green: 0.52, blue: 0.61)
    private let carbsColor = Color(red: 0.72, green: 0.48, blue: 0.20)
    private let fatColor = Color(red: 0.56, green: 0.43, blue: 0.68)
    private var small: Bool { family == .systemSmall }
    private var current: DailyWidgetSnapshot? {
        entry.snapshot.flatMap { $0.isCurrent(at: entry.date) ? $0 : nil }
    }
    var body: some View {
        content
            .containerBackground(.background, for: .widget)
            .privacySensitive()
    }
    var content: some View {
        VStack(alignment: .leading, spacing: small ? 7 : 8) {
            HStack {
                Label {
                    Text("Today")
                } icon: {
                    Image(systemName: "leaf").foregroundStyle(green)
                }
                .font(small ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                Spacer(minLength: 4)
                if let fraction = current?.energyProgress, current?.hasConflict == false {
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .font(.caption2.weight(.semibold)).foregroundStyle(green)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(green.opacity(0.09), in: Capsule())
                }
            }
            if let current {
                if current.hasConflict {
                    Text("Choose your nutrition source in Bocado.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if current.source == "health" && current.energy == nil {
                    Text("Open Bocado to update today’s totals.").font(.caption).foregroundStyle(.secondary)
                } else if small {
                    HStack(spacing: 9) {
                        calorieRing(current).frame(width: 64)
                            .frame(minHeight: 56)
                        remaining(current)
                    }
                    .frame(maxHeight: .infinity)
                    HStack(alignment: .bottom, spacing: 8) {
                        macroColumn("Protein", current.protein, goal: current.proteinGoal, color: proteinColor, shortLabel: "Protein (short)")
                        macroColumn("Carbs", current.carbohydrates, goal: current.carbohydratesGoal, color: carbsColor, shortLabel: "Carbs (short)")
                        macroColumn("Fat", current.fat, goal: current.fatGoal, color: fatColor)
                    }
                } else {
                    HStack(spacing: 18) {
                        VStack(spacing: 4) {
                            calorieRing(current)
                            if let goal = current.energyGoal {
                                Text("of \(number(goal)) kcal").font(.system(size: 10)).foregroundStyle(.secondary)
                                    .lineLimit(1).minimumScaleFactor(0.8)
                            }
                        }
                        .frame(width: 96)
                        VStack(alignment: .leading, spacing: 0) {
                            macroRow("Protein", current.protein, goal: current.proteinGoal, color: proteinColor)
                            Spacer(minLength: 4)
                            macroRow("Carbs", current.carbohydrates, goal: current.carbohydratesGoal, color: carbsColor)
                            Spacer(minLength: 4)
                            macroRow("Fat", current.fat, goal: current.fatGoal, color: fatColor)
                        }
                        .frame(maxHeight: 100)
                    }
                    .frame(maxHeight: .infinity)
                }
            } else {
                Spacer(minLength: 0)
                Text("Open Bocado to update today’s totals.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, small ? 0 : 4)
        .padding(.top, small ? 0 : 4)
        .padding(.bottom, small ? 0 : 2)
    }
    private func number(_ value: Double?, decimals: Int = 0) -> String {
        value.map { $0.formatted(.number.precision(.fractionLength(0...decimals))) } ?? "—"
    }
    private func calorieRing(_ data: DailyWidgetSnapshot) -> some View {
        let lineWidth: CGFloat = small ? 5 : 7
        return Circle()
            .strokeBorder(green.opacity(0.12), lineWidth: lineWidth)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                Circle().inset(by: lineWidth / 2).trim(from: 0, to: data.energyProgress ?? 0)
                    .stroke(green, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .overlay {
                GeometryReader { proxy in
                    let diameter = proxy.size.width
                    VStack(spacing: 1) {
                        Text(number(data.energy))
                            .font(.system(size: diameter * 0.28, weight: .semibold, design: .rounded))
                            .minimumScaleFactor(0.5).lineLimit(1)
                            .frame(width: diameter * 0.65)
                        Text("kcal").font(.system(size: small ? 9 : 11)).foregroundStyle(.secondary)
                    }
                    .frame(width: diameter, height: diameter)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Calories consumed")
            .accessibilityValue("\(number(data.energy)) kcal")
    }
    private func remaining(_ data: DailyWidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let remaining = data.remainingEnergy {
                Text(number(remaining)).font(.system(size: 15, weight: .semibold, design: .rounded)).foregroundStyle(green)
                    .lineLimit(1).minimumScaleFactor(0.5)
                Text("kcal remaining").font(.system(size: 9)).foregroundStyle(.secondary)
                    .lineLimit(2).minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Bocado").font(.caption.weight(.semibold)).foregroundStyle(green)
            }
        }
    }
    private func bar(_ value: Double?, goal: Double?, color: Color) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.16))
                Capsule().fill(color).frame(width: proxy.size.width * (DailyWidgetSnapshot.progress(value, goal: goal) ?? 0))
            }
        }.frame(height: small ? 4 : 5).accessibilityHidden(true)
    }
    private func macroColumn(_ label: LocalizedStringKey, _ value: Double?, goal: Double?, color: Color,
                             shortLabel: LocalizedStringKey? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(shortLabel ?? label).font(.system(size: 9)).foregroundStyle(.secondary)
                .lineLimit(1).accessibilityLabel(Text(label))
            Text("\(number(value)) g").font(.system(size: 11, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.65)
                .frame(height: 13)
            bar(value, goal: goal, color: color)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func macroRow(_ label: LocalizedStringKey, _ value: Double?, goal: Double?, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(label).font(.system(size: 12))
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 2)
                if let goal {
                    Text(number(value, decimals: 1)).font(.system(size: 12, weight: .semibold))
                        .accessibilityLabel("\(number(value, decimals: 1)) g")
                    Text("/ \(number(goal)) g").font(.system(size: 11)).foregroundStyle(.secondary)
                        .accessibilityLabel("of \(number(goal)) g")
                } else {
                    Text("\(number(value, decimals: 1)) g").font(.system(size: 12, weight: .semibold))
                }
            }.lineLimit(1).minimumScaleFactor(0.65)
                .accessibilityElement(children: .combine)
            bar(value, goal: goal, color: color)
        }
    }
}

struct BocadoDailyWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: DailyWidgetSnapshot.kind, provider: DailyProvider()) { entry in
            DailyWidgetView(entry: entry)
        }
        .configurationDisplayName("Daily nutrition")
        .description("Your calories, protein, carbs and fat for today.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@available(iOS 26.0, *)
struct BocadoPushDailyWidget: Widget {
    var body: some WidgetConfiguration {
        BocadoDailyWidget().body.pushHandler(DailyWidgetPushHandler.self)
    }
}

@main struct BocadoWidgetBundle: WidgetBundle {
    var body: some Widget { compatibleWidget }

    // The availability erasure keeps the same widget kind on iOS 18–25.
    private var compatibleWidget: some Widget {
        if #available(iOS 26.0, *) {
            return WidgetBundleBuilder.buildOptional(WidgetBundleBuilder.buildLimitedAvailability(BocadoPushDailyWidget()))
        } else {
            return WidgetBundleBuilder.buildOptional(WidgetBundleBuilder.buildLimitedAvailability(BocadoDailyWidget()))
        }
    }
}
