import AVFoundation
import XCTest
@testable import camraw

/// Phone only. Ticket 2.3: five presses 150 ms apart give five photos, in press order, on the main lens, in Bayer
/// and in ProRAW at the largest size (where the queue really fills).
final class QuickPressTests: XCTestCase {
    func testFivePressesFivePhotos() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        let service = CaptureService()
        let log = EventLog(service)
        let table = await service.start()
        _ = await log.wait { if case .running(let r) = $0 { r } else { nil } }
        guard let main = table.mainLens else { return XCTFail("No main lens") }
        var lines = [table.model]
        for kind in [CaptureKind.bayer, .proRAW] where main.supports(kind) {
            let largest = kind == .proRAW ? main.maxPhotoDimensions.max { $0.pixels < $1.pixels } : nil
            try await service.prepare(kind, maxDimensions: largest)
            try await Task.sleep(for: .seconds(1))
            for _ in 0..<5 {
                try await service.press(kind, pressedAt: .now)
                try await Task.sleep(for: .milliseconds(150))
            }
            var photos: [ShotTiming] = []
            for _ in 0..<5 {
                guard let t = await log.wait(timeout: .seconds(15), { if case .photoReceived(let t) = $0 { t } else { nil } })
                else { break }
                photos.append(t)
            }
            let line = "\(kind) \(largest.map { "\($0.width)x\($0.height)" } ?? "default"): \(photos.count) photos, ids in order \(photos.map(\.id) == photos.map(\.id).sorted()), press→photo ms \(photos.map { Int($0.pressToPhotoMs ?? -1) })"
            lines.append(line)
            print("PRESS " + line)
            XCTAssertEqual(photos.count, 5, "\(kind)")
            XCTAssertEqual(photos.map(\.id), photos.map(\.id).sorted(), "\(kind) out of order")
            try await Task.sleep(for: .seconds(2))
        }
        await service.stop()
        let a = XCTAttachment(string: lines.joined(separator: "\n"))
        a.name = "quick-presses"
        a.lifetime = .keepAlways
        add(a)
        #endif
    }
}

extension QuickPressTests {
    /// One press, then every event for 4 s: how many shots and photos does a single press make? Repeated after a
    /// prepare() switch, which is what the mode switch does.
    func testOnePressEvents() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        let service = CaptureService()
        let log = EventLog(service)
        let table = await service.start()
        _ = await log.wait { if case .running(let r) = $0 { r } else { nil } }
        guard let main = table.mainLens else { return XCTFail("No main lens") }
        for (step, kind) in [(1, CaptureKind.bayer), (2, .proRAW), (3, .bayer), (4, .processed)] where main.supports(kind) {
            try await service.prepare(kind, maxDimensions: nil)
            try await Task.sleep(for: .seconds(1))
            _ = await log.drain()
            try await service.press(kind, pressedAt: .now)
            try await Task.sleep(for: .seconds(4))
            let events = await log.drain()
            var ready: [Int64] = [], photos: [Int64] = [], sizes: [String] = []
            for e in events {
                if case .shotReady(let t) = e { ready.append(t.id) }
                if case .photoReceived(let t) = e { photos.append(t.id); sizes.append("\(t.width)x\(t.height)") }
            }
            print("ONEPRESS step \(step) \(kind): shotReady ids \(ready), photo ids \(photos), sizes \(sizes)")
            XCTAssertEqual(photos.count, 1, "step \(step) \(kind)")
        }
        await service.stop()
        #endif
    }
}
