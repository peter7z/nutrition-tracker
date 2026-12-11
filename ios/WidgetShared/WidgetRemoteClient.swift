import Foundation
import Security
import WidgetKit

struct WidgetReadCredential: Codable, Equatable {
    let token: String
    let ownerID: String
    let sessionFingerprint: String
    let expiresAt: Date
}

@MainActor enum WidgetCredentialStore {
    private static var query: [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.pedrozunino.bocado.widget-read",
            kSecAttrAccount as String: "current-account"]
        if let group = Bundle.main.object(forInfoDictionaryKey: "BocadoWidgetKeychainGroup") as? String {
            query[kSecAttrAccessGroup as String] = group
        }
        return query
    }
    static func load() -> WidgetReadCredential? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(WidgetReadCredential.self, from: data)
    }
    static func save(_ credential: WidgetReadCredential?) throws {
        guard let credential else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw WidgetRemoteError.storage }
            return
        }
        let data = try JSONEncoder().encode(credential)
        let update: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var addition = query; addition.merge(update) { _, new in new }
            guard SecItemAdd(addition as CFDictionary, nil) == errSecSuccess else { throw WidgetRemoteError.storage }
        } else if status != errSecSuccess { throw WidgetRemoteError.storage }
    }
}

enum WidgetRemoteError: Error { case storage, request, wrongAccount }

struct WidgetDayResponse: Decodable {
    var snapshot: DailyWidgetSnapshot
    let requiresLocalHealth: Bool

    func resolved(using cached: DailyWidgetSnapshot?) -> DailyWidgetSnapshot {
        guard requiresLocalHealth, let cached, cached.ownerID == snapshot.ownerID,
              cached.dayStart == snapshot.dayStart, cached.source == "health" else { return snapshot }
        var merged = snapshot
        merged.energy = cached.energy; merged.protein = cached.protein
        merged.carbohydrates = cached.carbohydrates; merged.fat = cached.fat
        return merged
    }
}

@MainActor struct WidgetRemoteClient {
    var network: URLSession = .shared
    var loadCredential: () -> WidgetReadCredential? = { WidgetCredentialStore.load() }
    var saveCredential: (WidgetReadCredential?) throws -> Void = { try WidgetCredentialStore.save($0) }
    var readSnapshot: () -> DailyWidgetSnapshot? = { DailyWidgetSnapshot.read() }
    var writeSnapshot: (DailyWidgetSnapshot?) throws -> Void = { try DailyWidgetSnapshot.write($0) }
    var base = URL(string: "https://bocado-api-929368612596.us-east1.run.app")!

    static func environment(profile: Data? = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision").flatMap { try? Data(contentsOf: $0) }) -> String {
        guard let profile, let start = profile.range(of: Data("<?xml".utf8))?.lowerBound,
              let end = profile.range(of: Data("</plist>".utf8), in: start..<profile.endIndex)?.upperBound,
              let value = try? PropertyListSerialization.propertyList(from: profile[start..<end], format: nil) as? [String: Any],
              let entitlements = value["Entitlements"] as? [String: Any] else { return "production" }
        return entitlements["aps-environment"] as? String == "development" ? "sandbox" : "production"
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text) else { throw WidgetRemoteError.request }
            return date
        }
        return decoder
    }

    private func cached(for credential: WidgetReadCredential) -> DailyWidgetSnapshot? {
        readSnapshot().flatMap { $0.ownerID == credential.ownerID ? $0 : nil }
    }

    func refresh() async -> DailyWidgetSnapshot? {
        guard let credential = loadCredential() else { return readSnapshot() }
        guard credential.expiresAt > .now else { return nil }
        do {
            var request = URLRequest(url: base.appendingPathComponent("v1/widget/today"))
            request.timeoutInterval = 12
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("Bearer " + credential.token, forHTTPHeaderField: "Authorization")
            let (data, response) = try await network.data(for: request)
            guard loadCredential() == credential else { return nil }
            guard let response = response as? HTTPURLResponse else { throw WidgetRemoteError.request }
            if response.statusCode == 401 {
                try saveCredential(nil)
                try writeSnapshot(nil)
                return nil
            }
            guard response.statusCode == 200 else { throw WidgetRemoteError.request }
            let day = try Self.decoder().decode(WidgetDayResponse.self, from: data)
            guard day.snapshot.ownerID == credential.ownerID else { throw WidgetRemoteError.wrongAccount }
            try writeSnapshot(day.resolved(using: cached(for: credential)))
            return cached(for: credential)
        } catch {
            return loadCredential() == credential ? cached(for: credential) : nil
        }
    }

    func register(token: Data, configured: Bool = true) async {
        guard let credential = loadCredential(), credential.expiresAt > .now else { return }
        do {
            var request = URLRequest(url: base.appendingPathComponent("v1/widget/push"))
            request.httpMethod = configured ? "PUT" : "DELETE"; request.timeoutInterval = 8
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer " + credential.token, forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONEncoder().encode(["token": token.map { String(format: "%02x", $0) }.joined(),
                "environment": Self.environment()])
            _ = try await network.data(for: request)
        } catch { /* The timeline provider and app activation retry token registration. */ }
    }

    func registerCurrentPushInfo() async {
        if #available(iOS 26.0, *), let info = await WidgetCenter.shared.currentPushInfo {
            await register(token: info.token)
        }
    }
}

@available(iOS 26.0, *)
struct DailyWidgetPushHandler: WidgetPushHandler {
    func pushTokenDidChange(_ pushInfo: WidgetPushInfo, widgets: [WidgetInfo]) {
        Task { @MainActor in
            await WidgetRemoteClient().register(token: pushInfo.token,
                configured: widgets.contains { $0.kind == DailyWidgetSnapshot.kind })
        }
    }
}
