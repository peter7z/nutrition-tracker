import Foundation
import CryptoKit
import WidgetKit
import OSLog

/// The extension receives only a revocable, read-only credential for today's totals.
/// The full Bocado login remains private to the app.
@MainActor final class WidgetRemoteAccess {
    private var requested: String?
    private var prepared: String?
    private var task: Task<Void, Never>?

    func synchronize(account: AccountSession) {
        guard let session = account.session else {
            task?.cancel(); task = nil; requested = nil; prepared = nil
            try? WidgetCredentialStore.save(nil)
            try? DailyWidgetSnapshot.write(nil)
            return
        }
        let fingerprint = SHA256.hash(data: Data(session.token.utf8)).map { String(format: "%02x", $0) }.joined()
        if let stored = WidgetCredentialStore.load(), stored.sessionFingerprint == fingerprint,
           stored.ownerID == session.user_id.lowercased(), stored.expiresAt > .now {
            guard prepared != fingerprint else { return }
            prepared = fingerprint
            Task { await WidgetRemoteClient().registerCurrentPushInfo() }
            return
        }
        guard requested != fingerprint else { return }
        task?.cancel(); requested = fingerprint; prepared = nil
        // Clear access to the previous account before making any network request.
        try? WidgetCredentialStore.save(nil)
        task = Task { [weak self] in
            do {
                let received = try await account.makeWidgetSession()
                try Task.checkCancellation()
                guard let self, account.session == session, self.requested == fingerprint,
                      received.user_id == session.user_id, let expiresAt = received.expirationDate else { return }
                try WidgetCredentialStore.save(WidgetReadCredential(token: received.token, ownerID: received.user_id.lowercased(),
                    sessionFingerprint: fingerprint, expiresAt: expiresAt))
                self.prepared = fingerprint
                WidgetCenter.shared.reloadTimelines(ofKind: DailyWidgetSnapshot.kind)
                await WidgetRemoteClient().registerCurrentPushInfo()
            } catch is CancellationError { }
            catch {
                Logger(subsystem: "com.pedrozunino.bocado", category: "Widget")
                    .warning("Independent widget access deferred; local totals remain available")
            }
            guard let self, self.requested == fingerprint else { return }
            self.requested = nil; self.task = nil
        }
    }
}
