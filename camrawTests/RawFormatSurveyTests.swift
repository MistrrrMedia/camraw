import AVFoundation
import XCTest

/// Phone only. For every lens: the RAW types under the `.photo` preset, then every format chosen by hand and the
/// Bayer and ProRAW types the photo output offers with it. Asserts nothing; read the attachment.
final class RawFormatSurveyTests: XCTestCase {
    func testSurveyMainLensFormats() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw XCTSkip("Needs camera access.")
        }
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .unspecified).devices
        var lines = ["Session running while surveyed. Formats with no RAW of either kind are counted, not listed.",
                     "lens | format | fps | max photo | bayer | proRAW"]
        for device in devices {
            let session = AVCaptureSession()
            let output = AVCapturePhotoOutput()
            session.beginConfiguration()
            session.sessionPreset = .photo
            session.addInput(try AVCaptureDeviceInput(device: device))
            session.addOutput(output)
            session.commitConfiguration()
            session.startRunning()
            output.isAppleProRAWEnabled = false
            let presetBayer = output.availableRawPhotoPixelFormatTypes.filter { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
            let presetAll = output.availableRawPhotoPixelFormatTypes
            lines.append("\(device.localizedName) with .photo preset, ProRAW off: bayer \(presetBayer.map(fourCC)), all raw \(presetAll.map(fourCC)), ProRAW supported \(output.isAppleProRAWSupported)")
            var none = 0
            for format in device.formats {
                try device.lockForConfiguration()
                device.activeFormat = format
                device.unlockForConfiguration()

                session.beginConfiguration()
                output.isAppleProRAWEnabled = false
                session.commitConfiguration()
                let bayer = output.availableRawPhotoPixelFormatTypes.filter { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }

                var proRAW: [OSType] = []
                if output.isAppleProRAWSupported {
                    session.beginConfiguration()
                    output.isAppleProRAWEnabled = true
                    session.commitConfiguration()
                    proRAW = output.availableRawPhotoPixelFormatTypes.filter { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
                }

                let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                let sub = CMFormatDescriptionGetMediaSubType(format.formatDescription)
                let fps = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
                let photo = format.supportedMaxPhotoDimensions.max { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }
                if bayer.isEmpty && proRAW.isEmpty { none += 1; continue }
                lines.append("\(device.localizedName) | \(d.width)x\(d.height) \(fourCC(sub)) | \(Int(fps)) | \(photo.map { "\($0.width)x\($0.height)" } ?? "-") | \(bayer.map(fourCC)) | \(proRAW.map(fourCC))")
            }
            lines.append("\(device.localizedName): \(none) of \(device.formats.count) formats offer no RAW")
            session.stopRunning()
        }
        let text = lines.joined(separator: "\n")
        print(text)
        let a = XCTAttachment(string: text)
        a.name = "raw-format-survey"
        a.lifetime = .keepAlways
        add(a)
        #endif
    }
}

private func fourCC(_ code: OSType) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
    return String(decoding: bytes, as: UTF8.self)
}
