import AVFoundation
import CoreImage
import ImageIO
import XCTest
@testable import camraw

/// Phone only, held still. VeryRAW and ProRAW shots in turn show the same scene. iOS can write a Bayer DNG with its pixels
/// mixed up after a change of mode, and such a file still has the right type and size. ProRAW is
/// the lens's largest size on the main lens; iOS gives 12 MP on the others in dim light.
final class ModeSwitchPhotoTests: XCTestCase {
    func testPhotosLookRightAfterModeSwitches() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        let folder = URL.temporaryDirectory.appending(path: "switches-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder), service = CaptureService(store: store), log = EventLog(service)
        let table = await service.start()
        _ = await log.wait { if case .running(let r) = $0 { r } else { nil } }

        func shoot(_ lens: LensCapabilities, _ name: String, _ kinds: [CaptureKind]) async throws {
            try await Task.sleep(for: .seconds(1))
            for kind in kinds {
                try await service.prepare(kind, maxDimensions: nil)
                try await service.press(kind, pressedAt: .now)
                try await Task.sleep(for: .milliseconds(300))
            }
            for _ in kinds { _ = await log.wait(timeout: .seconds(10)) { if case .stored(let j) = $0 { j } else { nil } } }
            let jobs = try await store.pending()
            XCTAssertEqual(jobs.map(\.kind), kinds, name)
            let largest = lens.maxPhotoDimensions.map { Int(max($0.width, $0.height)) }.max()
            var first: Looks?
            for (i, job) in jobs.enumerated() {
                let looks = try XCTUnwrap(Looks(store.photo(of: job)), "\(name) \(i)")
                let difference = first.map(looks.difference) ?? 0
                let size = try XCTUnwrap(dngSize(store.photo(of: job)))
                print("SWITCH \(name) \(i) \(job.kind): \(size.long)x\(size.short), \(String(format: "%.2f", difference)) from the first")
                XCTAssertEqual(Double(size.long) / Double(size.short), 4 / 3, accuracy: 0.01, "\(name) \(i)")
                if job.kind == .proRAW, lens.id == table.mainLens?.id { XCTAssertEqual(size.long, largest, "\(name) \(i)") }
                // Good ones measure up to 0.33 in dim light, mixed-up ones over 1.
                XCTAssertLessThan(difference, 0.6, "\(name) \(i) \(job.kind)")
                first = first ?? looks
                try await store.finish(job)
            }
        }

        for lens in table.lenses where lens.supports(.bayer) && lens.supports(.proRAW) {
            try await service.select(lensID: lens.id)
            let main = lens.id == table.mainLens?.id
            try await shoot(lens, lens.name, main ? [.proRAW, .bayer, .proRAW, .bayer, .bayer, .proRAW] : [.proRAW, .bayer])
            if lens.hasSquareSensor {
                try await service.setFrontWide(true)
                try await shoot(lens, lens.name + " wide", [.proRAW, .bayer])
            }
        }
        await service.stop()
        #endif
    }

    /// Three quick ProRAW presses, then straight to VeryRAW at 12 MP: the ones still waiting keep theirs.
    /// Then two VeryRAW shots with different white balances: the same sensor data, and each DNG says its own.
    /// Needs steady light: a lamp that changes color fails it.
    func testWaitingPressesKeepTheirSizeAndWhiteBalanceIsMetadata() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        let folder = URL.temporaryDirectory.appending(path: "sizes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder), service = CaptureService(store: store), log = EventLog(service)
        let main = try unwrap(await service.start().mainLens)
        _ = await log.wait { if case .running(let r) = $0 { r } else { nil } }
        func stored() async -> Job? { await log.wait(timeout: .seconds(15)) { if case .stored(let j) = $0 { j } else { nil } } }

        try await service.prepare(.proRAW, maxDimensions: nil)
        try await Task.sleep(for: .seconds(1))
        for _ in 0..<3 { try await service.press(.proRAW, pressedAt: .now) }
        try await service.prepare(.bayer, maxDimensions: PhotoDimensions(width: 4032, height: 3024))
        var proRAW: Looks?
        for i in 0..<3 {
            let job = try unwrap(await stored())
            let size = try XCTUnwrap(dngSize(store.photo(of: job)))
            print("SIZE waiting \(i): \(size.long)x\(size.short)")
            XCTAssertEqual(size.long, main.maxPhotoDimensions.map { Int($0.width) }.max())
            proRAW = Looks(store.photo(of: job), kelvin: 5000)
        }

        var shots: [(asShot: Float, looks: Looks)] = []
        for kelvin in [3000.0, 7000] {
            await service.apply(CameraControls(kelvin: kelvin))
            try await Task.sleep(for: .seconds(1))
            try await service.press(.bayer, pressedAt: .now)
            let url = store.photo(of: try unwrap(await stored()))
            shots.append((try XCTUnwrap(CIRAWFilter(imageURL: url)).neutralTemperature, try XCTUnwrap(Looks(url, kelvin: 5000))))
        }
        let difference = shots[0].looks.difference(shots[1].looks)
        print("WB as shot \(shots.map(\.asShot)), sensor data \(String(format: "%.3f", difference)) apart")
        XCTAssertEqual(shots[0].asShot, 3000, accuracy: 400)
        XCTAssertEqual(shots[1].asShot, 7000, accuracy: 900)
        XCTAssertLessThan(difference, 0.1)
        XCTAssertLessThan(shots[0].looks.difference(try XCTUnwrap(proRAW)), 0.6)
        await service.stop()
        #endif
    }

    /// `XCTUnwrap` itself can't take an `await`.
    private func unwrap<T>(_ value: T?) throws -> T { try XCTUnwrap(value) }

    private func dngSize(_ url: URL) -> (long: Int, short: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (max(w, h), min(w, h))
    }
}
