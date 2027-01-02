import AVFoundation
import XCTest
@testable import camraw

/// Phone only, held still. VeryRAW and ProRAW shots in turn show the same scene. iOS can write a Bayer DNG with its pixels
/// mixed up after a change of mode, and such a file still has the right type and size.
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

        func shoot(_ name: String, _ kinds: [CaptureKind]) async throws {
            try await Task.sleep(for: .seconds(1))
            for kind in kinds {
                try await service.prepare(kind, maxDimensions: PhotoDimensions(width: 5712, height: 4284))
                try await service.press(kind, pressedAt: .now)
                try await Task.sleep(for: .milliseconds(300))
            }
            for _ in kinds { _ = await log.wait(timeout: .seconds(10)) { if case .stored(let j) = $0 { j } else { nil } } }
            let jobs = try await store.pending()
            XCTAssertEqual(jobs.map(\.kind), kinds, name)
            var first: Looks?
            for (i, job) in jobs.enumerated() {
                let looks = try XCTUnwrap(Looks(store.photo(of: job)), "\(name) \(i)")
                let difference = first.map(looks.difference) ?? 0
                print("SWITCH \(name) \(i) \(job.kind): \(String(format: "%.2f", difference)) from the first")
                // Good ones measure about 0.1, mixed-up ones over 1.
                XCTAssertLessThan(difference, 0.35, "\(name) \(i) \(job.kind)")
                first = first ?? looks
                try await store.finish(job)
            }
        }

        for lens in table.lenses where lens.supports(.bayer) && lens.supports(.proRAW) {
            try await service.select(lensID: lens.id)
            let main = lens.id == table.mainLens?.id
            try await shoot(lens.name, main ? [.proRAW, .bayer, .proRAW, .bayer, .bayer, .proRAW] : [.proRAW, .bayer])
            if lens.hasSquareSensor {
                try await service.setFrontWide(true)
                try await shoot(lens.name + " wide", [.proRAW, .bayer])
            }
        }
        await service.stop()
        #endif
    }
}
