import AVFoundation
import XCTest
@testable import camraw

/// Does changing what the photo output delivers stall the preview? On a phone; saves nothing.
final class ModeSwitchProbeTests: XCTestCase {
    private final class Frames: FrameSink, @unchecked Sendable {
        private let lock = NSLock()
        private var times: [Double] = []
        func consume(_ pixelBuffer: CVPixelBuffer, mirrored: Bool, lensID: String?) { lock.withLock { times.append(CACurrentMediaTime()) } }
        func longestGap(since t: Double) -> Double {
            let all = lock.withLock { times.filter { $0 > t - 0.05 } }
            // The wait still running at the end counts too.
            return zip(all, all.dropFirst() + [CACurrentMediaTime()]).map { $1 - $0 }.max() ?? 9.999
        }
        func count(since t: Double) -> Int { lock.withLock { times.count { $0 > t } } }
    }

    func testPreviewDuringModeChange() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        let service = CaptureService(), frames = Frames()
        await service.setFrameSink(frames)
        let table = await service.start()
        for lens in table.lenses {
            try await service.select(lensID: lens.id)
            try await Task.sleep(for: .milliseconds(900))
            var line: [String] = []
            for kind in [CaptureKind.proRAW, .bayer, .processed, .proRAW, .bayer] where lens.supports(kind) {
                let began = CACurrentMediaTime()
                try await service.prepare(kind, maxDimensions: nil)
                let call = (CACurrentMediaTime() - began) * 1000
                try await Task.sleep(for: .milliseconds(1000))
                line.append("\(kind) call \(Int(call)) gap \(Int(frames.longestGap(since: began) * 1000)) frames \(frames.count(since: began))")
            }
            print("MODE \(lens.name): " + line.joined(separator: " | "))
        }
        await service.stop()
        #endif
    }

    /// Can Bayer RAW and ProRAW both be ready at once, in one output or two?
    func testBothRAWKindsAtOnce() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        func kinds(_ o: AVCapturePhotoOutput) -> String {
            o.availableRawPhotoPixelFormatTypes.map { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) ? "bayer" : "proRAW" }.joined(separator: "+")
        }
        for d in TestLenses.all {
            let session = AVCaptureSession(), a = AVCapturePhotoOutput(), b = AVCapturePhotoOutput()
            session.beginConfiguration()
            session.sessionPreset = .photo
            session.addInput(try AVCaptureDeviceInput(device: d))
            session.addOutput(a)
            a.isAppleProRAWEnabled = a.isAppleProRAWSupported
            let second = session.canAddOutput(b)
            if second { session.addOutput(b) }
            session.commitConfiguration()
            session.startRunning()
            try await Task.sleep(for: .milliseconds(300))
            print("BOTH \(d.localizedName): one output [\(kinds(a))], second allowed \(second) [\(second ? kinds(b) : "")]")
            session.stopRunning()
        }
        #endif
    }

    private final class Counter: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func captureOutput(_ o: AVCaptureOutput, didOutput b: CMSampleBuffer, from c: AVCaptureConnection) { lock.withLock { n += 1 } }
        func take() -> Int { lock.withLock { defer { n = 0 }; return n } }
    }

    /// Preview rate with ProRAW left on against off, alternating in the same light.
    func testPreviewRateWithProRAWOn() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        for d in TestLenses.all where d.position == .back {
            let session = AVCaptureSession(), photo = AVCapturePhotoOutput(), video = AVCaptureVideoDataOutput(), counter = Counter()
            session.beginConfiguration()
            session.sessionPreset = .photo
            session.addInput(try AVCaptureDeviceInput(device: d))
            session.addOutput(photo)
            photo.maxPhotoQualityPrioritization = .quality
            if let m = d.activeFormat.supportedMaxPhotoDimensions.max(by: { $0.width < $1.width }) { photo.maxPhotoDimensions = m }
            video.setSampleBufferDelegate(counter, queue: DispatchQueue(label: "probe.rate"))
            session.addOutput(video)
            session.commitConfiguration()
            session.startRunning()
            var line: [String] = []
            for on in [false, true, false, true] {
                photo.isAppleProRAWEnabled = on
                try await Task.sleep(for: .milliseconds(1500))
                _ = counter.take()
                try await Task.sleep(for: .milliseconds(1500))
                line.append("\(on ? "on" : "off") \(Int(Double(counter.take()) / 1.5)) fps, exposure \(Int(d.exposureDuration.seconds * 1000)) ms, ISO \(Int(d.iso))")
            }
            print("RATE \(d.localizedName): " + line.joined(separator: " | "))
            session.stopRunning()
        }
        #endif
    }

    private final class Photos: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var came: [Int64: Double] = [:]
        func photoOutput(_ o: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
            let bayer = photo.pixelBuffer.map { AVCapturePhotoOutput.isBayerRAWPixelFormat(CVPixelBufferGetPixelFormatType($0)) } ?? false
            lock.withLock { came[photo.resolvedSettings.uniqueID] = bayer ? CACurrentMediaTime() : -1 }
        }
        func time(_ id: Int64) -> Double? { lock.withLock { came[id] } }
    }

    /// Eight quick Bayer shots with ProRAW left on against off, alternating in the same light.
    func testQuickBayerWithProRAWOn() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        let d = try XCTUnwrap(AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back))
        let session = AVCaptureSession(), photo = AVCapturePhotoOutput(), photos = Photos()
        session.beginConfiguration()
        session.sessionPreset = .photo
        session.addInput(try AVCaptureDeviceInput(device: d))
        session.addOutput(photo)
        photo.maxPhotoQualityPrioritization = .quality
        if let m = d.activeFormat.supportedMaxPhotoDimensions.max(by: { $0.width < $1.width }) { photo.maxPhotoDimensions = m }
        if photo.isZeroShutterLagSupported { photo.isZeroShutterLagEnabled = true }
        if photo.isResponsiveCaptureSupported { photo.isResponsiveCaptureEnabled = true }
        session.commitConfiguration()
        session.startRunning()
        for on in [false, true, false, true, false, true] {
            photo.isAppleProRAWEnabled = on
            try await Task.sleep(for: .milliseconds(1500))
            var shots: [(id: Int64, at: Double)] = []
            for _ in 0..<8 {
                let type = try XCTUnwrap(photo.availableRawPhotoPixelFormatTypes.first { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) })
                let settings = AVCapturePhotoSettings(rawPixelFormatType: type)
                shots.append((settings.uniqueID, CACurrentMediaTime()))
                photo.capturePhoto(with: settings, delegate: photos)
                try await Task.sleep(for: .milliseconds(150))
            }
            try await Task.sleep(for: .milliseconds(3500))
            print("QUICK proRAW \(on ? "on" : "off"): " + shots.map { s in photos.time(s.id).map { $0 < 0 ? "not bayer" : "\(Int(($0 - s.at) * 1000))" } ?? "none" }.joined(separator: " ") + ", exposure \(Int(d.exposureDuration.seconds * 1000)) ms")
        }
        session.stopRunning()
        #endif
    }
}
