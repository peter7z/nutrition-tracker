import Foundation

/// Keeps native offsets out of SwiftUI state and publishes only the latest
/// position every 200 ms, even during a continuous gesture or deceleration.
@MainActor
final class ProgressWeightScroll {
    private(set) var position: Date?
    private var pendingUpdate: Task<Void, Never>?

    func track(_ position: Date, onUpdate: @escaping (Date) -> Void) {
        guard position != self.position else { return }
        self.position = position
        guard pendingUpdate == nil else { return }
        pendingUpdate = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) }
            catch { return }
            guard let self, let latest = self.position else { return }
            self.pendingUpdate = nil
            onUpdate(latest)
        }
    }

    func jump(to position: Date?) {
        pendingUpdate?.cancel()
        pendingUpdate = nil
        self.position = position
    }
}
