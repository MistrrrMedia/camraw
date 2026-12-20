import AVFoundation
import UIKit
import XCTest
@testable import someCamera

/// Phone only. Ticket 2.1: one Bayer shot per lens through `CaptureService`, reading the photo's EXIF orientation.
/// Every photo's EXIF orientation must match the rotation coordinator's capture angle for that shot
/// (0° → 1, 90° → 6, 180° → 3, 270° → 8). `UIDevice.orientation` is recorded but not trusted: in the test host it
/// reported portrait on a phone lying in landscape. Run with the phone in different positions.
final class PhotoOrientationTests: XCTestCase {
    @MainActor
    func testPhotoOrientationEveryLens() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        try await Task.sleep(for: .milliseconds(500))
        let held = UIDevice.current.orientation
        let service = CaptureService()
        let log = EventLog(service)
        let table = await service.start()
        _ = await log.wait { if case .running(let r) = $0 { r } else { nil } }
        var lines = ["\(table.model), held \(held.rawValue) (1 portrait, 3/4 landscape, 5/6 flat)"]
        for lens in table.lenses {
            try await service.select(lensID: lens.id)
            try await service.prepare(.bayer, maxDimensions: nil)
            try await Task.sleep(for: .milliseconds(800))
            try await service.capture(.bayer, pressedAt: .now)
            let t = await log.wait(timeout: .seconds(10)) { if case .photoReceived(let t) = $0 { t } else { nil } }
            let orientation = t?.orientation
            lines.append("\(lens.name) | angle \(t?.captureAngle.map { String($0) } ?? "nil") | EXIF \(orientation.map { String($0) } ?? "nil")")
            XCTAssertNotNil(orientation, "\(lens.name): photo has no orientation")
            guard let orientation, let angle = t?.captureAngle else { continue }
            let expected: [Double: UInt32] = [0: 1, 90: 6, 180: 3, 270: 8]
            XCTAssertEqual(orientation, expected[angle], "\(lens.name): angle \(angle) but EXIF \(orientation)")
        }
        await service.stop()
        let text = lines.joined(separator: "\n")
        print(text)
        let a = XCTAttachment(string: text)
        a.name = "photo-orientation"
        a.lifetime = .keepAlways
        add(a)
        #endif
    }
}
