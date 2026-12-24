import AVFoundation
import XCTest
@testable import camraw

/// Phone only. Ticket 2.9: what each lens's focus can do, and how long a set position takes.
final class FocusProbeTests: XCTestCase {
    private var service: CaptureService!
    private var log: EventLog!
    private var table: CameraCapabilities!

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

    override func tearDown() async throws { await service?.stop() }

    func testWhatFocusOffers() async throws {
        for lens in table.lenses {
            try await service.select(lensID: lens.id)
            let d = try XCTUnwrap(AVCaptureDevice(uniqueID: lens.id))
            try await Task.sleep(for: .seconds(1.5))
            print("FOCUS \(lens.name): custom \(d.isLockingFocusWithCustomLensPositionSupported), locked \(d.isFocusModeSupported(.locked)), auto \(d.isFocusModeSupported(.autoFocus)), continuous \(d.isFocusModeSupported(.continuousAutoFocus)), point \(d.isFocusPointOfInterestSupported), AE locked \(d.isExposureModeSupported(.locked)), nearest \(d.minimumFocusDistance) mm, AF now at \(d.lensPosition)")
            guard d.isLockingFocusWithCustomLensPositionSupported else { continue }
            var out: [String] = []
            for p: Float in [0, 0.01, 0.02, 0.05, 0.1, 0.25, 0.5, 0.75, 0.9, 1, 0] {
                let start = ContinuousClock.now
                try d.lockForConfiguration()
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    d.setFocusModeLocked(lensPosition: p) { _ in c.resume() }
                    d.unlockForConfiguration()
                }
                out.append("\(p)→\(d.lensPosition) \(Int((ContinuousClock.now - start).milliseconds)) ms")
            }
            print("FOCUS \(lens.name): " + out.joined(separator: ", "))
            // Autofocus from the near end, three times: how repeatable is the position for one scene?
            var found: [Float] = []
            for _ in 0..<3 {
                try d.lockForConfiguration()
                d.setFocusModeLocked(lensPosition: 0, completionHandler: nil)
                d.unlockForConfiguration()
                try await Task.sleep(for: .milliseconds(400))
                try d.lockForConfiguration()
                d.focusMode = .continuousAutoFocus
                d.unlockForConfiguration()
                try await Task.sleep(for: .milliseconds(1500))
                found.append(d.lensPosition)
            }
            print("FOCUS \(lens.name): autofocus found \(found)")
        }
    }

    /// Does iOS keep a lock when the lens is switched away and back, and does compensation still work while locked?
    func testLockOnTheBareCamera() async throws {
        await service.stop()
        let session = AVCaptureSession()
        session.sessionPreset = .photo
        let out = AVCaptureVideoDataOutput()
        session.addOutput(out)
        let back = table.backLenses.compactMap { AVCaptureDevice(uniqueID: $0.id) }
        guard back.count > 1, let a = back.first(where: { $0.deviceType == .builtInWideAngleCamera }),
              let b = back.last else { throw XCTSkip("Needs two back lenses.") }
        func use(_ d: AVCaptureDevice) async throws {
            session.beginConfiguration()
            session.inputs.forEach { session.removeInput($0) }
            session.addInput(try AVCaptureDeviceInput(device: d))
            session.commitConfiguration()
            try await Task.sleep(for: .seconds(1.2))
        }
        func say(_ what: String) {
            print("FOCUS lock \(what): focus \(a.focusMode.rawValue) at \(a.lensPosition), exposure mode \(a.exposureMode.rawValue), ISO \(a.iso), 1/\(1 / a.exposureDuration.seconds), bias \(a.exposureTargetBias), light \(Double(a.iso) * a.exposureDuration.seconds)")
        }
        func bias(_ v: Float) async throws {
            try a.lockForConfiguration(); a.setExposureTargetBias(v, completionHandler: nil); a.unlockForConfiguration()
            try await Task.sleep(for: .seconds(1))
        }
        try await use(a)
        session.startRunning()
        try await Task.sleep(for: .seconds(1.5))
        say("auto")
        try a.lockForConfiguration(); a.focusMode = .locked; a.exposureMode = .locked; a.unlockForConfiguration()
        try await Task.sleep(for: .milliseconds(500)); say("locked")
        try await bias(1); say("locked, +1")
        try await use(b); try await use(a); say("other lens and back")
        session.stopRunning(); session.startRunning()
        try await Task.sleep(for: .seconds(1.2)); say("restarted")
        try await bias(0); say("locked, 0 again")
        // Bringing values back by hand: fixed, then locked, with compensation already at +1.
        try await bias(1)
        let iso = a.iso, time = a.exposureDuration
        try a.lockForConfiguration(); a.exposureMode = .continuousAutoExposure; a.unlockForConfiguration()
        try await Task.sleep(for: .seconds(1)); say("auto, +1")
        try a.lockForConfiguration()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            a.setExposureModeCustom(duration: time, iso: iso) { _ in c.resume() }
        }
        a.exposureMode = .locked; a.unlockForConfiguration()
        try await Task.sleep(for: .milliseconds(600)); say("put back by hand")
        try await bias(0); say("put back by hand, 0")
        try a.lockForConfiguration(); a.exposureMode = .continuousAutoExposure; a.focusMode = .continuousAutoFocus; a.unlockForConfiguration()
        session.stopRunning()
    }

    private func device(_ lens: LensCapabilities) throws -> AVCaptureDevice { try XCTUnwrap(AVCaptureDevice(uniqueID: lens.id)) }
    private func pause(_ s: Double) async throws { try await Task.sleep(for: .seconds(s)) }
    /// ISO times seconds: how much light the exposure asks for.
    private func light(_ d: AVCaptureDevice) -> Double { Double(d.iso) * d.exposureDuration.seconds }

    /// Every lens takes positions from the strip, keeps its own through a lens switch, and AUTO gives focus back.
    func testManualFocusPerLens() async throws {
        var set: [String: Double] = [:]
        for (n, lens) in table.lenses.enumerated() where lens.setsFocus == true {
            try await service.select(lensID: lens.id)
            let d = try device(lens)
            let start = ContinuousClock.now
            let held = await service.holdPosition(settled: true)
            print("FOCUS \(lens.name): held at \(held ?? -1) after \(Int((ContinuousClock.now - start).milliseconds)) ms")
            XCTAssertNotNil(held)
            for v in [0, 0.37, 1, 0.2 + 0.1 * Double(n)] {
                set[lens.id] = v
                await service.apply(CameraControls(focus: set))
                try await pause(0.35)
                XCTAssertEqual(Double(d.lensPosition), v, accuracy: 0.005, lens.name)
            }
        }
        for lens in table.lenses where lens.setsFocus == true {
            try await service.select(lensID: lens.id)
            try await pause(0.6)
            XCTAssertEqual(Double(try device(lens).lensPosition), set[lens.id]!, accuracy: 0.005, "\(lens.name) back")
        }
        await service.apply(CameraControls())
        for lens in table.lenses where lens.setsFocus == true {
            try await service.select(lensID: lens.id)
            try await pause(0.3)
            XCTAssertEqual(try device(lens).focusMode, .continuousAutoFocus, "\(lens.name) auto")
        }
    }

    /// The finish line of 2.9: a lock holds through a lens switch and back, takes compensation, and ends cleanly.
    func testLockHoldsThroughLenses() async throws {
        let lenses = table.lenses.filter { $0.setsFocus == true }
        guard lenses.count > 1 else { throw XCTSkip("Needs two lenses.") }
        for (n, lens) in lenses.enumerated() {
            let other = lenses[(n + 1) % lenses.count], d = try device(lens)
            await service.apply(CameraControls())
            await service.setPoint(nil, meter: true, focus: true)
            try await service.select(lensID: lens.id)
            try await pause(0.8)
            await service.setPoint(CGPoint(x: 0.3, y: 0.4), meter: true, focus: true)
            let start = ContinuousClock.now
            let locked = await service.lock(meter: true, focus: true)
            let ms = Int((ContinuousClock.now - start).milliseconds)
            XCTAssertTrue(locked, lens.name)
            XCTAssertEqual(d.focusMode, .locked); XCTAssertEqual(d.exposureMode, .locked)
            try await pause(0.2)
            let at = d.lensPosition, before = light(d)
            try await service.select(lensID: other.id)
            try await pause(0.8)
            XCTAssertEqual(try device(other).focusMode, .continuousAutoFocus, "\(other.name) starts on auto")
            XCTAssertEqual(try device(other).exposureMode, .continuousAutoExposure)
            try await service.select(lensID: lens.id)
            try await pause(0.8)
            XCTAssertEqual(d.focusMode, .locked, lens.name); XCTAssertNotEqual(d.exposureMode, .continuousAutoExposure, lens.name)
            XCTAssertEqual(d.lensPosition, at, accuracy: 0.005, lens.name)
            XCTAssertEqual(log2(light(d) / before), 0, accuracy: 0.1, lens.name)
            let back = light(d)
            await service.apply(CameraControls(exposure: .auto(thirds: -3)))
            try await pause(0.8)
            print("FOCUS lock \(lens.name): \(ms) ms to lock at \(at), light \(before), back \(back), at -1 EV \(light(d))")
            XCTAssertNotEqual(d.exposureMode, .continuousAutoExposure, "still locked with compensation")
            XCTAssertEqual(log2(light(d) / back), -1, accuracy: 0.2, lens.name)
            // Leaving the app and coming back.
            await service.apply(CameraControls())
            await service.stop(); await service.resume()
            try await pause(1.2)
            XCTAssertEqual(d.lensPosition, at, accuracy: 0.005, "\(lens.name) reopened")
            XCTAssertEqual(log2(light(d) / before), 0, accuracy: 0.1, "\(lens.name) reopened")
            if lens.id == table.mainLens?.id, lens.supportsProRAW {
                try await service.prepare(.proRAW, maxDimensions: nil)
                try await service.press(.proRAW, pressedAt: .now)
                let t = await log.wait(timeout: .seconds(12)) { if case .photoReceived(let t) = $0 { t } else { nil } }
                XCTAssertEqual(log2((t?.iso ?? 0) * (t?.exposureSeconds ?? 0) / before), 0, accuracy: 0.2, "photo brightness")
            }
            await service.setPoint(CGPoint(x: 0.6, y: 0.6), meter: true, focus: true)
            XCTAssertEqual(d.focusMode, .continuousAutoFocus); XCTAssertEqual(d.exposureMode, .continuousAutoExposure)
        }
    }

    /// Photos arrive with focus locked, set by hand, and locked at a slow shutter; EXP on MANUAL keeps its values.
    func testPhotosWithFixedFocus() async throws {
        let lens = try XCTUnwrap(table.mainLens), d = try device(lens)
        let kind: CaptureKind = lens.supportsProRAW ? .proRAW : .processed
        func shoot(_ what: String) async throws -> ShotTiming? {
            try await service.press(kind, pressedAt: .now)
            let t = await log.wait(timeout: .seconds(12)) { if case .photoReceived(let t) = $0 { t } else { nil } }
            print("FOCUS photo \(what): \(t?.pressToPhotoMs ?? -1) ms, ISO \(t?.iso ?? 0), \(t?.exposureSeconds ?? 0) s, lens at \(d.lensPosition)")
            XCTAssertNotNil(t, what)
            return t
        }
        try await service.prepare(kind, maxDimensions: nil)
        try await pause(1)
        await service.setPoint(CGPoint(x: 0.4, y: 0.4), meter: true, focus: true)
        let locked = await service.lock(meter: true, focus: true)
        XCTAssertTrue(locked)
        _ = try await shoot("AE/AF locked")
        await service.setPoint(nil, meter: true, focus: true)
        await service.apply(CameraControls(focus: [lens.id: 0.5]))
        _ = try await shoot("by hand")
        XCTAssertEqual(d.lensPosition, 0.5, accuracy: 0.005)
        await service.apply(CameraControls(exposure: .manual(iso: 100, seconds: 0.5, aperture: nil)))
        try await pause(3)
        await service.setPoint(CGPoint(x: 0.4, y: 0.4), meter: false, focus: true)
        let slow = await service.lock(meter: false, focus: true)
        XCTAssertTrue(slow)
        let t = try await shoot("AF locked at 1/2")
        XCTAssertEqual(t?.exposureSeconds ?? 0, 0.5, accuracy: 0.05)
        XCTAssertEqual(d.focusMode, .locked); XCTAssertEqual(d.exposureMode, .custom)
        await service.apply(CameraControls(exposure: .manual(iso: 100, seconds: 1.0 / 60, aperture: nil)))
        try await pause(1.5)
        XCTAssertEqual(d.focusMode, .locked, "a faster shutter doesn't undo the lock")
    }
}
