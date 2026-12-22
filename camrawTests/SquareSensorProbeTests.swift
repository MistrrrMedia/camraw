@preconcurrency import AVFoundation
import ImageIO
import Photos
import UIKit
import XCTest

/// Phone only. Research probe for the selfie aspect and lens correction specs, front ultra wide (square sensor) only:
/// 1. what crop and opcode tags Apple's Bayer DNG already carries,
/// 2. whether `replacementMetadata(for:)` can write DefaultCropOrigin/Size into the DNG,
/// 3. whether camera calibration data (lens distortion table) arrives with a Bayer RAW shot, with depth on.
/// Records findings; asserts only that photos arrive. Saves nothing.
final class SquareSensorProbeTests: XCTestCase {
    func testFrontUltraWideProbe() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        guard let device = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInUltraWideCamera], mediaType: .video,
                                                            position: .front).devices.first
        else { throw XCTSkip("No front ultra wide.") }
        var lines: [String] = ["device \(device.localizedName)"]
        func log(_ s: String) { lines.append(s); print("PROBE " + s) }
        defer {
            let a = XCTAttachment(string: lines.joined(separator: "\n"))
            a.name = "square-sensor-probe"
            a.lifetime = .keepAlways
            add(a)
        }

        let session = AVCaptureSession()
        session.beginConfiguration()
        session.sessionPreset = .photo
        let input = try AVCaptureDeviceInput(device: device)
        session.addInput(input)
        let output = AVCapturePhotoOutput()
        session.addOutput(output)
        session.commitConfiguration()
        session.startRunning()
        defer { session.stopRunning() }
        try await Task.sleep(for: .seconds(1))

        guard let bayer = output.availableRawPhotoPixelFormatTypes.first(where: { !AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) })
        else { log("no Bayer RAW format"); return }
        log("active format max dims \(device.activeFormat.supportedMaxPhotoDimensions.map { "\($0.width)x\($0.height)" })")

        // 1 + 2: plain Bayer shot, then the same photo repackaged with a 3:4 default crop.
        let (photo, error) = await shoot(output, AVCapturePhotoSettings(rawPixelFormatType: bayer))
        XCTAssertNotNil(photo, "Bayer shot: \(String(describing: error))")
        guard let photo else { return }
        log("metadata keys \(photo.metadata.keys.sorted())")
        let plain = photo.fileDataRepresentation()
        log("plain DNG \(plain?.count ?? 0) bytes")
        if let plain { TIFFScan.lines(plain).forEach { log("plain " + $0) } }

        let w = Int(photo.resolvedSettings.rawPhotoDimensions.width), h = Int(photo.resolvedSettings.rawPhotoDimensions.height)
        let crop: [String: Any] = ["DefaultCropOrigin": [w / 8, 0], "DefaultCropSize": [w * 3 / 4, h]]
        log("raw dims \(w)x\(h), asking crop \(crop)")
        let customized = photo.fileDataRepresentation(with: CropCustomizer(crop: crop))
        log("customized DNG \(customized?.count ?? 0) bytes")
        if let customized {
            TIFFScan.lines(customized).forEach { log("custom " + $0) }
            if let src = CGImageSourceCreateWithData(customized as CFData, nil) {
                let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any]
                log("custom readable by ImageIO: images \(CGImageSourceGetCount(src)), DNG dict \(String(describing: props?[kCGImagePropertyDNGDictionary as String]))")
            } else { log("custom NOT readable by ImageIO") }
        }

        // 3: calibration data. Depth first, since calibration delivery generally needs it.
        log("depth supported \(output.isDepthDataDeliverySupported)")
        if output.isDepthDataDeliverySupported { output.isDepthDataDeliveryEnabled = true }
        log("calibration supported \(output.isCameraCalibrationDataDeliverySupported)")
        let settings = AVCapturePhotoSettings(rawPixelFormatType: bayer)
        settings.isDepthDataDeliveryEnabled = output.isDepthDataDeliveryEnabled
        if output.isCameraCalibrationDataDeliverySupported { settings.isCameraCalibrationDataDeliveryEnabled = true }
        let (p2, e2) = await shoot(output, settings)
        log("depth shot error \(String(describing: e2))")
        let cal = p2?.cameraCalibrationData ?? p2?.depthData?.cameraCalibrationData
        log("depth data \(p2?.depthData != nil), calibration \(cal != nil), distortion table \(cal?.lensDistortionLookupTable?.count ?? 0) bytes, center \(cal.map { "\($0.lensDistortionCenter)" } ?? "nil"), reference \(cal.map { "\($0.intrinsicMatrixReferenceDimensions)" } ?? "nil")")
        #endif
    }

    /// Does RAW follow the device's dynamic aspect ratio (3:4, 4:3, 1:1)? For every format that supports it, sets each
    /// ratio and takes a Bayer and a ProRAW shot. Saves nothing.
    func testFrontDynamicAspectRatio() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard #available(iOS 26.0, *) else { throw XCTSkip("Needs iOS 26.") }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        guard let device = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInUltraWideCamera], mediaType: .video,
                                                            position: .front).devices.first
        else { throw XCTSkip("No front ultra wide.") }
        let session = AVCaptureSession()
        session.beginConfiguration()
        session.sessionPreset = .photo
        session.addInput(try AVCaptureDeviceInput(device: device))
        let output = AVCapturePhotoOutput()
        session.addOutput(output)
        let video = AVCaptureVideoDataOutput()
        let sizes = FrameSizes()
        video.setSampleBufferDelegate(sizes, queue: DispatchQueue(label: "probe.video"))
        session.addOutput(video)
        session.commitConfiguration()
        session.startRunning()
        defer { session.stopRunning() }
        try await Task.sleep(for: .seconds(1))

        let preset = device.activeFormat
        print("PROBE preset format \(CMVideoFormatDescriptionGetDimensions(preset.formatDescription)) ratios \(preset.supportedDynamicAspectRatios.map(\.rawValue)) now \(device.dynamicAspectRatio?.rawValue ?? "nil") preview \(sizes.last)")
        for ratio in preset.supportedDynamicAspectRatios {
            let began = ContinuousClock.now
            try device.lockForConfiguration()
            let (_, error) = await withCheckedContinuation { c in
                device.setDynamicAspectRatio(ratio) { c.resume(returning: ($0, $1)) }
            }
            device.unlockForConfiguration()
            print("PROBE set \(ratio.rawValue) took \(ContinuousClock.now - began) error \(String(describing: error)) fov \(preset.videoFieldOfView(for: ratio, geometricDistortionCorrected: false))")
            try await Task.sleep(for: .milliseconds(500))
            print("PROBE \(ratio.rawValue) preview frame \(sizes.last) max dims \(device.activeFormat.supportedMaxPhotoDimensions.map { "\($0.width)x\($0.height)" })")
            for pro in [false, true] {
                output.isAppleProRAWEnabled = pro && output.isAppleProRAWSupported
                if let d = device.activeFormat.supportedMaxPhotoDimensions.max(by: { $0.width < $1.width }) { output.maxPhotoDimensions = d }
                guard let type = output.availableRawPhotoPixelFormatTypes.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) == pro })
                else { print("PROBE \(ratio.rawValue) \(pro ? "ProRAW" : "Bayer") no format"); continue }
                let settings = AVCapturePhotoSettings(rawPixelFormatType: type)
                if pro { settings.maxPhotoDimensions = output.maxPhotoDimensions }
                let (photo, shotError) = await shoot(output, settings)
                let r = photo?.resolvedSettings.rawPhotoDimensions
                print("PROBE \(ratio.rawValue) \(pro ? "ProRAW" : "Bayer") \(r.map { "\($0.width)x\($0.height)" } ?? "nil") orientation \(String(describing: photo?.metadata[kCGImagePropertyOrientation as String])) error \(String(describing: shotError))")
                if let data = photo?.fileDataRepresentation() { TIFFScan.lines(data).forEach { print("PROBE \(ratio.rawValue) tags " + $0) } }
            }
            print("PROBE after shots ratio \(device.dynamicAspectRatio?.rawValue ?? "nil")")
        }
        #endif
    }

    /// Is there a full 1:1 photo? Tries every format that lists 1:1, with RAW and processed shots, and the processed
    /// size of the preset's own format. Saves nothing.
    func testFrontSquareFormats() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard #available(iOS 26.0, *) else { throw XCTSkip("Needs iOS 26.") }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        guard let device = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInUltraWideCamera], mediaType: .video,
                                                            position: .front).devices.first
        else { throw XCTSkip("No front ultra wide.") }
        let session = AVCaptureSession()
        session.beginConfiguration()
        session.sessionPreset = .photo
        session.addInput(try AVCaptureDeviceInput(device: device))
        let output = AVCapturePhotoOutput()
        session.addOutput(output)
        session.commitConfiguration()
        session.startRunning()
        defer { session.stopRunning() }
        try await Task.sleep(for: .seconds(1))

        func report(_ name: String) async {
            guard let d = device.activeFormat.supportedMaxPhotoDimensions.max(by: { $0.width < $1.width }) else { return }
            output.isAppleProRAWEnabled = false
            output.maxPhotoDimensions = d
            let bayer = output.availableRawPhotoPixelFormatTypes
            let proOK = output.isAppleProRAWSupported
            output.isAppleProRAWEnabled = proOK
            let pro = output.availableRawPhotoPixelFormatTypes.filter { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
            print("PROBE \(name) bayer \(bayer.count) proRAW \(proOK) \(pro.count)")
            if let type = pro.first {
                let settings = AVCapturePhotoSettings(rawPixelFormatType: type)
                settings.maxPhotoDimensions = d
                let (photo, error) = await shoot(output, settings)
                print("PROBE \(name) ProRAW \(photo.map { "\($0.resolvedSettings.rawPhotoDimensions)" } ?? "nil") error \(String(describing: error))")
            }
            output.isAppleProRAWEnabled = false
            if let type = output.availableRawPhotoPixelFormatTypes.first {
                let (photo, error) = await shoot(output, AVCapturePhotoSettings(rawPixelFormatType: type))
                print("PROBE \(name) Bayer \(photo.map { "\($0.resolvedSettings.rawPhotoDimensions)" } ?? "nil") error \(String(describing: error))")
            }
            let settings = AVCapturePhotoSettings()
            settings.maxPhotoDimensions = d
            let (photo, error) = await shoot(output, settings)
            print("PROBE \(name) processed \(photo.map { "\($0.resolvedSettings.photoDimensions)" } ?? "nil") error \(String(describing: error))")
        }

        await report("preset")
        let square = device.formats.filter { $0.supportedDynamicAspectRatios.contains(.ratio1x1) }
        print("PROBE formats \(device.formats.count), with 1:1 \(square.count)")
        var seen = Set<String>()
        for (i, f) in device.formats.enumerated() where f.supportedDynamicAspectRatios.contains(.ratio1x1) {
            let v = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let photos = f.supportedMaxPhotoDimensions.map { "\($0.width)x\($0.height)" }.joined(separator: ",")
            let key = "\(v.width)x\(v.height) photo \(photos) highestQuality \(f.isHighestPhotoQualitySupported)"
            print("PROBE format \(i) \(key) fps \(f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0)")
            // One of each kind is enough to shoot.
            guard seen.insert(key).inserted, seen.count <= 8 else { continue }
            session.beginConfiguration()
            try device.lockForConfiguration()
            device.activeFormat = f
            device.unlockForConfiguration()
            session.commitConfiguration()
            try device.lockForConfiguration()
            let (_, error) = await withCheckedContinuation { c in
                device.setDynamicAspectRatio(.ratio1x1) { c.resume(returning: ($0, $1)) }
            }
            device.unlockForConfiguration()
            if let error { print("PROBE format \(i) set 1:1 error \(error)") }
            try await Task.sleep(for: .milliseconds(400))
            await report("format \(i) \(device.dynamicAspectRatio?.rawValue ?? "nil")")
        }
        #endif
    }

    /// ProRAW sizes on the front ultra wide: does ProRAW deliver the full square?
    func testFrontUltraWideProRAWSize() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        guard let device = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInUltraWideCamera], mediaType: .video,
                                                            position: .front).devices.first
        else { throw XCTSkip("No front ultra wide.") }
        let session = AVCaptureSession()
        session.beginConfiguration()
        session.sessionPreset = .photo
        session.addInput(try AVCaptureDeviceInput(device: device))
        let output = AVCapturePhotoOutput()
        session.addOutput(output)
        session.commitConfiguration()
        print("PROBE proRAW supported \(output.isAppleProRAWSupported)")
        guard output.isAppleProRAWSupported else { return }
        output.isAppleProRAWEnabled = true
        session.startRunning()
        defer { session.stopRunning() }
        try await Task.sleep(for: .seconds(1))
        guard let pro = output.availableRawPhotoPixelFormatTypes.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) })
        else { print("PROBE no ProRAW format after enabling"); return }
        let dims = device.activeFormat.supportedMaxPhotoDimensions
        print("PROBE format dims \(dims.map { "\($0.width)x\($0.height)" })")
        for d in dims {
            output.maxPhotoDimensions = d
            let settings = AVCapturePhotoSettings(rawPixelFormatType: pro)
            settings.maxPhotoDimensions = d
            let (photo, error) = await shoot(output, settings)
            let r = photo?.resolvedSettings.rawPhotoDimensions
            var tags: [String] = []
            if let data = photo?.fileDataRepresentation() { tags = TIFFScan.lines(data) }
            print("PROBE ProRAW asked \(d.width)x\(d.height) got \(r.map { "\($0.width)x\($0.height)" } ?? "nil") error \(String(describing: error)) bytes \(photo?.fileDataRepresentation()?.count ?? 0)")
            tags.forEach { print("PROBE ProRAW tags " + $0) }
        }
        #endif
    }

    /// Saves two test photos (a square original with a 3:4 crop as a Photos edit) two ways, to see whether Photos keeps
    /// the original so Revert restores the square. Asks for add-only access; if not granted within 2 minutes, skips.
    func testPhotosOriginalPlusEdit() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        if PHPhotoLibrary.authorizationStatus(for: .addOnly) == .notDetermined {
            Task { @MainActor in _ = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
            for _ in 0..<120 where PHPhotoLibrary.authorizationStatus(for: .addOnly) == .notDetermined {
                try await Task.sleep(for: .seconds(1))
            }
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        print("PROBE photos add-only status \(status.rawValue) (3 authorized, 4 limited)")
        guard status == .authorized || status == .limited else { throw XCTSkip("Photos access not granted.") }

        func jpeg(_ size: CGSize, label: String) -> Data {
            UIGraphicsImageRenderer(size: size, format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).jpegData(withCompressionQuality: 0.9) { ctx in
                UIColor.systemTeal.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
                UIColor.systemOrange.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: size.width / 8, height: size.height))
                ctx.fill(CGRect(x: size.width * 7 / 8, y: 0, width: size.width / 8, height: size.height))
                (label as NSString).draw(at: CGPoint(x: size.width / 4, y: size.height / 2),
                                         withAttributes: [.font: UIFont.boldSystemFont(ofSize: 60), .foregroundColor: UIColor.black])
            }
        }
        let tmp = FileManager.default.temporaryDirectory
        let original = tmp.appendingPathComponent("probe-original.jpg")
        try jpeg(CGSize(width: 1200, height: 1200), label: "SQUARE ORIGINAL").write(to: original)
        let cropped = jpeg(CGSize(width: 900, height: 1200), label: "3:4 EDIT")
        let croppedURL = tmp.appendingPathComponent("probe-cropped.jpg")
        try cropped.write(to: croppedURL)
        let adjustment = PHAdjustmentData(formatIdentifier: "local.somecamera.crop", formatVersion: "1", data: Data("3:4".utf8))

        // A: original resource + contentEditingOutput from the placeholder.
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, fileURL: original, options: nil)
                guard let placeholder = request.placeholderForCreatedAsset else { return }
                let out = PHContentEditingOutput(placeholderForCreatedAsset: placeholder)
                out.adjustmentData = adjustment
                try? cropped.write(to: out.renderedContentURL)
                request.contentEditingOutput = out
            }
            print("PROBE photos A (contentEditingOutput) saved")
        } catch { print("PROBE photos A (contentEditingOutput) failed \(error)") }

        // B: original + fullSizePhoto + adjustmentData resources.
        do {
            let plist = try PropertyListSerialization.data(fromPropertyList: [
                "adjustmentFormatIdentifier": adjustment.formatIdentifier,
                "adjustmentFormatVersion": adjustment.formatVersion,
                "adjustmentData": adjustment.data,
            ], format: .xml, options: 0)
            let plistURL = tmp.appendingPathComponent("probe-adjustment.plist")
            try plist.write(to: plistURL)
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, fileURL: original, options: nil)
                request.addResource(with: .fullSizePhoto, fileURL: croppedURL, options: nil)
                request.addResource(with: .adjustmentData, fileURL: plistURL, options: nil)
            }
            print("PROBE photos B (resources) saved")
        } catch { print("PROBE photos B (resources) failed \(error)") }
        #endif
    }

    private func shoot(_ output: AVCapturePhotoOutput, _ settings: AVCapturePhotoSettings) async -> (AVCapturePhoto?, Error?) {
        let grabber = Grabber()
        let photo = await withCheckedContinuation { c in
            grabber.continuation = c
            output.capturePhoto(with: settings, delegate: grabber)
        }
        return (photo, grabber.error)
    }
}

private final class Grabber: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    var continuation: CheckedContinuation<AVCapturePhoto?, Never>?
    var error: Error?
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        self.error = error
        continuation?.resume(returning: photo)
        continuation = nil
    }
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error { self.error = error }
        continuation?.resume(returning: nil)
        continuation = nil
    }
}

private final class FrameSizes: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var size = ""
    var last: String { lock.withLock { size } }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let b = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.withLock { size = "\(CVPixelBufferGetWidth(b))x\(CVPixelBufferGetHeight(b)) at \(connection.videoRotationAngle)°" }
    }
}

private final class CropCustomizer: NSObject, AVCapturePhotoFileDataRepresentationCustomizer {
    let crop: [String: Any]
    init(crop: [String: Any]) { self.crop = crop }
    func replacementMetadata(for photo: AVCapturePhoto) -> [String: Any]? {
        var metadata = photo.metadata
        var dng = metadata[kCGImagePropertyDNGDictionary as String] as? [String: Any] ?? [:]
        dng.merge(crop) { $1 }
        metadata[kCGImagePropertyDNGDictionary as String] = dng
        return metadata
    }
}

/// Minimal TIFF/DNG walker: every IFD (chain and SubIFDs), its size, crop tags and DNG opcode IDs.
private enum TIFFScan {
    static func lines(_ data: Data) -> [String] {
        let b = [UInt8](data)
        guard b.count > 8 else { return ["too short"] }
        let little = b[0] == 0x49
        func u16(_ o: Int) -> Int { o + 2 <= b.count ? (little ? Int(b[o]) | Int(b[o + 1]) << 8 : Int(b[o]) << 8 | Int(b[o + 1])) : 0 }
        func u32(_ o: Int) -> Int {
            guard o + 4 <= b.count else { return 0 }
            return little ? Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24
                : Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3])
        }
        func be32(_ o: Int) -> Int { o + 4 <= b.count ? Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3]) : 0 }
        let sizes = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1, 9: 4, 10: 8, 11: 4, 12: 8]
        func values(_ entry: Int) -> [Double] {
            let type = u16(entry + 2), count = u32(entry + 4), size = sizes[type] ?? 1
            let base = size * count <= 4 ? entry + 8 : u32(entry + 8)
            return (0..<min(count, 4)).map { i in
                switch type {
                case 3: Double(u16(base + 2 * i))
                case 4, 9: Double(u32(base + 4 * i))
                case 5, 10: { let d = u32(base + 8 * i + 4); return d == 0 ? 0 : Double(u32(base + 8 * i)) / Double(d) }()
                default: -1
                }
            }
        }
        func opcodes(_ entry: Int) -> [Int] {
            let o = u32(entry + 8), n = be32(o)
            var ids: [Int] = [], p = o + 4
            for _ in 0..<min(n, 32) { ids.append(be32(p)); p += 16 + be32(p + 12) }
            return ids
        }
        var out: [String] = [], seen = Set<Int>()
        func walk(_ start: Int, _ name: String) {
            var ifd = start, index = 0
            while ifd > 0, ifd + 2 < b.count, !seen.contains(ifd), index < 8 {
                seen.insert(ifd)
                let n = u16(ifd)
                var desc: [String] = [], subs: [Int] = []
                for k in 0..<min(n, 400) {
                    let e = ifd + 2 + 12 * k, tag = u16(e)
                    switch tag {
                    case 254: desc.append("subfile \(Int(values(e).first ?? -1))")
                    case 256: desc.append("w \(Int(values(e).first ?? 0))")
                    case 257: desc.append("h \(Int(values(e).first ?? 0))")
                    case 330:
                        let count = u32(e + 4)
                        subs = count == 1 ? [u32(e + 8)] : (0..<min(count, 8)).map { u32(u32(e + 8) + 4 * $0) }
                    case 50719: desc.append("DefaultCropOrigin \(values(e))")
                    case 50720: desc.append("DefaultCropSize \(values(e))")
                    case 51008: desc.append("OpcodeList1 \(opcodes(e))")
                    case 51009: desc.append("OpcodeList2 \(opcodes(e))")
                    case 51022: desc.append("OpcodeList3 \(opcodes(e))")
                    default: break
                    }
                }
                out.append("\(name)\(index): " + desc.joined(separator: ", "))
                for (i, s) in subs.enumerated() { walk(s, "\(name)\(index).sub\(i)/") }
                ifd = u32(ifd + 2 + 12 * n)
                index += 1
            }
        }
        walk(u32(4), "IFD")
        return out
    }
}
