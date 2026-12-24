import CoreGraphics
import Foundation
import Testing
@testable import camraw

/// exposure › Standard values only, AUTO mode, MANUAL mode, White balance, Per-mode auto and manual toggles, Exposure
/// compensation gesture.
@Suite("Exposure")
@MainActor
struct ExposureTests {
    static let pro = ScreenMetrics(width: 402, height: 874, safeTop: 62, safeBottom: 34)

    /// A running model on the fake.
    func makeModel(_ name: String = "iPhone19,2") async throws -> (CameraScreenModel, FakeCaptureService) {
        let table = try CameraCapabilities.fixture(named: name)
        let fake = FakeCaptureService(capabilities: table)
        let model = CameraScreenModel(service: fake, needsPermission: false)
        await model.activate()
        try await until { model.lens != nil }
        return (model, fake)
    }

    func until(_ done: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out")
    }

    @Test("Every scale moves in ⅓ stops")
    func thirds() {
        for scale in [ControlScales.iso, ControlScales.shutter.map(\.1)] {
            for (a, b) in zip(scale, scale.dropFirst()) {
                #expect(abs(log2(b / a) - 1.0 / 3) < 0.13, "\(a) to \(b)")
            }
        }
        #expect(zip(ControlScales.kelvin, ControlScales.kelvin.dropFirst()).allSatisfy { $1 - $0 == 100 })
    }

    @Test("Every value shown is one the lens accepts", arguments: CapabilityTests.fixtures)
    func insideLens(_ name: String) throws {
        for var lens in try CameraCapabilities.fixture(named: name).lenses {
            lens.minKelvin = 3000; lens.maxKelvin = 8000
            let iso = ControlScales.values(.iso, for: lens).map(\.value)
            #expect(iso.allSatisfy { $0 >= Double(lens.minISO) && $0 <= Double(lens.maxISO) })
            let speeds = ControlScales.values(.shutter, for: lens).map(\.value)
            #expect(speeds.allSatisfy { $0 >= lens.minExposureSeconds * 0.999 && $0 <= lens.maxExposureSeconds * 1.001 })
            let kelvin = ControlScales.values(.wb, for: lens).map(\.value)
            #expect(kelvin.first == 3000 && kelvin.last == 8000)
        }
    }

    @Test("The handheld limit is the slowest standard speed at or above 1 ÷ focal length")
    func handheld() throws {
        var lens = try #require(CameraCapabilities.fixture(named: "iPhone19,2").mainLens)
        for (mm, speed) in [(24.0, 25.0), (13, 13), (48, 50), (104, 125), (28, 30)] {
            lens.equivalentFocalLength = mm
            #expect(abs(1 / ExposureProgram.handheldLimit(for: lens) - speed) < 0.001, "\(mm) mm")
        }
    }

    @Test("The program line keeps the exposure, at the lowest ISO the handheld limit allows")
    func programLine() throws {
        for lens in try CameraCapabilities.fixture(named: "iPhone19,2").lenses {
            let isos = ControlScales.values(.iso, for: lens).map(\.value)
            let limit = ExposureProgram.handheldLimit(for: lens)
            for k in 0..<60 {
                // From 1/8000 s at the lowest ISO upward, in ⅓ stops.
                let light = isos[0] / 8000 * pow(2, Double(k) / 3)
                let s = try #require(ExposureProgram.settings(iso: isos[0], seconds: light / isos[0], on: lens))
                #expect(isos.contains(s.iso) && s.seconds <= limit)
                if light < isos.last! * limit { #expect(abs(log2(s.iso * s.seconds / light)) < 1.0 / 3) }
                if s.iso > isos[1] { #expect(s.seconds == limit, "ISO rises only once the shutter is at the limit") }
            }
        }
    }

    @Test("Going MANUAL starts from what AUTO was using")
    func manualStart() async throws {
        let (model, fake) = try await makeModel()
        let f = model.values(.aperture).map(\.value).first { $0 == 1.8 }
        model.toggleExp(Self.pro)
        model.toggleWB(Self.pro)
        try await until { await fake.controls == CameraControls(exposure: .manual(iso: 100, seconds: 1.0 / 25, aperture: f), kelvin: 5200) }
        #expect(model.valueLabel(.iso) == "100" && model.valueLabel(.shutter) == "1/25" && model.valueLabel(.wb) == "5200K")
    }

    @Test("Toggles, values and compensation stay the same through every mode")
    func sharedByModes() async throws {
        let (model, fake) = try await makeModel()
        model.stepEV(2)
        model.choose(.veryRAW)
        #expect(model.expLabel == "EXP +⅔")
        try await until { await fake.controls.exposure == .auto(thirds: 2) }
        model.toggleExp(Self.pro)
        let f = model.values(.aperture).map(\.value).first { $0 == 1.8 }
        try await until { await fake.controls.exposure != .auto(thirds: 2) }
        model.set(.iso, index: model.index(.iso) + 3)
        for mode in [CaptureMode.filmRAW, .proRAW, .veryRAW] {
            model.choose(mode)
            #expect(model.expManual && !model.wbManual && model.valueLabel(.iso) == "200")
            try await until { await fake.controls.exposure == .manual(iso: 200, seconds: 1.0 / 25, aperture: f) }
        }
    }

    @Test("Back to AUTO leaves no compensation and no tapped point")
    func backToAuto() async throws {
        let (model, fake) = try await makeModel()
        let corner = CGPoint(x: 0.1, y: 0.1)
        model.touchViewfinder(at: corner, moved: .zero)
        model.endTouch(at: corner)
        model.stepEV(2)
        try await until { await fake.point == corner }
        model.toggleExp(Self.pro)
        try await until { await fake.controls.exposure != .auto(thirds: 2) }
        model.toggleExp(Self.pro)
        #expect(model.expLabel == "EXP" && model.focusPoint == nil)
        try await until { await fake.controls.exposure == .auto(thirds: 0) }
        try await until { await fake.point == nil }
    }

    @Test("A slide of 24 pt up is ⅔ stop; the point stays put until a tap moves it")
    func sunSlider() async throws {
        let (model, fake) = try await makeModel()
        let face = CGPoint(x: 0.4, y: 0.3)
        model.touchViewfinder(at: face, moved: .zero)
        model.touchViewfinder(at: face, moved: CGSize(width: 0, height: -24))
        model.endTouch(at: face)
        #expect(model.expLabel == "EXP +⅔")
        try await until { await fake.controls.exposure == .auto(thirds: 2) }
        try await until { await fake.point == face }
        // A slide elsewhere goes on from there, up to +3.
        let other = CGPoint(x: 0.8, y: 0.8)
        model.touchViewfinder(at: other, moved: .zero)
        model.touchViewfinder(at: other, moved: CGSize(width: 0, height: -300))
        model.endTouch(at: other)
        #expect(model.ev == 9 && model.focusPoint?.at == face)
        model.touchViewfinder(at: other, moved: .zero)
        model.endTouch(at: other)
        #expect(model.focusPoint?.at == other && model.ev == 9)
        // Held landscape, up is sideways on the screen.
        model.iconRotation = 90
        model.touchViewfinder(at: other, moved: .zero)
        model.touchViewfinder(at: other, moved: CGSize(width: -36, height: 0))
        #expect(model.ev == 6)
    }

    @Test("EXP MANUAL has no sun and no compensation; the point still sets focus")
    func manualTap() async throws {
        let (model, _) = try await makeModel()
        model.toggleExp(Self.pro)
        model.touchViewfinder(at: CGPoint(x: 0.5, y: 0.5), moved: .zero)
        model.touchViewfinder(at: CGPoint(x: 0.5, y: 0.5), moved: CGSize(width: 0, height: -60))
        #expect(model.focusPoint != nil && !model.showsSun && model.ev == 0)
        model.toggleExp(Self.pro)
        #expect(model.ev == 0)
        model.toggleFocus(Self.pro)
        #expect(model.metersOnly)
    }

    @Test("Compensation labels")
    func labels() {
        #expect([-9, -4, -1, 0, 1, 2, 3, 7].map { ExposureProgram.label(thirds: $0) } == ["−3", "−1⅓", "−⅓", "0", "+⅓", "+⅔", "+1", "+2⅓"])
    }

    @Test("Points turn back into the sensor's landscape coordinates")
    func sensorPoint() {
        let p = CGPoint(x: 0.25, y: 0.1)
        func close(_ a: CGPoint, _ x: Double, _ y: Double) -> Bool { abs(a.x - x) < 1e-9 && abs(a.y - y) < 1e-9 }
        #expect(close(ExposureProgram.sensorPoint(p, rotation: 90, mirrored: false), 0.1, 0.75))
        #expect(close(ExposureProgram.sensorPoint(p, rotation: 90, mirrored: true), 0.1, 0.25))
        #expect(close(ExposureProgram.sensorPoint(p, rotation: 0, mirrored: false), 0.25, 0.1))
        #expect(close(ExposureProgram.sensorPoint(p, rotation: 270, mirrored: false), 0.9, 0.25))
    }
}
