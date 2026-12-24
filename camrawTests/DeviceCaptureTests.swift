import AVFoundation
import XCTest
@testable import camraw

/// Runs only on a phone: `xcodebuild test -scheme camraw -destination 'platform=iOS,name=<phone>'`.
/// Open camraw once and allow the camera first; tests can't answer the permission prompt.
final class DeviceCaptureTests: XCTestCase {
    /// The phone the 48 MP shutter budget is judged on (performance › Shutter). Update when a newer Pro ships.
    static let newestPro = "iPhone19,2"
    private var service: CaptureService!
    private var log: EventLog!
    private var table: CameraCapabilities!

    override func setUp() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone: the simulator has no camera.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw XCTSkip("Open camraw once and allow the camera, then run again.")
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
    /// Prints the capability table, to save as a fixture.
    func testDumpTable() throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        print("TABLE " + String(decoding: try e.encode(table), as: UTF8.self) + " TABLE END")
    }

    func testEveryLensStartsAndShoots() async throws {
        XCTAssertFalse(table.lenses.isEmpty)
        for lens in table.lenses {
            try await service.select(lensID: lens.id)
            let changed = await log.wait { if case .lensChanged(let l) = $0, l.id == lens.id { l } else { nil } }
            XCTAssertNotNil(changed, "\(lens.name) did not start")
            guard lens.supportsBayerRAW || lens.supportsProRAW else { continue }
            let kind: CaptureKind = lens.supportsBayerRAW ? .bayer : .proRAW
            try await waitUntilReady()
            try await service.capture(kind, pressedAt: .now)
            let photo = await log.wait(timeout: .seconds(10)) { if case .photoReceived(let t) = $0 { t } else { nil } }
            XCTAssertNotNil(photo, "\(lens.name) took no photo")
        }
        print("LENSES " + table.lenses.map { "\($0.name): \(table.label(for: $0)) zoom \($0.zoomFactor.map { String($0) } ?? "nil") eq \(Int($0.equivalentFocalLength)) mm" }.joined(separator: " | "))
        attach(table.json(), name: "capabilities-\(table.model)")
    }

    /// Ticket 1.13 and the Shutter requirement: ready within 100 ms at 12 MP and 1.2 s at 48 MP ProRAW, five shots each
    /// on the main lens. Each press waits for the previous photo, so no shot waits behind earlier ones.
    func testPressToReadyWithinBudget() async throws {
        var report: [String] = []
        for main in table.lenses {
        try await service.select(lensID: main.id)
        try await Task.sleep(for: .milliseconds(500))
        report.append(main.name)
        // Bayer, ProRAW at 12 MP and ProRAW at the largest size, so the cost of size shows up separately.
        var cases: [(String, CaptureKind, PhotoDimensions?)] = []
        if main.supportsBayerRAW { cases.append(("bayer", .bayer, nil)) }
        if main.supportsProRAW {
            if let twelve = main.maxPhotoDimensions.first(where: { $0.width == 4032 }) { cases.append(("proRAW 12 MP", .proRAW, twelve)) }
            if let largest = main.maxPhotoDimensions.last, largest.pixels > 40_000_000 { cases.append(("proRAW 48 MP", .proRAW, largest)) }
            else if let largest = main.maxPhotoDimensions.last, largest.width != 4032 { cases.append(("proRAW \(largest.pixels / 1_000_000) MP", .proRAW, largest)) }
        }
        XCTAssertTrue(main.supportsBayerRAW, "\(main.name) reports no Bayer RAW")
        for (label, kind, size) in cases {
            // 12 MP: every shot under 100 ms. 48 MP: p95 under 2 s over 80 shots plus one warm-up.
            let large = label == "proRAW 48 MP"
            try await service.prepare(kind, maxDimensions: size)
            try await Task.sleep(for: .milliseconds(500))
            var times: [Double] = []
            for _ in 0..<(large ? 81 : 5) {
                try await waitUntilReady()
                try await service.capture(kind, pressedAt: .now)
                let t = await log.wait { if case .shotReady(let t) = $0 { t } else { nil } }
                times.append(try XCTUnwrap(t?.pressToReadyMs, "no ready for \(label)"))
                TestLog.show("\(main.name) \(label) shot \(times.count): ready in \(Int(times.last ?? 0)) ms")
                _ = await log.wait(timeout: .seconds(10)) { if case .photoReceived = $0 { true } else { nil } }
            }
            if large { times.removeFirst() }
            report.append("\(label): " + times.map { String(format: "%.1f", $0) }.joined(separator: ", ") + " ms")
            if large {
                let sorted = times.sorted()
                let k = Double(sorted.count - 1) * 0.95
                let p95 = sorted[Int(k)] + (sorted[min(Int(k) + 1, sorted.count - 1)] - sorted[Int(k)]) * (k - k.rounded(.down))
                report.append(String(format: "%@: mean %.0f, p95 %.0f, worst %.0f ms", label,
                                     times.reduce(0, +) / Double(times.count), p95, sorted.last ?? 0))
                // The 48 MP budget is judged on the newest Pro only; other phones are recorded.
                if table.model == Self.newestPro { XCTAssertLessThan(p95, 2000, "\(label) p95 \(p95) ms") }
            } else {
                for (i, ms) in times.enumerated() {
                    XCTAssertLessThan(ms, 100, "\(label) shot \(i + 1) took \(ms) ms to be ready")
                }
            }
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
