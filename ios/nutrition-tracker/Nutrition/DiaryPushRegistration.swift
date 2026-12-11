import Foundation
import OSLog

struct PushDeviceReceipt: Decodable {
    let registered: Bool
    let push_enabled: Bool
}

/// Silent pushes are invalidations only; the authenticated diary remains the source of truth.
enum DiaryPushEvent {
    static func isDiaryChange(_ info: [AnyHashable: Any]) -> Bool {
        guard let aps = info["aps"] as? [String: Any], aps["content-available"] as? Int == 1,
              let bocado = info["bocado"] as? [String: Any] else { return false }
        return bocado["event"] as? String == "diary-changed"
    }
}

@MainActor final class DiaryPushRegistration {
    private struct Registration: Equatable {
        let token: String
        let session: ServerSession
    }
    private var token: String?
    private var accepted: Registration?
    private var requested: Registration?
    private var task: Task<Void, Never>?
    private let environment: String

    init(environment: String? = nil) {
        self.environment = environment ?? Self.environment(profile: Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { try? Data(contentsOf: $0) })
    }

    // Release builds installed directly by Xcode also use sandbox APNs. Read the
    // signed provisioning profile rather than guessing from the build configuration.
    static func environment(profile: Data?) -> String {
        guard let profile,
              let start = profile.range(of: Data("<?xml".utf8))?.lowerBound,
              let end = profile.range(of: Data("</plist>".utf8), in: start..<profile.endIndex)?.upperBound,
              let value = try? PropertyListSerialization.propertyList(from: profile[start..<end], format: nil) as? [String: Any],
              let entitlements = value["Entitlements"] as? [String: Any] else { return "production" }
        return entitlements["aps-environment"] as? String == "development" ? "sandbox" : "production"
    }

    func receivedToken(_ data: Data, account: AccountSession) {
        token = data.map { String(format: "%02x", $0) }.joined()
        synchronize(account: account)
    }

    func synchronize(account: AccountSession) {
        guard let token, let session = account.session else {
            task?.cancel(); task = nil; requested = nil; accepted = nil
            return
        }
        let desired = Registration(token: token, session: session)
        guard accepted != desired, requested != desired else { return }
        task?.cancel()
        requested = desired
        task = Task { [weak self] in
            do {
                let receipt = try await account.registerPushDevice(token: token, environment: self?.environment ?? "production")
                try Task.checkCancellation()
                guard let self, account.session == session, self.requested == desired else { return }
                if receipt.registered { self.accepted = desired }
            } catch is CancellationError { }
            catch {
                Logger(subsystem: "com.pedrozunino.bocado", category: "Push")
                    .warning("Push registration deferred; scheduled refresh remains available")
            }
            guard let self, self.requested == desired else { return }
            self.requested = nil; self.task = nil
        }
    }
}
