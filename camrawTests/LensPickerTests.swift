import CoreGraphics
import Foundation
import Testing
@testable import camraw

/// Lens button, lens picker and front aspect (layout › Lens switcher, Lens picker opens on the current lens,
/// Front aspect; camera-device › Capability table, Front camera).
@Suite("Lens picker")
@MainActor
struct LensPickerTests {
    static let pro = ScreenMetrics(width: 402, height: 874, safeTop: 62, safeBottom: 34)

    func model(_ fixture: String) async throws -> CameraScreenModel {
        let fake = FakeCaptureService(capabilities: try CameraCapabilities.fixture(named: fixture))
        let model = CameraScreenModel(service: fake, needsPermission: false)
        await model.activate()
        try await wait { model.lens != nil }
        return model
    }

    func wait(_ done: @MainActor () -> Bool) async throws {
        try #require(try await eventually { done() })
    }

    func drag(_ current: Int) -> PickerDrag {
        PickerDrag(count: 3, current: current, buttonX: Self.pro.pickerButtonX, rowWidth: Self.pro.rowWidth)
    }

    @Test("Each phone offers exactly its lenses", arguments: [
        ("iPhone19,2", ["0.5×", "1×", "4×"]), ("iPhone16,2", ["0.5×", "1×", "5×"]), ("synthetic-single-lens", []),
    ])
    func lenses(_ fixture: String, _ labels: [String]) async throws {
        let model = try await model(fixture)
        #expect(model.pickerLabels == labels)
        #expect(model.showsLensButton == !labels.isEmpty)
        #expect(!model.showsAspectButton)
    }

    @Test("Taps cycle through the lenses and wrap; quick taps all count")
    func cycles() async throws {
        let model = try await model("iPhone19,2")
        #expect(model.pickerLabel == "1×")
        var seen: [String] = []
        for _ in 0..<3 { model.cyclePicker(); seen.append(model.pickerLabel) }
        #expect(seen == ["4×", "0.5×", "1×"])
        model.cyclePicker()
        try await wait { model.lens?.zoomFactor == 4 }
        #expect(model.pickerLabel == "4×")
    }

    @Test("Front aspect only on the square front sensor; back returns to the last lens", arguments: [
        ("iPhone19,2", true), ("iPhone16,2", false), ("synthetic-single-lens", false),
    ])
    func front(_ fixture: String, _ square: Bool) async throws {
        let model = try await model(fixture)
        if model.showsLensButton { model.cyclePicker() }
        let back = model.pickerLabel
        try await wait { model.pickerLabel == back && (back.isEmpty || model.capabilities?.label(for: model.lens!) == back) }
        model.flipCamera()
        try await wait { model.lens?.position == .front }
        #expect(!model.showsLensButton)
        #expect(model.showsAspectButton == square)
        #expect(model.pickerLabels == (square ? ["3:4", "4:3"] : []))
        model.flipCamera()
        try await wait { model.lens?.position == .back }
        #expect(model.pickerLabel == back)
        #expect(model.shownAspect == .tall)
    }

    @Test("Aspect switches 3:4 and 4:3 in portrait; labels swap in landscape and the framing stays")
    func aspects() async throws {
        let model = try await model("iPhone19,2")
        model.flipCamera()
        try await wait { model.lens?.position == .front }
        var seen = [model.pickerLabel]
        for _ in 0..<2 { model.cyclePicker(); seen.append(model.pickerLabel) }
        #expect(seen == ["3:4", "4:3", "3:4"])
        model.iconRotation = 90
        #expect(model.pickerLabel == "4:3")
        #expect(model.shownAspect == .tall)
    }

    @Test("The bars follow the finger, and a cancelled touch keeps the old framing")
    func livePick() async throws {
        let model = try await model("iPhone19,2")
        model.flipCamera()
        try await wait { model.lens?.position == .front }
        model.pickOption(FrontAspect.wide.rawValue)
        model.openPicker(Self.pro)
        model.movePicker(-48)
        #expect(model.shownAspect == .tall)
        #expect(model.frontAspect == .wide)
        model.closePicker(keep: false)
        #expect(model.shownAspect == .wide)
        model.openPicker(Self.pro)
        model.movePicker(-48)
        model.closePicker(keep: true)
        #expect(model.frontAspect == .tall)
        #expect(model.picker == nil)
    }

    @Test("Bars leave a 4:3 window")
    func bars() {
        #expect(FrontAspect.tall.barHeight(width: 402, height: 536) == 0)
        #expect(FrontAspect.wide.barHeight(width: 402, height: 536) == 117)
    }

    @Test("From the last lens the picker opens in frame and slides left")
    func fromLongest() {
        var d = drag(2)
        #expect(d.hovered == 2)
        let x = d.x
        d.move(-48); #expect(d.hovered == 1)
        d.move(-96); #expect(d.hovered == 0)
        d.move(-300); #expect(d.hovered == 0)
        #expect(d.x == x && !d.nudged)
        #expect(x + PickerDrag.width(3) <= Self.pro.rowWidth)
    }

    @Test("From the widest lens, 1× is picked where it stands; just past it the picker moves into frame on the last")
    func fromWidest() {
        var d = drag(0)
        let open = d.x
        #expect(open + PickerDrag.width(3) > Self.pro.rowWidth)
        for dx in stride(from: 30.0, through: 60, by: 5) {
            d.move(dx)
            #expect(d.hovered == 1 && !d.nudged && d.x == open)
        }
        d.move(0); #expect(d.hovered == 0)
        d.move(64)
        #expect(d.nudged && d.hovered == 2)
        #expect(d.x == Self.pro.rowWidth - PickerDrag.width(3))
        d.move(10); #expect(d.hovered == 1)
        d.move(-38); #expect(d.hovered == 0)
        #expect(d.nudged)
    }

    @Test("Wide sets the sensor's shape, live under the finger, and a cancelled slide puts it back")
    func sensorShape() async throws {
        let fake = FakeCaptureService(capabilities: try CameraCapabilities.fixture(named: "iPhone19,2"))
        let model = CameraScreenModel(service: fake, needsPermission: false)
        await model.activate()
        try await wait { model.lens != nil }
        model.flipCamera()
        try await wait { model.lens?.position == .front }
        func becomes(_ wide: Bool) async throws {
            #expect(try await eventually { await fake.frontWide == wide })
        }
        model.cyclePicker(); try await becomes(true)
        model.cyclePicker(); try await becomes(false)
        model.openPicker(Self.pro)
        model.movePicker(48); try await becomes(true)
        model.closePicker(keep: false); try await becomes(false)
        #expect(model.frontAspect == .tall)
    }

    @Test("Basic stands in where there is no ProRAW or no RAW, and each mode readies its own capture")
    func basic() async throws {
        let fake = FakeCaptureService(capabilities: try CameraCapabilities.fixture(named: "synthetic-single-lens"))
        let model = CameraScreenModel(service: fake, needsPermission: false)
        await model.activate()
        try await wait { model.lens != nil }
        func prepares(_ kind: CaptureKind) async throws {
            #expect(try await eventually { await fake.preparedKind == kind })
        }
        #expect(model.modes == [.basic, .veryRAW, .filmRAW])
        #expect(model.mode == .basic && !model.showsHDR)
        try await prepares(.processed)
        model.choose(.veryRAW); try await prepares(.bayer)
        #expect(!model.showsHDR)
        model.choose(.filmRAW); try await prepares(.bayer)
        #expect(model.showsHDR && model.showsControlsSwitch)
        model.flipCamera()
        try await wait { model.lens?.position == .front }
        #expect(model.modes == [.basic, .filmRAW])
        #expect(model.mode == .filmRAW && model.showsHDR)
        try await prepares(.processed)
        model.shutter()
        model.flipCamera()
        try await wait { model.lens?.position == .back }
        model.choose(.veryRAW); model.flipCamera()
        try await wait { model.lens?.position == .front }
        #expect(model.mode == .basic)
        #expect(model.notice == nil)
    }

    @Test("ProRAW is the lens's largest size; Basic stops at 24 MP")
    func sizes() async throws {
        for (fixture, kind, size) in [("iPhone19,2", CaptureKind.proRAW, PhotoDimensions(width: 8064, height: 6048)),
                                      ("iPhone18,4", .processed, PhotoDimensions(width: 5712, height: 4284))] {
            let fake = FakeCaptureService(capabilities: try CameraCapabilities.fixture(named: fixture))
            let model = CameraScreenModel(service: fake, needsPermission: false)
            await model.activate()
            #expect(try await eventually { await fake.preparedKind == kind })
            let limit = await fake.sizeLimits[kind]
            #expect(model.lens?.maxPhotoDimensions.last { $0.pixels <= limit?.pixels ?? .max } == size)
        }
    }

    @Test("On the iPhone Air the back camera has Basic and the front ProRAW, and each turns into the other")
    func basicOnTheAir() async throws {
        let model = try await model("iPhone18,4")
        #expect(model.modes == [.basic, .veryRAW, .filmRAW])
        #expect(model.mode == .basic)
        model.flipCamera()
        try await wait { model.lens?.position == .front }
        #expect(model.modes == [.proRAW, .veryRAW, .filmRAW])
        #expect(model.mode == .proRAW)
        model.flipCamera()
        try await wait { model.lens?.position == .back }
        #expect(model.mode == .basic)
    }

    @Test("ProRAW is the first-launch mode, and the controls switch is only in FilmRAW")
    func firstLaunch() async throws {
        let model = try await model("iPhone19,2")
        #expect(model.modes == [.proRAW, .veryRAW, .filmRAW])
        #expect(model.mode == .proRAW && model.showsHDR && !model.showsControlsSwitch)
        model.filmControls = true
        #expect(!model.showsFilmControls)
        model.choose(.filmRAW)
        #expect(model.showsFilmControls)
        model.choose(.veryRAW)
        #expect(!model.showsFilmControls)
        #expect([CaptureMode.basic, .proRAW, .veryRAW].map(\.shortName) == ["Basic", "Pro", "Very"])
    }

    @Test("Basic replaces ProRAW on a lens without it, and comes back with the lens")
    func proRAWHides() async throws {
        let model = try await model("synthetic-three-lens")
        model.choose(.proRAW)
        model.flipCamera()
        try await wait { model.lens?.position == .front }
        #expect(model.modes == [.basic, .veryRAW, .filmRAW])
        #expect(model.mode == .basic)
        model.flipCamera()
        try await wait { model.lens?.position == .back }
        #expect(model.mode == .proRAW)
        #expect(model.notice == nil)
    }
}
