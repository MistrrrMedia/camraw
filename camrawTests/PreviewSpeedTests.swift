import AVFoundation
import SwiftUI
import XCTest
@testable import camraw

/// Phone only. The viewfinder's frame rate and GPU time with the whole camera screen on top (step 2 exit).
final class PreviewSpeedTests: XCTestCase {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [PreviewStats] = []
        func add(_ s: PreviewStats) { lock.withLock { seen.append(s) } }
        func take() -> [PreviewStats] { lock.withLock { defer { seen = [] }; return seen } }
    }

    @MainActor func testPreviewKeepsUp() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        let model = CameraScreenModel(service: CaptureService(), needsPermission: false), log = Log()
        model.renderer.setStatsHandler { log.add($0) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        // Over the test log, so the screen is really drawn.
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: CameraScreen(model: model))
        window.isHidden = false
        defer { window.isHidden = true }
        await model.activate()
        for _ in 0..<500 where !(model.running && model.lens != nil) { try await Task.sleep(for: .milliseconds(10)) }
        let metrics = try XCTUnwrap(model.metrics)
        // A fast shutter, so dim light can't slow the frames down. Every tab open, for the most to draw.
        model.toggleExp(metrics); model.toggleWB(metrics); model.toggleFocus(metrics)
        let count = max(model.pickerLabels.count, 1)
        for n in 0...count {
            if n == count { model.flipCamera() } else if n > 0 { model.cyclePicker() }
            try await Task.sleep(for: .seconds(1.5))
            let fast = try XCTUnwrap(model.values(.shutter).firstIndex { $0.label == "1/125" })
            model.set(.shutter, index: fast)
            try await Task.sleep(for: .seconds(1.5))
            _ = log.take()
            try await Task.sleep(for: .seconds(4.2))
            let stats = log.take(), name = model.lens?.name ?? "?"
            let fps = stats.map(\.fps).min() ?? 0, gpu = stats.map(\.gpuMs).max() ?? 99
            print("PREVIEW \(name): \(String(format: "%.1f fps at worst, GPU %.2f ms average, %.2f ms longest", fps, gpu, stats.map(\.maxGpuMs).max() ?? 0))")
            XCTAssertGreaterThan(fps, 29, name)
            // iOS sends bigger frames from the square front sensor; asking for smaller ones stalls the 3:4 and 4:3 switch.
            XCTAssertLessThan(gpu, model.lens?.hasSquareSensor == true ? 2 : 1, name)
        }
        await model.deactivate()
        #endif
    }
}
