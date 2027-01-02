import AVFoundation
import CoreImage
import Foundation
import Testing
import XCTest
@testable import camraw

/// capture-options › Flash, on the fake camera.
@Suite("Flash") @MainActor
struct FlashTests {
    private func make(_ settings: UserDefaults? = nil) async throws -> (model: CameraScreenModel, camera: FakeCaptureService) {
        let fake = FakeCaptureService(capabilities: try CameraCapabilities.fixture(named: "synthetic-three-lens"), plays: false)
        let model = CameraScreenModel(service: fake, settings: settings, needsPermission: false)
        await model.activate()
        #expect(try await eventually { model.lens != nil && model.ready })
        return (model, fake)
    }

    @Test("Each photo uses the setting from when the shutter was pressed")
    func perPress() async throws {
        let (model, camera) = try await make()
        model.flashOn = true
        model.shutter()
        model.flashOn = false
        #expect(try await eventually { await camera.flashes == [true] })
        model.shutter()
        #expect(try await eventually { await camera.flashes == [true, false] })
    }

    @Test("A lens without a flash hides the button and keeps the setting")
    func noFlash() async throws {
        let (model, camera) = try await make()
        model.flashOn = true
        model.flipCamera()
        #expect(try await eventually { model.lens?.position == .front && model.ready })
        #expect(!model.showsFlash)
        model.shutter()
        #expect(try await eventually { await camera.flashes == [false] })
        model.flipCamera()
        #expect(try await eventually { model.lens?.position == .back })
        #expect(model.showsFlash && model.flashOn)
    }

    @Test("Flash takes EXP to AUTO and greys it out; the MANUAL values are back once it is off")
    func exposure() async throws {
        let (model, camera) = try await make()
        let metrics = ScreenMetrics(width: 402, height: 874, safeTop: 62, safeBottom: 34)
        model.choose(.veryRAW)
        model.toggleExp(metrics)
        #expect(try await eventually { model.valueLabel(.iso) == "400" })
        model.step(.iso, by: 3)
        let set = model.valueLabel(.iso)
        #expect(set == "800")
        #expect(try await eventually { if case .manual(800, _, _) = await camera.controls.exposure { true } else { false } })

        model.flashOn = true
        #expect(model.flashSetsExposure && !model.expManual && model.tabs.isEmpty)
        #expect(try await eventually { await camera.controls.exposure == .auto(thirds: 0) })
        model.toggleExp(metrics)
        #expect(!model.expManual)
        // The others still work, and don't lose EXP's values.
        model.toggleWB(metrics)
        #expect(model.tabs == [.wb])
        model.stepEV(3)
        #expect(try await eventually { await camera.controls.exposure == .auto(thirds: 3) })

        model.flashOn = false
        #expect(model.expManual && model.wbManual && model.ev == 0)
        #expect(model.valueLabel(.iso) == set)
        #expect(try await eventually { if case .manual(800, _, _) = await camera.controls.exposure { true } else { false } })
    }

    @Test("In ProRAW flash greys out WB too; its value is back in VeryRAW or once flash is off")
    func whiteBalance() async throws {
        let (model, camera) = try await make()
        let metrics = ScreenMetrics(width: 402, height: 874, safeTop: 62, safeBottom: 34)
        model.toggleWB(metrics)
        #expect(try await eventually { model.valueLabel(.wb) == "5230K" })
        #expect(try await eventually { await camera.controls.kelvin == 5230 })

        model.flashOn = true
        #expect(model.mode == .proRAW && model.flashSetsWB && !model.wbManual && model.tabs.isEmpty)
        #expect(try await eventually { await camera.controls.kelvin == nil })
        model.toggleWB(metrics)
        model.toggleFocus(metrics)
        #expect(model.tabs == [.focus])

        model.choose(.veryRAW)
        #expect(!model.flashSetsWB && model.flashSetsExposure && model.tabs == [.wb, .focus])
        #expect(try await eventually { await camera.controls.kelvin == 5230 })
        model.choose(.proRAW)
        #expect(try await eventually { await camera.controls.kelvin == nil })
        model.flashOn = false
        #expect(model.wbManual && model.valueLabel(.wb) == "5230K")
        #expect(try await eventually { await camera.controls.kelvin == 5230 })
    }

    @Test("Off at first, then as it was left")
    func remembered() async throws {
        let name = "flash-\(UUID().uuidString)", settings = try #require(UserDefaults(suiteName: name))
        defer { settings.removePersistentDomain(forName: name) }
        let first = try await make(settings).model
        #expect(!first.flashOn)
        first.flashOn = true
        #expect(try await make(settings).model.flashOn)
    }
}

/// Phone only. iOS turns the flash off while the phone is hot.
final class FlashPhotoTests: XCTestCase {
    /// 12 photos on the main lens.
    func testFlashFiresOnlyWhenOn() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        let folder = URL.temporaryDirectory.appending(path: "flash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder), service = CaptureService(store: store), log = EventLog(service)
        let lens = await service.start().mainLens
        let id = try XCTUnwrap(lens).id
        _ = await log.wait { if case .running(let r) = $0 { r } else { nil } }
        try await Task.sleep(for: .seconds(1))

        func shoot(_ kind: CaptureKind, flash: Bool, _ name: String) async throws -> (timing: ShotTiming, kelvin: Float) {
            try await service.prepare(kind, maxDimensions: nil)
            try await service.press(kind, flash: flash, pressedAt: .now)
            let shot = await log.wait(timeout: .seconds(10)) { if case .photoReceived(let t) = $0 { t } else { nil } }
            let stored = await log.wait(timeout: .seconds(10)) { if case .stored(let j) = $0 { j } else { nil } }
            let t = try XCTUnwrap(shot, name), job = try XCTUnwrap(stored, name)
            let kelvin = try XCTUnwrap(CIRAWFilter(imageURL: store.photo(of: job))).neutralTemperature
            print("FLASH \(name): fired \(t.flashFired.map(String.init) ?? "?"), \(t.width)x\(t.height), ISO \(t.iso ?? 0), \(t.exposureSeconds ?? 0) s, \(kelvin) K, \(Int(t.pressToPhotoMs ?? 0)) ms")
            XCTAssertEqual(t.flashFired, flash, name)
            return (t, kelvin)
        }
        _ = try await shoot(.bayer, flash: true, "VeryRAW on")
        _ = try await shoot(.bayer, flash: false, "VeryRAW off")
        _ = try await shoot(.proRAW, flash: true, "ProRAW on")
        await service.apply(CameraControls(exposure: .manual(iso: 200, seconds: 1.0 / 60, aperture: nil)))
        // iOS sets the flash photo's exposure; the next one without has the fixed values again.
        for kind in [CaptureKind.bayer, .proRAW] {
            _ = try await shoot(kind, flash: true, "\(kind) manual")
            let next = try await shoot(kind, flash: false, "\(kind) manual, off").timing
            XCTAssertEqual(try XCTUnwrap(next.iso), 200, accuracy: 10)
            XCTAssertEqual(try XCTUnwrap(next.exposureSeconds), 1.0 / 60, accuracy: 0.001)
        }
        // Locked exposure is back after a flash photo too.
        await service.apply(CameraControls())
        try await Task.sleep(for: .seconds(1))
        await service.setPoint(CGPoint(x: 0.5, y: 0.5), meter: true, focus: true)
        let locked = await service.lock(meter: true, focus: true)
        XCTAssertTrue(locked)
        let reading = await service.reading(), before = try XCTUnwrap(reading)
        _ = try await shoot(.bayer, flash: true, "VeryRAW locked")
        let after = try await shoot(.bayer, flash: false, "VeryRAW locked, off").timing
        let change = log2(try XCTUnwrap(after.iso) * XCTUnwrap(after.exposureSeconds) / (before.iso * before.seconds))
        XCTAssertEqual(change, 0, accuracy: 0.15)
        await service.setPoint(nil, meter: true, focus: true)
        // White balance and focus set by hand hold.
        await service.apply(CameraControls(kelvin: 3000, focus: [id: 0.3]))
        try await Task.sleep(for: .seconds(1))
        let kelvin = try await shoot(.bayer, flash: true, "VeryRAW 3000 K, focus 0.3").kelvin
        XCTAssertEqual(kelvin, 3000, accuracy: 400)
        for _ in 0..<2 {
            let position = await service.holdPosition(settled: false)
            XCTAssertEqual(try XCTUnwrap(position), 0.3, accuracy: 0.02)
            _ = try await shoot(.proRAW, flash: true, "ProRAW focus 0.3")
        }
        await service.stop()
        #endif
    }

    /// 10 photos: in VeryRAW a white balance set by hand is the same in the DNG with flash as without. In ProRAW iOS writes
    /// its own, about 4700 K, so the app greys out WB there.
    func testFlashKeepsWhiteBalance() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        let folder = URL.temporaryDirectory.appending(path: "flash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder), service = CaptureService(store: store), log = EventLog(service)
        let table = await service.start(), main = try XCTUnwrap(table.mainLens)
        _ = await log.wait { if case .running(let r) = $0 { r } else { nil } }

        func shoot(_ lens: LensCapabilities, _ kind: CaptureKind, _ kelvin: Double, flash: Bool) async throws -> Double {
            try await service.prepare(kind, maxDimensions: nil)
            try await service.press(kind, flash: flash, pressedAt: .now)
            let shot = await log.wait(timeout: .seconds(10)) { if case .photoReceived(let t) = $0 { t } else { nil } }
            let stored = await log.wait(timeout: .seconds(10)) { if case .stored(let j) = $0 { j } else { nil } }
            let job = try XCTUnwrap(stored)
            let tagged = Double(try XCTUnwrap(CIRAWFilter(imageURL: store.photo(of: job))).neutralTemperature)
            try await store.finish(job)
            print("WB \(table.label(for: lens)) \(kind) set \(Int(kelvin)), flash \(flash ? "on " : "off"): \(Int(tagged)) K")
            XCTAssertEqual(shot?.flashFired, flash)
            return tagged
        }
        for lens in [main] + table.lenses.filter({ $0.id != main.id && $0.supportsBayerRAW && ($0.position == .back || $0.id == table.lenses.last?.id) }) {
            try await service.select(lensID: lens.id)
            for kelvin in [3000.0, 7000] {
                await service.apply(CameraControls(kelvin: kelvin))
                try await Task.sleep(for: .milliseconds(700))
                guard lens.id == main.id else {
                    let tagged = try await shoot(lens, .bayer, kelvin, flash: true)
                    XCTAssertEqual(tagged, kelvin, accuracy: kelvin * 0.13, lens.name)
                    continue
                }
                let without = try await shoot(lens, .bayer, kelvin, flash: false)
                let with = try await shoot(lens, .bayer, kelvin, flash: true)
                XCTAssertEqual(with, without, accuracy: 50)
                XCTAssertEqual(with, kelvin, accuracy: kelvin * 0.13)
            }
        }
        await service.stop()
        #endif
    }
}
