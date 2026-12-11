import SwiftUI
import Foundation

@main struct NutritionTrackerApp: App {
    @UIApplicationDelegateAdaptor(HealthBackgroundAppDelegate.self) private var appDelegate
    @State private var account: AccountSession
    @State private var health: HealthSyncModel
    @State private var weights = HealthBackgroundRuntime.shared.weights
    @State private var nutritionHealth = HealthNutritionUpload()
    @State private var bodyMeasurementHealth = HealthBackgroundRuntime.shared.measurements
    private let history: LegacyHistory
    private let uiTesting: Bool
    init() {
        #if DEBUG
        uiTesting = ProcessInfo.processInfo.arguments.contains("--ui-testing")
        let testURL = URL.temporaryDirectory.appendingPathComponent("nutrition-ui-testing.json")
        let testHealthURL = URL.temporaryDirectory.appendingPathComponent("health-ui-testing.json")
        if uiTesting && ProcessInfo.processInfo.arguments.contains("--reset-ui-testing") {
            try? FileManager.default.removeItem(at: testURL)
            try? FileManager.default.removeItem(at: testHealthURL)
        }
        if uiTesting && ProcessInfo.processInfo.arguments.contains("--seed-ui-testing") {
            try? JSONEncoder().encode(CompanionTestFixture.history(on: .now)).write(to: testURL, options: .atomic)
        }
        if uiTesting && ProcessInfo.processInfo.arguments.contains("--seed-progress-ui-testing") {
            try? JSONEncoder().encode(CompanionTestFixture.progress(on: .now)).write(to: testURL, options: .atomic)
        }
        history = uiTesting ? LegacyHistory(ownerID: nil) : .stored()
        _health = State(initialValue: uiTesting ? HealthSyncModel(persistence: HealthFileRepository(fileURL: testHealthURL)) : HealthBackgroundRuntime.shared.health)
        #else
        uiTesting = false
        history = .stored()
        _health = State(initialValue: HealthBackgroundRuntime.shared.health)
        #endif
        #if DEBUG
        _account = State(initialValue: uiTesting ? AccountUITestFixture.makeSession() : HealthBackgroundRuntime.shared.account)
        #else
        _account = State(initialValue: HealthBackgroundRuntime.shared.account)
        #endif
    }
    var body: some Scene {
        WindowGroup {
            AccountTrackingRoot(history: history, uiTesting: uiTesting)
                .environment(account).environment(health).environment(weights).environment(nutritionHealth)
                .environment(bodyMeasurementHealth).environment(\.legacyHistory, history)
                .preferredColorScheme(testAppearance)
        }
    }
    private var testAppearance: ColorScheme? {
        #if DEBUG
        guard uiTesting else { return nil }
        if ProcessInfo.processInfo.arguments.contains("--ui-testing-dark") { return .dark }
        if ProcessInfo.processInfo.arguments.contains("--ui-testing-light") { return .light }
        #endif
        return nil
    }
}

/// Server diary with account-scoped caching; Health nutrition export is opt-in.
private struct AccountTrackingRoot: View {
    @Environment(AccountSession.self) private var account
    @Environment(HealthSyncModel.self) private var health
    @Environment(HealthWeightUpload.self) private var weights
    @Environment(HealthNutritionUpload.self) private var nutritionHealth
    @Environment(HealthBodyMeasurementUpload.self) private var bodyMeasurementHealth
    @State private var nutrition: NutritionStore
    private let history: LegacyHistory
    private let uiTesting: Bool
    init(history: LegacyHistory, uiTesting: Bool) {
        self.history = history; self.uiTesting = uiTesting
        let url = uiTesting ? URL.temporaryDirectory.appendingPathComponent("nutrition-ui-testing.json") : history.fileURL
        _nutrition = State(initialValue: uiTesting ? NutritionStore(persistence: NutritionFileRepository(fileURL: url)) : HealthBackgroundRuntime.shared.nutrition)
    }
    @Environment(\.scenePhase) private var scenePhase

    private func updateWidget() {
        guard !uiTesting else { return }
        let owner = nutrition.ownerID == account.session?.user_id ? account.session?.user_id : nil
        DailyWidgetPublisher.publish(nutrition: nutrition.snapshot, health: health.snapshot, owner: owner, healthCacheAvailable: !health.storageNeedsRecovery)
    }

    private var backgroundConfiguration: String {
        "\(account.session?.user_id ?? ""):\(weights.isEnabled):\(bodyMeasurementHealth.isEnabled):\(health.snapshot.isConnected):\(health.snapshot.configuration?.metrics.contains(.weight) == true)"
    }
    var body: some View {
        Group {
            if account.session == nil {
                LoginView()
            } else if !uiTesting && nutrition.ownerID != account.session?.user_id {
                ProgressView("Syncing diary…")
            } else {
                ContentView(refreshOnActivation: !uiTesting)
                    .id(account.session?.user_id)
            }
        }
            .environment(nutrition)
            .environment(\.legacyHistory, account.session.map { LegacyHistory(ownerID: UUID(uuidString: $0.user_id)) } ?? history)
            .onChange(of: nutrition.snapshot) { _, _ in updateWidget() }
            .onChange(of: health.snapshot) { _, _ in updateWidget() }
            .onChange(of: account.session?.user_id) { _, _ in updateWidget() }
            .onChange(of: scenePhase) { _, phase in
                updateWidget()
                if !uiTesting && phase == .background { HealthBackgroundRuntime.shared.scheduleDiaryRefresh() }
                if !uiTesting && phase == .active { HealthBackgroundRuntime.shared.widgetAccess.synchronize(account: account) }
            }
            .onChange(of: backgroundConfiguration) { _, _ in
                guard !uiTesting else { return }
                HealthBackgroundRuntime.shared.configure()
            }
            .onChange(of: nutrition.snapshot.entries) { _, entries in
                guard !uiTesting, account.session != nil else { return }
                Task { await nutritionHealth.syncIfEnabled(entries: entries, owner: account.session?.user_id) }
            }
            .task(id: account.session?.user_id) {
                guard !uiTesting else { return }
                nutrition.selectAccount(account.session?.user_id)
                updateWidget()
                weights.selectAccount(account.session?.user_id)
                nutritionHealth.selectAccount(account.session?.user_id)
                bodyMeasurementHealth.selectAccount(account.session?.user_id)
                HealthBackgroundRuntime.shared.configure()
                HealthBackgroundRuntime.shared.scheduleDiaryRefresh()
                guard account.session != nil else { return }
                await nutrition.refresh(account: account)
                await weights.sync(account: account, health: health)
                await nutritionHealth.syncIfEnabled(entries: nutrition.snapshot.entries, owner: account.session?.user_id)
                await bodyMeasurementHealth.sync(account: account)
            }
    }
}
