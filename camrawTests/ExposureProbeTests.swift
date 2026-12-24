import AVFoundation
import XCTest
@testable import camraw

/// Phone only. Ticket 2.8: every value on every lens's strips is accepted and used, and photos carry the values set.
final class ExposureProbeTests: XCTestCase {
    private var service: CaptureService!
    private var log: EventLog!
    private var table: CameraCapabilities!
    private var lines: [String] = []

    override func setUp() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        service = CaptureService()
        log = EventLog(service)
        table = await service.start()
        _ = await log.wait { if case .running(let r) = $0 { r } else { nil } }
        #endif
    }

    override func tearDown() async throws {
        await service?.stop()
        guard !lines.isEmpty else { return }
        let a = XCTAttachment(string: lines.joined(separator: "\n"))
        a.name = "exposure-probe"
        a.lifetime = .keepAlways
        add(a)
    }

    private func note(_ s: String) { lines.append(s); print("EXPOSURE " + s) }

    /// Milliseconds the last `settle` took.
    private var took = 0

    /// Waits until the sensor reports values that pass. Slow shutters take several of their own frames to change.
    private func settle(within limit: Double = 1.5, _ ok: (ExposureReading) -> Bool) async throws -> ExposureReading? {
        var last: ExposureReading?
        let start = ContinuousClock.now
        defer { took = Int((ContinuousClock.now - start) / .milliseconds(1)) }
        while ContinuousClock.now - start < .seconds(limit) {
            last = await service.reading()
            if let last, ok(last) { return last }
            try await Task.sleep(for: .milliseconds(20))
        }
        return last
    }
    private func close(_ a: Double, _ b: Double, _ stops: Double = 0.03) -> Bool { abs(log2(a / b)) <= stops }

    func testEveryValueIsAccepted() async throws {
        for lens in table.lenses {
            try await service.select(lensID: lens.id)
            try await Task.sleep(for: .milliseconds(600))
            var wrong: [String] = [], times: [String] = []
            for v in ControlScales.values(.iso, for: lens) where v.value > 0 {
                await service.apply(CameraControls(exposure: .manual(iso: v.value, seconds: 1.0 / 125, aperture: nil)))
                let r = try await settle { close($0.iso, v.value) && close($0.seconds, 1.0 / 125) }
                if let r, !(close(r.iso, v.value) && close(r.seconds, 1.0 / 125)) { wrong.append("ISO \(v.label) read \(r.iso)") }
                TestLog.show("\(lens.name) ISO \(v.label): sensor \(Int((r?.iso ?? 0).rounded())), \(took) ms")
            }
            for v in ControlScales.values(.shutter, for: lens) where v.value > 0 {
                await service.apply(CameraControls(exposure: .manual(iso: 100, seconds: v.value, aperture: nil)))
                // The sensor rounds to its own steps; within 1/6 stop the value shown is still the nearest standard one.
                let r = try await settle(within: 1.5 + 8 * v.value) { close($0.seconds, v.value, 1.0 / 6) }
                if let r, !close(r.seconds, v.value, 1.0 / 6) { wrong.append("\(v.label) read \(r.seconds)") }
                times.append("\(v.label) \(took) ms")
                TestLog.show("\(lens.name) shutter \(v.label): sensor \(r?.seconds ?? 0) s, \(took) ms")
            }
            // Back to fast frames, so white balance isn't timed at one frame a second.
            await service.apply(CameraControls(exposure: .manual(iso: 100, seconds: 1.0 / 125, aperture: nil)))
            _ = try await settle(within: 10) { close($0.seconds, 1.0 / 125) }
            times.append("back to 1/125 \(took) ms")
            for v in ControlScales.values(.wb, for: lens) where Int(v.value) % 500 == 0 || v.value == lens.minKelvin || v.value == lens.maxKelvin {
                await service.apply(CameraControls(kelvin: v.value))
                let r = try await settle { abs($0.kelvin - v.value) < 50 }
                if let r, abs(r.kelvin - v.value) >= 50 { wrong.append("\(v.label) read \(Int(r.kelvin))K") }
                TestLog.show("\(lens.name) WB \(v.label): sensor \(Int(r?.kelvin ?? 0))K, \(took) ms")
            }
            await service.apply(CameraControls())
            note("\(lens.name): WB \(Int(lens.minKelvin ?? 0))–\(Int(lens.maxKelvin ?? 0)) K, limit 1/\(1 / ExposureProgram.handheldLimit(for: lens)), wrong: \(wrong)")
            note("\(lens.name) shutter times: \(times.joined(separator: ", "))")
            XCTAssertEqual(wrong, [], lens.name)
        }
    }

    /// A photo pressed right after a change is taken with the new values; AUTO keeps to the handheld limit.
    func testPhotosUseTheValuesSet() async throws {
        for lens in table.lenses {
            try await service.select(lensID: lens.id)
            try await Task.sleep(for: .milliseconds(800))
            let limit = ExposureProgram.handheldLimit(for: lens)
            for kind in CaptureKind.allCases where lens.supports(kind) {
                try await service.prepare(kind, maxDimensions: PhotoDimensions(width: 5712, height: 4284))
                await service.apply(CameraControls())
                try await Task.sleep(for: .milliseconds(700))
                let metered = await service.reading()
                if let t = try await shoot(kind) {
                    // iOS keeps to speeds that avoid lamp flicker (1/120 for 1/125), so allow 1/6 stop.
                    let ok = (t.exposureSeconds ?? 9) <= limit * 1.12
                    note("\(lens.name) \(kind) AUTO: sensor ISO \(Int(metered?.iso ?? 0)) \(metered?.seconds ?? 0) s, photo ISO \(t.iso ?? 0) \(t.exposureSeconds ?? 0) s, limit \(limit) \(ok ? "ok" : "SLOWER")")
                    XCTAssertTrue(ok, "\(lens.name) \(kind) AUTO slower than the limit")
                }
                for (iso, seconds) in [(200.0, 1.0 / 60), (800, 1.0 / 250)] {
                    await service.apply(CameraControls(exposure: .manual(iso: iso, seconds: seconds, aperture: nil)))
                    let t = try await shoot(kind)
                    let ok = close(t?.iso ?? 1, iso, 0.1) && close(t?.exposureSeconds ?? 9, seconds, 0.1)
                    note("\(lens.name) \(kind) set ISO \(Int(iso)) 1/\(Int(1 / seconds)): photo ISO \(t?.iso ?? 0) 1/\(1 / (t?.exposureSeconds ?? 1)), ready \(Int(t?.pressToReadyMs ?? -1)) ms \(ok ? "ok" : "WRONG")")
                    if kind != .processed || !lens.supports(.proRAW) { XCTAssertTrue(ok, "\(lens.name) \(kind) ISO \(iso)") }
                }
            }
        }
    }

    /// iOS alone leaves 1/40 and 1/6 stuck at a faster speed on the iPhone 18 Pro (see `makeRoom`).
    func testStuckShutters() async throws {
        for lens in table.lenses {
            try await service.select(lensID: lens.id)
            try await service.prepare(.bayer, maxDimensions: nil)
            try await Task.sleep(for: .milliseconds(600))
            let steps: [(Double, Double)] = [(125, 40), (50, 40), (6, 40), (125, 6), (8, 6)]
            for (a, b) in steps {
                let from = 1 / a, to = 1 / b
                await service.apply(CameraControls(exposure: .manual(iso: 100, seconds: from, aperture: nil)))
                _ = try await settle(within: 3) { close($0.seconds, from, 1.0 / 6) }
                await service.apply(CameraControls(exposure: .manual(iso: 100, seconds: to, aperture: nil)))
                let r = try await settle(within: 1.5 + 5 * to) { close($0.seconds, to, 0.05) }
                let ms = took, t = try await shoot(.bayer)
                let photo: Double = t?.exposureSeconds ?? 9, read: Double = r?.seconds ?? 9
                let ok = close(photo, to, 0.05) && close(read, to, 0.05)
                let step = String(format: "1/%.0f to 1/%.0f", a, b)
                note("\(lens.name) \(step): reads \(read) after \(ms) ms, photo \(photo) \(ok ? "ok" : "WRONG")")
                XCTAssertTrue(ok, "\(lens.name) \(step)")
            }
        }
    }

    /// A press right after a change to or from a slow shutter waits for it.
    func testSlowShutterPresses() async throws {
        let main = try XCTUnwrap(table.lenses.first { $0.position == .back && $0.zoomFactor == 1 })
        try await service.select(lensID: main.id)
        try await service.prepare(.bayer, maxDimensions: nil)
        try await Task.sleep(for: .milliseconds(600))
        for (iso, s) in [(100, 1), (100, 1.0 / 125), (100, 0.25), (100, 1.0 / 125),
                         (100, 0.5), (100, 1.0 / 125), (400, 1), (100, 1.0 / 125)] as [(Double, Double)] {
            await service.apply(CameraControls(exposure: .manual(iso: iso, seconds: s, aperture: nil)))
            let start = ContinuousClock.now
            let watcher = Task { [service] in
                var last = ""
                while !Task.isCancelled {
                    if let r = await service?.reading() {
                        let now = String(format: "ISO %.0f, %.4f s", r.iso, r.seconds)
                        if now != last { TestLog.show("\(Int((ContinuousClock.now - start) / .milliseconds(1))) ms: \(now)"); last = now }
                    }
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
            let t = try await shoot(.bayer, within: 20)
            watcher.cancel()
            let ms = Int((ContinuousClock.now - start) / .milliseconds(1)), photo: Double = t?.exposureSeconds ?? 99
            note("pressed at once after \(s) s, ISO \(iso): photo ISO \(t?.iso ?? 0) \(photo) s, after \(ms) ms")
            XCTAssertTrue(close(photo, s, 0.1), "pressed after \(s)")
        }
        await service.apply(CameraControls())
    }

    /// Pressed at once after leaving AUTO, with and without an f-number set. Apple's own photo (Basic) is only logged on
    /// phones with ProRAW, which don't offer it: there iOS raises the ISO by 1.17 (see `makeSettings`).
    func testPressRightAfterAuto() async throws {
        let main = try XCTUnwrap(table.lenses.first { $0.position == .back && $0.zoomFactor == 1 })
        try await service.select(lensID: main.id)
        let cases: [(Double, Double, Double?)] = [(200, 60, nil), (400, 60, nil), (200, 60, 1.8), (400, 60, 1.8),
                                                  (200, 60, 1.6), (200, 60, 2.8), (800, 250, 4), (100, 125, 1.8)]
        for kind in CaptureKind.allCases where main.supports(kind) {
            try await service.prepare(kind, maxDimensions: PhotoDimensions(width: 5712, height: 4284))
            for (iso, speed, f) in cases {
                await service.apply(CameraControls())
                try await Task.sleep(for: .milliseconds(700))
                _ = try await shoot(kind)
                let start = await service.reading()
                await service.apply(CameraControls(exposure: .manual(iso: iso, seconds: 1 / speed, aperture: f)))
                let t = try await shoot(kind), end = await service.reading()
                let photo: Double = t?.iso ?? 0, after: Double = end?.iso ?? 0, stop: Double = t?.aperture ?? 0
                let ok = close(photo, iso, 0.1) && close(t?.exposureSeconds ?? 9, 1 / speed, 0.1) && (f == nil || close(stop, f!, 0.1))
                let from: Double = start?.aperture ?? 0, to: Double = end?.aperture ?? 0
                note("\(kind) AUTO to ISO \(iso) 1/\(speed) f/\(f ?? 0): AUTO f/\(from), sensor then \(after) f/\(to), photo ISO \(photo) f/\(stop) \(ok ? "ok" : "WRONG")")
                if kind != .processed || !main.supports(.proRAW) { XCTAssertTrue(ok, "\(kind) ISO \(iso) f/\(f ?? 0)") }
            }
        }
        await service.apply(CameraControls())
    }

    /// A fixed shutter holds every time on the front cameras.
    func testFrontShutterHolds() async throws {
        for lens in table.lenses where lens.position == .front {
            try await service.select(lensID: lens.id)
            try await service.prepare(.bayer, maxDimensions: nil)
            for _ in 0..<8 {
                await service.apply(CameraControls())
                try await Task.sleep(for: .milliseconds(300))
                await service.apply(CameraControls(exposure: .manual(iso: 100, seconds: 1.0 / 50, aperture: nil)))
                let t = try await shoot(.bayer), photo: Double = t?.exposureSeconds ?? 9
                XCTAssertTrue(close(photo, 1.0 / 50, 0.05), "\(lens.name) \(photo)")
            }
        }
        await service.apply(CameraControls())
    }

    /// The first slow photo after a fresh start, which iOS held back while autofocus hunted. Run these with
    /// `-test-iterations 10 -test-repetition-relaunch-enabled YES`.
    func testFirstPhotoAt1s() async throws { try await firstPhoto(1) }
    func testFirstPhotoAtHalf() async throws { try await firstPhoto(0.5) }
    func testFirstPhotoAtSixth() async throws { try await firstPhoto(1.0 / 6) }

    /// A tap at 1 s starts autofocus again; the photo still comes.
    func testTapAtSlowShutter() async throws {
        let main = try XCTUnwrap(table.lenses.first { $0.position == .back && $0.zoomFactor == 1 })
        try await service.select(lensID: main.id)
        try await service.prepare(.bayer, maxDimensions: nil)
        try await Task.sleep(for: .milliseconds(600))
        await service.apply(CameraControls(exposure: .manual(iso: 100, seconds: 1, aperture: nil)))
        try await Task.sleep(for: .seconds(2))
        await service.setPoint(CGPoint(x: 0.4, y: 0.4), meter: false, focus: true)
        XCTAssertTrue(AVCaptureDevice(uniqueID: main.id)?.focusMode == .continuousAutoFocus, "a tap refocuses")
        try await Task.sleep(for: .seconds(1))
        let start = ContinuousClock.now, t = try await shoot(.bayer, within: 14)
        note("1 s photo after a tap: \(t?.exposureSeconds ?? 0) s after \(Int((ContinuousClock.now - start) / .milliseconds(1))) ms")
        XCTAssertTrue(close(t?.exposureSeconds ?? 99, 1, 0.1))
    }

    private func firstPhoto(_ seconds: Double) async throws {
        let main = try XCTUnwrap(table.lenses.first { $0.position == .back && $0.zoomFactor == 1 })
        try await service.select(lensID: main.id)
        try await service.prepare(.bayer, maxDimensions: nil)
        try await Task.sleep(for: .milliseconds(600))
        await service.apply(CameraControls(exposure: .manual(iso: 100, seconds: seconds, aperture: nil)))
        let start = ContinuousClock.now, t = try await shoot(.bayer, within: 6)
        let ms = Int((ContinuousClock.now - start) / .milliseconds(1)), photo: Double = t?.exposureSeconds ?? 99
        note("first photo at \(seconds) s: photo \(photo) s after \(ms) ms")
        XCTAssertTrue(close(photo, seconds, 0.1), "first photo at \(seconds) s")
        await service.apply(CameraControls())
        XCTAssertTrue(AVCaptureDevice(uniqueID: main.id)?.focusMode == .continuousAutoFocus, "autofocus goes on in AUTO")
    }

    /// How long AUTO takes to settle after far-off manual values, on the 1x.
    func testBackToAutoTime() async throws {
        let main = try XCTUnwrap(table.lenses.first { $0.position == .back && $0.zoomFactor == 1 })
        try await service.select(lensID: main.id)
        try await Task.sleep(for: .seconds(2))
        let cases: [(String, CameraControls)] = [
            ("dark", CameraControls(exposure: .manual(iso: 64, seconds: 1.0 / 4000, aperture: nil))),
            ("bright", CameraControls(exposure: .manual(iso: 1600, seconds: 1.0 / 30, aperture: nil))),
            ("slow", CameraControls(exposure: .manual(iso: 100, seconds: 0.5, aperture: nil))),
            ("2500 K", CameraControls(kelvin: 2500)), ("10000 K", CameraControls(kelvin: 10000)),
        ]
        for (name, c) in cases {
            await service.apply(c)
            try await Task.sleep(for: .seconds(2.5))
            await service.apply(CameraControls())
            await service.setPoint(nil, meter: true, focus: true)
            let start = ContinuousClock.now
            var seen: [(Int, ExposureReading)] = []
            while ContinuousClock.now - start < .seconds(4) {
                if let r = await service.reading() { seen.append((Int((ContinuousClock.now - start) / .milliseconds(1)), r)) }
                try await Task.sleep(for: .milliseconds(30))
            }
            let end = try XCTUnwrap(seen.last).1
            // The last moment it was still off by more than 1/3 stop or 150 K.
            let exposure = seen.last { !close($0.1.iso * $0.1.seconds, end.iso * end.seconds, 1.0 / 3) }?.0 ?? 0
            let white = seen.last { abs($0.1.kelvin - end.kelvin) > 150 }?.0 ?? 0
            note("back to AUTO from \(name): exposure settled after \(exposure) ms, white balance after \(white) ms (\(Int(seen[0].1.kelvin)) to \(Int(end.kelvin)) K)")
            if c.kelvin != nil { XCTAssertLessThan(white, 700, name) }
        }
    }

    /// The app's own model on the real camera: every press takes a photo, in every mode, AUTO and MANUAL.
    @MainActor
    func testShutterThroughTheScreen() async throws {
        await service.stop()
        let model = CameraScreenModel(service: CaptureService(), needsPermission: false)
        await model.activate()
        func wait(_ done: () -> Bool) async throws -> Bool {
            for _ in 0..<800 where !done() { try await Task.sleep(for: .milliseconds(10)) }
            return done()
        }
        _ = try await wait { model.running && model.lens != nil }
        try await Task.sleep(for: .seconds(1))
        let metrics = ScreenMetrics(width: 402, height: 874, safeTop: 62, safeBottom: 34)
        for manual in [false, true] {
            if manual { model.toggleExp(metrics) }
            for mode in model.modes {
                model.choose(mode)
                try await Task.sleep(for: .milliseconds(300))
                let before = model.shots
                model.shutter()
                let taken = try await wait { model.shots > before }
                print("EXPOSURE screen \(mode.rawValue) \(manual ? "MANUAL" : "AUTO"): \(taken ? "photo taken" : "NO PHOTO"), notice \(model.notice ?? "none")")
                XCTAssertTrue(taken, mode.rawValue)
            }
        }
        await model.deactivate()
    }

    private func shoot(_ kind: CaptureKind, within limit: Double = 10) async throws -> ShotTiming? {
        _ = await log.drain()
        try await service.press(kind, pressedAt: .now)
        return await log.wait(timeout: .seconds(limit)) { if case .photoReceived(let t) = $0 { t } else { nil } }
    }
}
