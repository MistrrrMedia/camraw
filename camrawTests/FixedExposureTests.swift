import AVFoundation
import XCTest

/// Phone only. The in-app speed test's conditions (performance › In-app speed test): every lens at 1/250 s, the lens's
/// lowest ISO at or above 100, focus and white balance locked, paced shots, nothing saved. Run once per placement
/// (propped up, face-down, face-up); the metering offset per lens shows which lenses were covered.
/// Waits for the phone to cool to nominal first and records the thermal state per block. Asserts nothing.
final class FixedExposureTests: XCTestCase {
    func testFixedExposureEveryLens() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        var lines: [String] = []
        let cooled = ContinuousClock.now
        while ProcessInfo.processInfo.thermalState != .nominal, ContinuousClock.now - cooled < .seconds(600) {
            try await Task.sleep(for: .seconds(10))
        }
        lines.append("cooldown \((ContinuousClock.now - cooled).components.seconds) s, thermal \(Self.thermal)")
        lines.append("lens | case | shots | ready mean / p95 / worst | photo mean / p95 / worst | EV offset | thermal")
        for device in TestLenses.all {
            let rig = try FixedRig(device)
            try await Task.sleep(for: .seconds(1))
            let offset = String(format: "%.1f", device.exposureTargetOffset)
            var cases: [(String, Bool, CMVideoDimensions?, Int)] = [("Bayer 12 MP", false, nil, 10)]
            for d in rig.sizes {
                let mp = Int(d.width) * Int(d.height) / 1_000_000
                cases.append(("ProRAW \(mp) MP", true, d, mp > 40 ? 20 : 10))
            }
            for (label, proRAW, size, count) in cases {
                rig.output.isAppleProRAWEnabled = proRAW && rig.output.isAppleProRAWSupported
                try await Task.sleep(for: .milliseconds(500))
                _ = try await rig.shoot(proRAW: proRAW, size: size)  // warm-up
                var ready: [Double] = [], photo: [Double] = []
                for _ in 0..<count {
                    let (r, p) = try await rig.shoot(proRAW: proRAW, size: size)
                    ready.append(r); photo.append(p)
                }
                lines.append("\(device.localizedName) | \(label) | \(count) | \(Self.stats(ready)) | \(Self.stats(photo)) | \(offset) | \(Self.thermal)")
            }
            rig.session.stopRunning()
        }
        let text = lines.joined(separator: "\n")
        print(text)
        let a = XCTAttachment(string: text)
        a.name = "fixed-exposure"
        a.lifetime = .keepAlways
        add(a)
        #endif
    }

    static var thermal: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    static func stats(_ x: [Double]) -> String {
        let s = x.sorted()
        let k = Double(s.count - 1) * 0.95, f = Int(k), c = min(f + 1, s.count - 1)
        let p95 = s[f] + (s[c] - s[f]) * (k - Double(f))
        return String(format: "%.0f / %.0f / %.0f", s.reduce(0, +) / Double(s.count), p95, s.last ?? 0)
    }
}

private final class FixedRig: NSObject, AVCapturePhotoCaptureDelegate, AVCapturePhotoOutputReadinessCoordinatorDelegate,
                              AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let output = AVCapturePhotoOutput()
    private let video = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "fixed.video")
    private var coordinator: AVCapturePhotoOutputReadinessCoordinator!
    private let lock = NSLock()
    private var transitions: [(ready: Bool, at: ContinuousClock.Instant)] = []
    private var photos: [Int64: ContinuousClock.Instant] = [:]
    private(set) var sizes: [CMVideoDimensions] = []

    init(_ device: AVCaptureDevice) throws {
        super.init()
        session.beginConfiguration()
        session.sessionPreset = .photo
        session.addInput(try AVCaptureDeviceInput(device: device))
        session.addOutput(output)
        video.setSampleBufferDelegate(self, queue: videoQueue)
        session.addOutput(video)
        session.commitConfiguration()
        sizes = device.activeFormat.supportedMaxPhotoDimensions.sorted { $0.width < $1.width }
        session.beginConfiguration()
        if let largest = sizes.last { output.maxPhotoDimensions = largest }
        output.maxPhotoQualityPrioritization = .quality
        if output.isZeroShutterLagSupported { output.isZeroShutterLagEnabled = true }
        if output.isResponsiveCaptureSupported { output.isResponsiveCaptureEnabled = true }
        session.commitConfiguration()

        try device.lockForConfiguration()
        let f = device.activeFormat
        let iso = min(max(100, f.minISO), f.maxISO)
        let duration = CMTimeClampToRange(CMTime(value: 1, timescale: 250),
                                          range: CMTimeRange(start: f.minExposureDuration, end: f.maxExposureDuration))
        device.setExposureModeCustom(duration: duration, iso: iso, completionHandler: nil)
        if device.isFocusModeSupported(.locked) { device.focusMode = .locked }
        if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
        device.unlockForConfiguration()

        coordinator = AVCapturePhotoOutputReadinessCoordinator(photoOutput: output)
        coordinator.delegate = self
        session.startRunning()
    }

    func shoot(proRAW: Bool, size: CMVideoDimensions?) async throws -> (Double, Double) {
        let types = output.availableRawPhotoPixelFormatTypes
        guard let type = proRAW ? types.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) })
                                : types.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) else {
            throw XCTSkip("RAW type not available")
        }
        let settings = AVCapturePhotoSettings(rawPixelFormatType: type)
        if let size { settings.maxPhotoDimensions = size }
        let id = settings.uniqueID
        let pressed = ContinuousClock.now
        coordinator.startTrackingCaptureRequest(using: settings)
        output.capturePhoto(with: settings, delegate: self)
        let returned = ContinuousClock.now
        var arrived: ContinuousClock.Instant?
        while arrived == nil, ContinuousClock.now - pressed < .seconds(20) {
            try await Task.sleep(for: .milliseconds(5))
            arrived = lock.withLock { photos[id] }
        }
        try await Task.sleep(for: .milliseconds(100))
        let after = lock.withLock { transitions.filter { $0.at >= pressed } }
        var readyAt = returned
        if let drop = after.firstIndex(where: { !$0.ready }), let back = after[drop...].first(where: { $0.ready }) { readyAt = back.at }
        let ms: (ContinuousClock.Instant) -> Double = { t in
            let c = (t - pressed).components
            return Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15
        }
        return (ms(readyAt), arrived.map(ms) ?? .nan)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let now = ContinuousClock.now
        lock.withLock { photos[photo.resolvedSettings.uniqueID] = now }
    }

    func readinessCoordinator(_ coordinator: AVCapturePhotoOutputReadinessCoordinator,
                              captureReadinessDidChange captureReadiness: AVCapturePhotoOutput.CaptureReadiness) {
        let now = ContinuousClock.now
        lock.withLock { transitions.append((captureReadiness == .ready, now)) }
    }
}
