import AVFoundation
import XCTest

/// Phone only. Experiments on the back wide camera to find what shortens the wait after a 48 MP RAW shot.
/// Every configuration gets a fresh session. Asserts nothing; read the attachment.
final class LargeRawExperimentTests: XCTestCase {
    struct Config: CustomStringConvertible {
        var name: String
        var proRAW = true
        var bayerSize48 = false
        var maxQuality = AVCapturePhotoOutput.QualityPrioritization.balanced
        var zeroShutterLag = true
        var responsive = true
        var prepare = false
        var videoOutput = true
        var videoHDROff = false
        var deferred = false
        var description: String { name }
    }

    func testProRAW48Settings() async throws {
        try await run([
            Config(name: "baseline (as the app)"),
            Config(name: "prepared settings", prepare: true),
            Config(name: "output max quality: speed", maxQuality: .speed),
            Config(name: "output max quality: quality", maxQuality: .quality),
            Config(name: "responsive capture off", responsive: false),
            Config(name: "zero shutter lag + responsive off", zeroShutterLag: false, responsive: false),
            Config(name: "no video output", videoOutput: false),
            Config(name: "video HDR off", videoHDROff: true),
            Config(name: "deferred delivery", deferred: true),
            Config(name: "speed + prepared + video HDR off", maxQuality: .speed, prepare: true, videoHDROff: true),
        ], attachment: "proraw-48-experiments")
    }

    /// A/B: the app's setup against the output quality ceiling at .quality, 10 paced 48 MP ProRAW shots each
    /// on the main lens, alternating in blocks of 5 so heat and drift hit both equally.
    func testQualityCeilingAB() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        var lines: [String] = []
        for device in TestLenses.mainLarge {
            let configs = [Config(name: "as the app"), Config(name: "quality ceiling", maxQuality: .quality)]
            var samples: [[Double]] = [[], []]
            var sizes: Set<String> = []
            for block in 0..<4 {
                let i = block % 2
                let rig = try ExperimentRig(device, configs[i])
                try await Task.sleep(for: .seconds(1))
                _ = try await rig.shoot()  // warm-up, not counted
                for _ in 0..<5 {
                    let r = try await rig.shoot()
                    samples[i].append(r.readyMs)
                    sizes.insert(r.size)
                }
                rig.session.stopRunning()
            }
            func median(_ x: [Double]) -> Double {
                let s = x.sorted(); return (s[(s.count - 1) / 2] + s[s.count / 2]) / 2
            }
            lines.append("")
            lines.append(device.localizedName)
            lines += ["config | shots | mean | median | worst | sizes \(sizes.sorted())"]
            for (i, c) in configs.enumerated() {
                let x = samples[i]
                lines.append(String(format: "%@ | %d | %.0f | %.0f | %.0f", c.name, x.count,
                                    x.reduce(0, +) / Double(x.count), median(x), x.max() ?? 0))
            }
            lines.append("raw as the app: " + samples[0].map { String(format: "%.0f", $0) }.joined(separator: ","))
            lines.append("raw quality ceiling: " + samples[1].map { String(format: "%.0f", $0) }.joined(separator: ","))
        }
        let text = lines.joined(separator: "\n")
        print(text)
        let a = XCTAttachment(string: text)
        a.name = "quality-ceiling-ab"
        a.lifetime = .keepAlways
        add(a)
        #endif
    }

    /// What a deferred ProRAW shot delivers: which callback, how many bytes, and whether it is a DNG (TIFF header).
    func testDeferredProRAW48Payload() async throws {
        try await run([Config(name: "compare: not deferred"), Config(name: "deferred", deferred: true), Config(name: "deferred + prepared", prepare: true, deferred: true)],
                      attachment: "deferred-payload")
    }

    /// Separate test: if the phone rejects 48 MP Bayer settings it raises an exception and ends the run.
    func testBayer48() async throws {
        try await run([Config(name: "Bayer at 48 MP", proRAW: false, bayerSize48: true)], attachment: "bayer-48-experiment")
    }

    private func run(_ configs: [Config], attachment: String) async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        var lines = ["config | ready ms (shots 2-3) | photo ms (shots 2-3) | size | supported"]
        for device in (configs.contains { $0.bayerSize48 } ? TestLenses.all : TestLenses.mainLarge) {
            lines.append(device.localizedName)
            for config in configs {
                let rig = try ExperimentRig(device, config)
                try await Task.sleep(for: .seconds(1))
                var ready: [Double] = [], photo: [Double] = []
                var size = "-"
                for shot in 0..<3 {
                    let r = try await rig.shoot()
                    size = r.size
                    // The first shot also pays for warm-up; leave it out.
                    if shot > 0 { ready.append(r.readyMs); photo.append(r.photoMs) }
                }
                rig.session.stopRunning()
                let f: ([Double]) -> String = { $0.map { String(format: "%.0f", $0) }.joined(separator: ", ") }
                lines.append("\(config.name) | \(f(ready)) | \(f(photo)) | \(size) | \(rig.notes)")
            }
        }
        let text = lines.joined(separator: "\n")
        print(text)
        let a = XCTAttachment(string: text)
        a.name = attachment
        a.lifetime = .keepAlways
        add(a)
        #endif
    }
}

private final class ExperimentRig: NSObject, AVCapturePhotoCaptureDelegate, AVCapturePhotoOutputReadinessCoordinatorDelegate,
                                   AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let output = AVCapturePhotoOutput()
    private let video = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "experiment.video")
    private var coordinator: AVCapturePhotoOutputReadinessCoordinator!
    private let config: LargeRawExperimentTests.Config
    private var largest = CMVideoDimensions(width: 0, height: 0)
    private let lock = NSLock()
    private var transitions: [(ready: Bool, at: ContinuousClock.Instant)] = []
    private var photos: [Int64: (ContinuousClock.Instant, CMVideoDimensions)] = [:]
    var notes = ""

    init(_ device: AVCaptureDevice, _ config: LargeRawExperimentTests.Config) throws {
        self.config = config
        super.init()
        session.beginConfiguration()
        session.sessionPreset = .photo
        session.addInput(try AVCaptureDeviceInput(device: device))
        session.addOutput(output)
        if config.videoOutput {
            video.setSampleBufferDelegate(self, queue: videoQueue)
            session.addOutput(video)
        }
        session.commitConfiguration()
        // The preset's format is active only after the commit, so read the photo sizes now.
        largest = device.activeFormat.supportedMaxPhotoDimensions.max { $0.width < $1.width } ?? largest
        session.beginConfiguration()
        output.maxPhotoDimensions = largest
        output.maxPhotoQualityPrioritization = config.maxQuality
        output.isAppleProRAWEnabled = config.proRAW && output.isAppleProRAWSupported
        if config.zeroShutterLag, output.isZeroShutterLagSupported { output.isZeroShutterLagEnabled = true }
        if !config.zeroShutterLag { output.isZeroShutterLagEnabled = false }
        if output.isResponsiveCaptureSupported { output.isResponsiveCaptureEnabled = config.responsive }
        if config.deferred {
            notes += "deferred supported \(output.isAutoDeferredPhotoDeliverySupported); "
            if output.isAutoDeferredPhotoDeliverySupported { output.isAutoDeferredPhotoDeliveryEnabled = true }
        }
        session.commitConfiguration()

        if config.videoHDROff {
            try device.lockForConfiguration()
            device.automaticallyAdjustsVideoHDREnabled = false
            if device.activeFormat.isVideoHDRSupported { device.isVideoHDREnabled = false }
            device.unlockForConfiguration()
        }
        notes += "ZSL \(output.isZeroShutterLagEnabled), responsive \(output.isResponsiveCaptureEnabled), ProRAW \(output.isAppleProRAWEnabled)"

        coordinator = AVCapturePhotoOutputReadinessCoordinator(photoOutput: output)
        coordinator.delegate = self
        session.startRunning()
        if config.prepare, let s = makeSettings() {
            output.setPreparedPhotoSettingsArray([s], completionHandler: nil)
        }
    }

    private func makeSettings() -> AVCapturePhotoSettings? {
        let types = output.availableRawPhotoPixelFormatTypes
        guard let type = config.proRAW ? types.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) })
                                       : types.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) else { return nil }
        let s = AVCapturePhotoSettings(rawPixelFormatType: type)
        if config.proRAW || config.bayerSize48 { s.maxPhotoDimensions = largest }
        return s
    }

    func shoot() async throws -> (readyMs: Double, photoMs: Double, size: String) {
        guard let settings = makeSettings() else { throw XCTSkip("RAW type not available") }
        let id = settings.uniqueID
        let pressed = ContinuousClock.now
        coordinator.startTrackingCaptureRequest(using: settings)
        output.capturePhoto(with: settings, delegate: self)
        let returned = ContinuousClock.now

        var arrived: (ContinuousClock.Instant, CMVideoDimensions)?
        let deadline = pressed + .seconds(20)
        while arrived == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            arrived = lock.withLock { photos[id] }
        }
        // Let the readiness callback for this shot land before reading the transitions.
        try await Task.sleep(for: .milliseconds(100))
        let after = lock.withLock { transitions.filter { $0.at >= pressed } }
        var readyAt = returned
        if let drop = after.firstIndex(where: { !$0.ready }), let back = after[drop...].first(where: { $0.ready }) {
            readyAt = back.at
        }
        let ms: (ContinuousClock.Instant) -> Double = { t in
            let c = (t - pressed).components
            return Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15
        }
        let size = arrived.map { "\($0.1.width)x\($0.1.height)" } ?? "none"
        return (ms(readyAt), arrived.map { ms($0.0) } ?? .nan, size)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let now = ContinuousClock.now
        lock.withLock { photos[photo.resolvedSettings.uniqueID] = (now, photo.resolvedSettings.rawPhotoDimensions) }
        if config.deferred || config.name.hasPrefix("compare") { describe("photo", photo.fileDataRepresentation(), raw: photo.isRawPhoto) }
    }

    private func describe(_ kind: String, _ data: Data?, raw: Bool) {
        let head = data.map { Array($0.prefix(4)) } ?? []
        let tiff = head.starts(with: [0x49, 0x49, 0x2A, 0x00]) || head.starts(with: [0x4D, 0x4D, 0x00, 0x2A])
        lock.withLock { notes += "; \(kind) raw=\(raw) \(data?.count ?? 0) B \(tiff ? "TIFF/DNG" : "not DNG")" }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCapturingDeferredPhotoProxy proxy: AVCaptureDeferredPhotoProxy?, error: Error?) {
        let now = ContinuousClock.now
        if let proxy {
            lock.withLock { photos[proxy.resolvedSettings.uniqueID] = (now, proxy.resolvedSettings.rawPhotoDimensions) }
            describe("proxy", proxy.fileDataRepresentation(), raw: proxy.isRawPhoto)
        }
    }

    func readinessCoordinator(_ coordinator: AVCapturePhotoOutputReadinessCoordinator,
                              captureReadinessDidChange captureReadiness: AVCapturePhotoOutput.CaptureReadiness) {
        let now = ContinuousClock.now
        lock.withLock { transitions.append((captureReadiness == .ready, now)) }
    }
}
