import Foundation
import Testing
@testable import camraw

/// Collects events from a capture service so a test can wait for the one it needs.
actor EventLog {
    private var seen: [CaptureEvent] = []
    private var task: Task<Void, Never>?

    init(_ service: CaptureServicing) {
        let events = service.events
        task = nil
        Task { await self.listen(events) }
    }

    private func listen(_ events: AsyncStream<CaptureEvent>) async {
        for await e in events { seen.append(e) }
    }

    /// Returns and clears everything seen so far.
    func drain() -> [CaptureEvent] {
        defer { seen = [] }
        return seen
    }

    /// Waits up to `timeout` for an event `match` accepts, and returns what it extracted.
    func wait<T: Sendable>(timeout: Duration = .seconds(30), _ match: @Sendable (CaptureEvent) -> T?) async -> T? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            for i in seen.indices {
                if let hit = match(seen[i]) {
                    // Remove only the match: events skipped on the way may be what the next wait is for.
                    seen.remove(at: i)
                    return hit
                }
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }
}

/// Waits for `done`, long enough for a slow CI machine. False if it never came.
@MainActor
func eventually(_ done: @MainActor () async -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + .seconds(30)
    while ContinuousClock.now < deadline {
        if await done() { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return await done()
}

@Suite("Fake capture service")
struct FakeCaptureTests {
    func makeFake(_ fixture: String = "synthetic-three-lens") throws -> (FakeCaptureService, CameraCapabilities, EventLog) {
        let table = try CameraCapabilities.fixture(named: fixture)
        let fake = FakeCaptureService(capabilities: table, busyTime: .milliseconds(10), photoTime: .milliseconds(20))
        return (fake, table, EventLog(fake))
    }

    @Test("Starts on the main lens and reports the fixture")
    func start() async throws {
        let (fake, table, log) = try makeFake()
        let reported = await fake.start()
        #expect(reported.lenses == table.lenses)
        let lens = await log.wait { if case .lensChanged(let l) = $0 { l } else { nil } }
        #expect(lens?.id == table.mainLens?.id)
    }

    @Test("Switches lens and takes a shot")
    func switchAndShoot() async throws {
        let (fake, table, log) = try makeFake()
        _ = await fake.start()
        let ultraWide = try #require(table.backLenses.first)
        try await fake.select(lensID: ultraWide.id)
        let changed = await log.wait { if case .lensChanged(let l) = $0, l.id == ultraWide.id { l } else { nil } }
        #expect(changed != nil)

        try await fake.capture(.bayer, pressedAt: .now)
        let ready = await log.wait { if case .shotReady(let t) = $0 { t } else { nil } }
        let photo = await log.wait { if case .photoReceived(let t) = $0 { t } else { nil } }
        #expect(ready?.pressToReadyMs != nil)
        #expect(photo?.id == ready?.id)
        #expect(photo?.pressToPhotoMs ?? 0 >= ready?.pressToReadyMs ?? .infinity)
    }

    @Test("Refuses ProRAW on a phone without it")
    func refusesProRAW() async throws {
        let (fake, _, _) = try makeFake("synthetic-single-lens")
        _ = await fake.start()
        await #expect(throws: CaptureError.unsupported(.proRAW)) {
            try await fake.capture(.proRAW, pressedAt: .now)
        }
    }

    @Test("Refuses a lens that isn't in the table")
    func unknownLens() async throws {
        let (fake, _, _) = try makeFake()
        await #expect(throws: CaptureError.unknownLens("nope")) {
            try await fake.select(lensID: "nope")
        }
    }

    @Test("Five quick shots come back in order")
    func burst() async throws {
        let (fake, _, log) = try makeFake()
        _ = await fake.start()
        var ids: [Int64] = []
        for _ in 0..<5 {
            try await fake.capture(.bayer, pressedAt: .now)
            if let t = await log.wait({ if case .shotReady(let t) = $0 { t } else { nil } }) { ids.append(t.id) }
        }
        #expect(ids == ids.sorted())
        #expect(ids.count == 5)
    }
}
