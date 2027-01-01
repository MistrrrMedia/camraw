#if targetEnvironment(simulator)
import SwiftUI
import Testing
import UIKit
@testable import camraw

/// The camera screen compared with the images in Snapshots/, for three screen sizes on any one simulator.
/// To record them again after a design change: TEST_RUNNER_RECORD_SNAPSHOTS=1 Tools/test.sh, then look at them.
@Suite("Snapshots", .serialized) @MainActor
struct SnapshotTests {
    struct Phone: Sendable, CustomTestStringConvertible {
        let name: String
        let size: CGSize
        let top, bottom: CGFloat
        var testDescription: String { name }
        var metrics: ScreenMetrics { ScreenMetrics(width: size.width, height: size.height, safeTop: top, safeBottom: bottom) }
    }
    nonisolated static let phones = [
        Phone(name: "SE", size: CGSize(width: 375, height: 667), top: 0, bottom: 0),
        Phone(name: "Pro", size: CGSize(width: 402, height: 874), top: 62, bottom: 34),
        Phone(name: "ProMax", size: CGSize(width: 440, height: 956), top: 62, bottom: 34),
    ]

    /// Phones whose lenses, front camera and aperture differ.
    nonisolated static let pros = ["iPhone19,2", "iPhone16,2"]

    @Test("As opened, with three back lenses and with one", arguments: phones, ["synthetic-three-lens", "synthetic-single-lens"])
    func opened(_ phone: Phone, _ fixture: String) async throws {
        try await check(phone, try await makeModel(fixture), "\(phone.name) \(fixture)")
    }

    @Test("Lens picker open", arguments: phones, pros)
    func picker(_ phone: Phone, _ fixture: String) async throws {
        let model = try await makeModel(fixture)
        model.openPicker(phone.metrics)
        try await check(phone, model, "\(phone.name) \(fixture) picker")
    }

    @Test("Front camera", arguments: phones, pros)
    func front(_ phone: Phone, _ fixture: String) async throws {
        let model = try await makeModel(fixture)
        model.flipCamera()
        #expect(try await eventually { model.lens?.position == .front && model.ready })
        try await check(phone, model, "\(phone.name) \(fixture) front")
    }

    @Test("EXP and WB on MANUAL", arguments: phones, pros)
    func manual(_ phone: Phone, _ fixture: String) async throws {
        let model = try await makeModel(fixture)
        model.toggleExp(phone.metrics)
        model.toggleWB(phone.metrics)
        #expect(try await eventually { model.valueLabel(.iso) == "400" && model.valueLabel(.wb) == "5230K" })
        try await check(phone, model, "\(phone.name) \(fixture) manual")
    }

    private func makeModel(_ fixture: String) async throws -> CameraScreenModel {
        let fake = FakeCaptureService(capabilities: try CameraCapabilities.fixture(named: fixture), plays: false)
        let model = CameraScreenModel(service: fake, needsPermission: false)
        await model.activate()
        #expect(try await eventually { model.lens != nil && model.ready })
        return model
    }

    private func check(_ phone: Phone, _ model: CameraScreenModel, _ name: String) async throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Snapshots")
        let file = folder.appending(path: name.replacing(" ", with: "-").replacing(",", with: "_") + ".png")
        if ProcessInfo.processInfo.environment["RECORD_SNAPSHOTS"] == "1" {
            let image = try await draw(phone, model, until: nil)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #require(image.pngData()).write(to: file)
            return
        }
        let saved = try #require(UIImage(contentsOfFile: file.path).flatMap(Pixels.init), "No snapshot \(file.lastPathComponent)")
        let image = try await draw(phone, model, until: saved)
        let changed = try #require(Pixels(image)).difference(from: saved)
        if changed > Self.allowed {
            let new = FileManager.default.temporaryDirectory.appending(path: file.lastPathComponent)
            try image.pngData()?.write(to: new)
            Issue.record("\(name): \(changed) pixels changed. Now: \(new.path)")
        }
    }

    /// Pixels that may differ, for edges drawn slightly differently on another Mac or simulator.
    private static let allowed = 40

    /// A drawing's pixels as RGBA bytes.
    private struct Pixels: Equatable {
        let width, height: Int
        let bytes: [UInt8]

        init?(_ image: UIImage) {
            guard let image = image.cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            (width, height) = (image.width, image.height)
            var data = [UInt8](repeating: 0, count: width * height * 4)
            guard let ctx = CGContext(data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            bytes = data
        }

        /// Pixels where a colour is more than 24 of 255 apart; all of them if the sizes differ.
        func difference(from other: Pixels) -> Int {
            guard width == other.width, height == other.height else { return width * height }
            let row = width * 4
            var n = 0
            bytes.withUnsafeBytes { a in
                other.bytes.withUnsafeBytes { b in
                    // Debug builds are slow, so whole rows that match are skipped.
                    for y in 0..<height where memcmp(a.baseAddress! + y * row, b.baseAddress! + y * row, row) != 0 {
                        for i in stride(from: y * row, to: (y + 1) * row, by: 4)
                        where abs(Int(a[i]) - Int(b[i])) > 24 || abs(Int(a[i + 1]) - Int(b[i + 1])) > 24 || abs(Int(a[i + 2]) - Int(b[i + 2])) > 24 {
                            n += 1
                        }
                    }
                }
            }
            return n
        }
    }

    /// The screen in a window of the phone's size, as soon as it matches the saved image. Otherwise once it has stayed
    /// the same for 2 s and 15 pictures: parts of it fade in, and a slow Mac can be late to start that.
    private func draw(_ phone: Phone, _ model: CameraScreenModel, until saved: Pixels?) async throws -> UIImage {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = PhoneWindow(windowScene: scene)
        window.insets = UIEdgeInsets(top: phone.top, left: 0, bottom: phone.bottom, right: 0)
        window.frame = CGRect(origin: .zero, size: phone.size)
        window.rootViewController = UIHostingController(rootView: CameraScreen(model: model))
        window.isHidden = false
        defer { window.isHidden = true }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: phone.size, format: format)
        func picture() -> UIImage { renderer.image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) } }
        let start = ContinuousClock.now
        var last = picture(), pixels = Pixels(last), still = start, same = 0
        while same < 15 || ContinuousClock.now - still < .seconds(2), ContinuousClock.now - start < .seconds(60) {
            if let saved, let pixels, pixels.difference(from: saved) <= Self.allowed { return last }
            try await Task.sleep(for: .milliseconds(60))
            last = picture()
            let now = Pixels(last)
            if now == pixels { same += 1 } else { (still, same) = (.now, 0) }
            pixels = now
        }
        return last
    }
}

/// A window with another phone's safe area.
private final class PhoneWindow: UIWindow {
    var insets = UIEdgeInsets.zero
    override var safeAreaInsets: UIEdgeInsets { insets }
}
#endif
