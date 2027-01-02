import AVFoundation
import ImageIO
import XCTest
@testable import camraw

/// Phone only. Ticket 3.1: five quick presses in VeryRAW and in ProRAW at 12 MP are on disk as whole DNGs, in the order
/// pressed. They go to a temporary folder, never to Photos.
final class ShotsOnDiskTests: XCTestCase {
    func testQuickPressesReachTheDisk() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        let folder = URL.temporaryDirectory.appending(path: "shots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder)
        let service = CaptureService(store: store), log = EventLog(service)
        let table = await service.start()
        let main = try XCTUnwrap(table.mainLens)
        _ = await log.wait { if case .running(let r) = $0 { r } else { nil } }
        for kind in [CaptureKind.bayer, .proRAW] where main.supports(kind) {
            try await service.prepare(kind, maxDimensions: PhotoDimensions(width: 4032, height: 3024))
            try await Task.sleep(for: .seconds(1))
            let start = Date.now
            for _ in 0..<5 {
                try await service.press(kind, pressedAt: .now)
                try await Task.sleep(for: .milliseconds(150))
            }
            for i in 0..<5 {
                let job = await log.wait(timeout: .seconds(15)) { if case .stored(let j) = $0 { j } else { nil } }
                XCTAssertNotNil(job, "\(kind) \(i)")
            }
            let done = Date.now.timeIntervalSince(start)
            var ready: [Int] = []
            for _ in 0..<5 {
                if let t = await log.wait(timeout: .seconds(1), { if case .shotReady(let t) = $0 { t } else { nil } }) { ready.append(Int(t.pressToReadyMs ?? -1)) }
            }
            // A new store on the same folder, as after a restart.
            let jobs = try await JobStore(folder: folder).pending().filter { $0.kind == kind }
            XCTAssertEqual(jobs.count, 5, "\(kind)")
            XCTAssertEqual(Set(jobs.map(\.taken)).count, 5)
            for job in jobs {
                let url = store.photo(of: job)
                let source = CGImageSourceCreateWithURL(url as CFURL, nil)
                let info = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
                let type = source.flatMap(CGImageSourceGetType) as String? ?? "none"
                XCTAssertEqual(type, "com.adobe.raw-image")
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                print("DISK \(kind) +\(Int(job.taken.timeIntervalSince(start) * 1000)) ms: \(type) \(info?[kCGImagePropertyPixelWidth] ?? 0)x\(info?[kCGImagePropertyPixelHeight] ?? 0), \(size / 1_000_000) MB")
                try await store.finish(job)
            }
            print("DISK \(kind): five on disk \(Int(done * 1000)) ms after the first press; press to ready \(ready) ms")
        }
        let left = try await store.pending()
        XCTAssertEqual(left, [])
        await service.stop()
        #endif
    }

    /// Ticket 3.2: leaving the app straight after five quick presses still gets all five onto the disk.
    func testStoppingWaitsForShots() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        let folder = URL.temporaryDirectory.appending(path: "shots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder), service = CaptureService(store: store), log = EventLog(service)
        _ = await service.start()
        _ = await log.wait { if case .running(let r) = $0 { r } else { nil } }
        try await service.prepare(.proRAW, maxDimensions: PhotoDimensions(width: 4032, height: 3024))
        try await Task.sleep(for: .seconds(1))
        for _ in 0..<5 { try await service.press(.proRAW, pressedAt: .now) }
        let start = ContinuousClock.now
        await service.stop()
        let count = try await store.pending().count
        print("DISK \(count) of 5 on disk; stopping took \(Int((ContinuousClock.now - start).milliseconds)) ms")
        XCTAssertEqual(count, 5)
        #endif
    }
}
