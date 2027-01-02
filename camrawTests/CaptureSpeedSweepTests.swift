import AVFoundation
import XCTest

/// Phone only. Measures press-to-ready and press-to-photo on every lens for each RAW kind and size,
/// with fast capture prioritization on and off. Quality prioritization can't be set on RAW captures (the phone
/// raises "Unsupported when capturing RAW"). Asserts nothing; read the attachment.
final class CaptureSpeedSweepTests: XCTestCase {
    func testSweepCaptureSpeedSettings() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        var lines: [String] = []
        for device in TestLenses.all {
            let rig = try SweepRig(device)
            let dims = device.activeFormat.supportedMaxPhotoDimensions.sorted { $0.width < $1.width }
            struct Case { let label: String; let proRAW: Bool; let size: CMVideoDimensions?; let fast: Bool }
            let fastOptions = rig.output.isFastCapturePrioritizationSupported ? [false, true] : [false]
            var cases: [Case] = []
            for fast in fastOptions {
                cases.append(Case(label: "Bayer", proRAW: false, size: nil, fast: fast))
                for d in dims {
                    cases.append(Case(label: "ProRAW \(Int(d.width) * Int(d.height) / 1_000_000) MP", proRAW: true, size: d, fast: fast))
                }
            }

            lines += ["", "\(device.localizedName), fast capture supported: \(rig.output.isFastCapturePrioritizationSupported)",
                         "case | fast | ready ms (3 shots) | photo ms (3 shots)"]
            for c in cases {
                rig.configure(proRAW: c.proRAW, fast: c.fast)
                try await Task.sleep(for: .milliseconds(500))
                var ready: [Double] = [], photo: [Double] = []
                for _ in 0..<3 {
                    let (r, p) = try await rig.shoot(proRAW: c.proRAW, size: c.size)
                    ready.append(r); photo.append(p)
                }
                lines.append("\(c.label) | \(c.fast ? "on" : "off") | \(ready.map { String(format: "%.0f", $0) }.joined(separator: ", ")) | \(photo.map { String(format: "%.0f", $0) }.joined(separator: ", "))")
            }
            rig.session.stopRunning()
        }
        let text = lines.joined(separator: "\n")
        print(text)
        let a = XCTAttachment(string: text)
        a.name = "capture-speed-sweep"
        a.lifetime = .keepAlways
        add(a)
        #endif
    }
}

private final class SweepRig: NSObject, AVCapturePhotoCaptureDelegate, AVCapturePhotoOutputReadinessCoordinatorDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let output = AVCapturePhotoOutput()
    private var coordinator: AVCapturePhotoOutputReadinessCoordinator!
    private let lock = NSLock()
    private var transitions: [(ready: Bool, at: ContinuousClock.Instant)] = []
    private var photos: [Int64: ContinuousClock.Instant] = [:]

    init(_ device: AVCaptureDevice) throws {
        super.init()
        session.beginConfiguration()
        session.sessionPreset = .photo
        session.addInput(try AVCaptureDeviceInput(device: device))
        session.addOutput(output)
        if let largest = device.activeFormat.supportedMaxPhotoDimensions.max(by: { $0.width < $1.width }) {
            output.maxPhotoDimensions = largest
        }
        if output.isZeroShutterLagSupported { output.isZeroShutterLagEnabled = true }
        if output.isResponsiveCaptureSupported { output.isResponsiveCaptureEnabled = true }
        session.commitConfiguration()
        coordinator = AVCapturePhotoOutputReadinessCoordinator(photoOutput: output)
        coordinator.delegate = self
        session.startRunning()
    }

    func configure(proRAW: Bool, fast: Bool) {
        output.isAppleProRAWEnabled = proRAW && output.isAppleProRAWSupported
        if output.isFastCapturePrioritizationSupported { output.isFastCapturePrioritizationEnabled = fast }
    }

    /// One shot. Returns press-to-ready and press-to-photo in ms, then waits for the photo before returning.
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
        let deadline = pressed + .seconds(20)
        while arrived == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            arrived = lock.withLock { photos[id] }
        }
        let after = lock.withLock { transitions.filter { $0.at >= pressed } }
        // Ready = the first return to ready after the shot made the output not ready; if it never did, the request's return.
        var readyAt = returned
        if let drop = after.firstIndex(where: { !$0.ready }),
           let back = after[drop...].first(where: { $0.ready }) {
            readyAt = back.at
        }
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
