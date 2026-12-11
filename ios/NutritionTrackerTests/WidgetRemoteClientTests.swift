import XCTest
@testable import nutrition_tracker

private final class WidgetURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@MainActor private final class WidgetMemory {
    var credential: WidgetReadCredential? = WidgetReadCredential(token: "read-only-widget-token", ownerID: "owner",
        sessionFingerprint: "session-binding", expiresAt: .now.addingTimeInterval(3600))
    var snapshot: DailyWidgetSnapshot? = DailyWidgetSnapshot(dayStart: Date(timeIntervalSince1970: 1796958000),
        dayEnd: Date(timeIntervalSince1970: 1797044400), updatedAt: .now, energy: 100,
        protein: 10, carbohydrates: 20, fat: 5, ownerID: "owner", serverRevision: 1, source: "manual")
    func client() -> WidgetRemoteClient {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [WidgetURLProtocol.self]
        return WidgetRemoteClient(network: URLSession(configuration: config), loadCredential: { self.credential },
            saveCredential: { self.credential = $0 }, readSnapshot: { self.snapshot }, writeSnapshot: { self.snapshot = $0 })
    }
}

@MainActor final class WidgetRemoteClientTests: XCTestCase {
    private func wire(_ snapshot: DailyWidgetSnapshot, health: Bool = false) throws -> Data {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let object = try JSONSerialization.jsonObject(with: encoder.encode(snapshot))
        return try JSONSerialization.data(withJSONObject: ["snapshot": object, "requiresLocalHealth": health])
    }

    func testWidgetFetchesNewTotalsWithoutOpeningTheApp() async throws {
        let memory = WidgetMemory()
        var latest = memory.snapshot!; latest.energy = 900; latest.serverRevision = 2
        let data = try wire(latest)
        WidgetURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/widget/today")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer read-only-widget-token")
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
            return (200, data)
        }
        let result = await memory.client().refresh()
        XCTAssertEqual(result?.energy, 900)
        XCTAssertEqual(memory.snapshot?.serverRevision, 2)
    }

    func testOfflineFetchKeepsLastSavedTotals() async {
        let memory = WidgetMemory(); let original = memory.snapshot
        WidgetURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        let result = await memory.client().refresh()
        XCTAssertEqual(result, original)
        XCTAssertEqual(memory.snapshot, original)
    }

    func testRevokedWidgetAccessClearsOnlyItsSavedAccessAndData() async {
        let memory = WidgetMemory()
        WidgetURLProtocol.handler = { _ in (401, Data()) }
        let result = await memory.client().refresh()
        XCTAssertNil(result)
        XCTAssertNil(memory.credential)
        XCTAssertNil(memory.snapshot)
    }

    func testWrongAccountResponseNeverReplacesTheCache() async throws {
        let memory = WidgetMemory(); let original = memory.snapshot
        var other = original!; other.ownerID = "other-account"; other.energy = 9999
        let data = try wire(other)
        WidgetURLProtocol.handler = { _ in (200, data) }
        let result = await memory.client().refresh()
        XCTAssertEqual(result, original)
        XCTAssertEqual(memory.snapshot, original)
    }

    func testLocalHealthMergeRequiresSameOwnerDayAndSource() {
        let memory = WidgetMemory()
        var cached = memory.snapshot!; cached.source = "health"
        var remote = cached; remote.energy = nil; remote.energyGoal = 2200; remote.serverRevision = 2
        let response = WidgetDayResponse(snapshot: remote, requiresLocalHealth: true)
        XCTAssertEqual(response.resolved(using: cached).energy, 100)
        XCTAssertEqual(response.resolved(using: cached).energyGoal, 2200)
        cached.source = "manual"
        XCTAssertNil(response.resolved(using: cached).energy)
        cached.source = "health"; cached.ownerID = "other"
        XCTAssertNil(response.resolved(using: cached).energy)
    }

    func testOlderAppCacheCannotUndoAnIndependentWidgetRefresh() throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let memory = WidgetMemory()
        var newer = memory.snapshot!; newer.serverRevision = 10; newer.energy = 900
        try DailyWidgetSnapshot.write(newer, to: url)
        try DailyWidgetSnapshot.write(memory.snapshot, to: url)
        var saved = try JSONDecoder().decode(DailyWidgetSnapshot.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.serverRevision, 10)
        XCTAssertEqual(saved.energy, 900)
        var differentAccount = newer; differentAccount.ownerID = "other"; differentAccount.serverRevision = 0
        try DailyWidgetSnapshot.write(differentAccount, to: url)
        saved = try JSONDecoder().decode(DailyWidgetSnapshot.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.ownerID, "other")
    }

    func testServerFractionalTimestampsDecode() throws {
        let data = Data(#"{"snapshot":{"dayStart":"2026-12-11T03:00:00Z","dayEnd":"2026-12-12T03:00:00Z","updatedAt":"2026-12-11T14:30:00.123456Z","energy":900,"hasConflict":false,"ownerID":"owner","serverRevision":2},"requiresLocalHealth":false}"#.utf8)
        let decoded = try WidgetRemoteClient.decoder().decode(WidgetDayResponse.self, from: data)
        XCTAssertEqual(decoded.snapshot.energy, 900)
        XCTAssertEqual(decoded.snapshot.serverRevision, 2)
    }
}
