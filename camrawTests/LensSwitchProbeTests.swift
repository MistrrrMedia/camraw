import AVFoundation
import XCTest
@testable import camraw

/// How fast can a lens change be, and what does each way cost? On a phone; saves nothing.
final class LensSwitchProbeTests: XCTestCase {
    private final class Frames: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var times: [(taken: Double, came: Double)] = []
        func captureOutput(_ output: AVCaptureOutput, didOutput b: CMSampleBuffer, from connection: AVCaptureConnection) {
            let taken = CMSampleBufferGetPresentationTimeStamp(b).seconds
            lock.withLock { times.append((taken, CACurrentMediaTime())) }
        }
        func first(after t: Double) -> Double? { lock.withLock { times.first { $0.taken > t }?.came } }
        func clear() { lock.withLock { times = [] } }
    }

    private struct Variant { var name: String; var photo = true; var deferred = false; var lag = true; var keepInputs = false }

    func testSwitchTimes() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard #available(iOS 26.0, *) else { throw XCTSkip("Needs iOS 26.") }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        let types: [AVCaptureDevice.DeviceType] = [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera]
        let lenses = types.compactMap { AVCaptureDevice.default($0, for: .video, position: .back) }
        let variants = [Variant(name: "as now"), Variant(name: "photo output deferred", deferred: true),
                        Variant(name: "no ZSL or responsive", lag: false), Variant(name: "inputs kept", keepInputs: true),
                        Variant(name: "inputs kept, deferred", deferred: true, keepInputs: true),
                        Variant(name: "preview only", photo: false, keepInputs: true)]
        for v in variants {
            let session = AVCaptureSession(), photo = AVCapturePhotoOutput(), video = AVCaptureVideoDataOutput(), frames = Frames()
            let kept = v.keepInputs ? try lenses.map { try AVCaptureDeviceInput(device: $0) } : []
            session.beginConfiguration()
            session.sessionPreset = .photo
            var input = v.keepInputs ? kept[1] : try AVCaptureDeviceInput(device: lenses[1])
            session.addInput(input)
            if v.photo { session.addOutput(photo) }
            video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            video.setSampleBufferDelegate(frames, queue: DispatchQueue(label: "probe.video", qos: .userInteractive))
            session.addOutput(video)
            func setUp(_ d: AVCaptureDevice) {
                guard v.photo else { return }
                if let m = d.activeFormat.supportedMaxPhotoDimensions.max(by: { $0.width < $1.width }) { photo.maxPhotoDimensions = m }
                photo.maxPhotoQualityPrioritization = .quality
                if v.lag, photo.isZeroShutterLagSupported { photo.isZeroShutterLagEnabled = true }
                if v.lag, photo.isResponsiveCaptureSupported { photo.isResponsiveCaptureEnabled = true }
                if !v.lag { photo.isResponsiveCaptureEnabled = false; photo.isZeroShutterLagEnabled = false }
                if v.deferred, photo.isDeferredStartSupported { photo.isDeferredStartEnabled = true }
            }
            setUp(lenses[1])
            session.commitConfiguration()
            session.startRunning()
            try await Task.sleep(for: .milliseconds(700))
            var calls: [Double] = [], firsts: [Double] = []
            for i in [2, 0, 1, 0, 2, 1] {
                frames.clear()
                let began = CACurrentMediaTime()
                session.beginConfiguration()
                session.removeInput(input)
                input = v.keepInputs ? kept[i] : try AVCaptureDeviceInput(device: lenses[i])
                session.addInput(input)
                setUp(lenses[i])
                video.connection(with: .video)?.videoRotationAngle = 90
                let commit = CACurrentMediaTime()
                session.commitConfiguration()
                calls.append((CACurrentMediaTime() - began) * 1000)
                var first: Double?
                while first == nil, CACurrentMediaTime() - began < 2 {
                    first = frames.first(after: commit + 0.05)
                    try await Task.sleep(for: .milliseconds(2))
                }
                firsts.append(((first ?? .nan) - began) * 1000)
                try await Task.sleep(for: .milliseconds(400))
            }
            let raw = v.photo ? photo.availableRawPhotoPixelFormatTypes.count : 0
            print("PROBE \(v.name): first frame \(firsts.map { "\(Int($0.isNaN ? -1 : $0))" }) call \(calls.map { Int($0) }) raw \(raw) deferred \(v.photo && photo.isDeferredStartEnabled)")
            session.stopRunning()
        }
        #endif
    }

    /// Cameras that keep every lens running: do they still give RAW, and how fast do they change lens?
    func testAllLensesRunning() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        func raw(_ o: AVCapturePhotoOutput) -> String {
            o.isAppleProRAWEnabled = false
            let bayer = o.availableRawPhotoPixelFormatTypes.count, pro = o.isAppleProRAWSupported
            return "bayer \(bayer) proRAW \(pro)"
        }
        if let d = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back) {
            let session = AVCaptureSession(), photo = AVCapturePhotoOutput()
            session.beginConfiguration()
            session.sessionPreset = .photo
            session.addInput(try AVCaptureDeviceInput(device: d))
            session.addOutput(photo)
            session.commitConfiguration()
            session.startRunning()
            try await Task.sleep(for: .milliseconds(700))
            print("PROBE triple: \(raw(photo)) switch-overs \(d.virtualDeviceSwitchOverVideoZoomFactors)")
            for z in [2.0, 8.0, 1.0, 8.0] {
                let began = CACurrentMediaTime(), before = d.activePrimaryConstituent?.deviceType
                try d.lockForConfiguration()
                d.videoZoomFactor = z
                d.unlockForConfiguration()
                while d.activePrimaryConstituent?.deviceType == before, CACurrentMediaTime() - began < 1.5 { try await Task.sleep(for: .milliseconds(2)) }
                print("PROBE triple zoom \(z): \(d.activePrimaryConstituent?.deviceType.rawValue ?? "nil") after \(Int((CACurrentMediaTime() - began) * 1000)) ms, \(raw(photo))")
                try await Task.sleep(for: .milliseconds(500))
            }
            session.stopRunning()
        }
        guard AVCaptureMultiCamSession.isMultiCamSupported else { print("PROBE multi-cam unsupported"); return }
        let types: [AVCaptureDevice.DeviceType] = [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera]
        let lenses = types.compactMap { AVCaptureDevice.default($0, for: .video, position: .back) }
        for d in lenses {
            let session = AVCaptureMultiCamSession(), photo = AVCapturePhotoOutput()
            session.addInput(try AVCaptureDeviceInput(device: d))
            session.addOutput(photo)
            var best = "none with RAW"
            let formats = d.formats.filter(\.isMultiCamSupported)
            for f in formats {
                session.beginConfiguration()
                try d.lockForConfiguration(); d.activeFormat = f; d.unlockForConfiguration()
                session.commitConfiguration()
                photo.isAppleProRAWEnabled = false
                if !photo.availableRawPhotoPixelFormatTypes.isEmpty || photo.isAppleProRAWSupported {
                    let v = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                    best = "\(v.width)x\(v.height) \(raw(photo)) photo \(f.supportedMaxPhotoDimensions.map { "\($0.width)x\($0.height)" })"
                    break
                }
            }
            print("PROBE multi-cam \(d.localizedName): \(formats.count) formats, RAW: \(best)")
        }
        #endif
    }
}
