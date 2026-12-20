import AVFoundation
import XCTest
@testable import someCamera

/// Runs only on a phone: `xcodebuild test -scheme someCamera -destination 'platform=iOS,name=<phone>'`.
/// Open someCamera once and allow the camera first; tests can't answer the permission prompt.
final class DeviceCaptureTests: XCTestCase {
    private var service: CaptureService!
    private var log: EventLog!
    private var table: CameraCapabilities!

    override func setUp() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone: the simulator has no camera.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw XCTSkip("Open someCamera once and allow the camera, then run again.")
        }
        service = CaptureService()
        log = EventLog(service)
        table = await service.start()
        let running = await log.wait { if case .running(let r) = $0 { r } else { nil } }
        XCTAssertEqual(running, true, "session did not start")
        #endif
    }

    override func tearDown() async throws {
        await service?.stop()
    }

    /// Ticket 1.13: every lens in the table starts and takes one shot.
    func testEveryLensStartsAndShoots() async throws {
        XCTAssertFalse(table.lenses.isEmpty)
        for lens in table.lenses {
            try await service.select(lensID: lens.id)
            let changed = await log.wait { if case .lensChanged(let l) = $0, l.id == lens.id { l } else { nil } }
            XCTAssertNotNil(changed, "\(lens.name) did not start")
            guard lens.supportsBayerRAW || lens.supportsProRAW else { continue }
            let kind: RawKind = lens.supportsBayerRAW ? .bayer : .proRAW
            try await waitUntilReady()
            try await service.capture(kind, pressedAt: .now)
            let photo = await log.wait(timeout: .seconds(10)) { if case .photoReceived(let t) = $0 { t } else { nil } }
            XCTAssertNotNil(photo, "\(lens.name) took no photo")
        }
        attach(table.json(), name: "capabilities-\(table.model)")
    }

    /// Ticket 1.13: press-to-ready under 100 ms for each shot of a five-press burst, per format, on the main lens.
    func testPressToReadyUnder100ms() async throws {
        let main = try XCTUnwrap(table.mainLens)
        try await service.select(lensID: main.id)
        var report: [String] = []
        for kind in RawKind.allCases where main.supports(kind) {
            var times: [Double] = []
            for _ in 0..<5 {
                try await waitUntilReady()
                try await service.capture(kind, pressedAt: .now)
                let t = await log.wait { if case .shotReady(let t) = $0 { t } else { nil } }
                times.append(try XCTUnwrap(t?.pressToReadyMs, "no ready for \(kind)"))
            }
            report.append("\(kind.rawValue): " + times.map { String(format: "%.1f", $0) }.joined(separator: ", ") + " ms")
            for (i, ms) in times.enumerated() {
                XCTAssertLessThan(ms, 100, "\(kind) shot \(i + 1) took \(ms) ms to be ready")
            }
        }
        let text = "\(table.model) iOS \(table.systemVersion)\n" + report.joined(separator: "\n")
        print(text)
        attach(text, name: "press-to-ready")
    }

    private func attach(_ text: String, name: String) {
        let a = XCTAttachment(string: text)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    private func waitUntilReady() async throws {
        // Gives the output up to 200 ms to report ready again after the last shot.
        _ = await log.wait(timeout: .milliseconds(200)) { if case .readiness(true) = $0 { true } else { nil } }
    }
}
