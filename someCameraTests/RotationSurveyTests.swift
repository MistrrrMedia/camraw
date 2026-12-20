import AVFoundation
import UIKit
import XCTest

/// Phone only. Prints, per lens, the angles `AVCaptureDevice.RotationCoordinator` reports without a preview layer,
/// next to the physical device orientation. Asserts nothing.
final class RotationSurveyTests: XCTestCase {
    @MainActor
    func testCoordinatorAngles() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        try await Task.sleep(for: .milliseconds(500))
        var lines = ["device orientation \(UIDevice.current.orientation.rawValue) (1 portrait, 3 landscape left, 4 landscape right, 5 face up, 6 face down)"]
        // A hidden preview layer in the app's window, so the coordinator knows the interface orientation.
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        let layer = AVCaptureVideoPreviewLayer(sessionWithNoConnection: AVCaptureSession())
        layer.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        layer.isHidden = true
        window?.layer.addSublayer(layer)
        lines.append("window \(window != nil), interface \(window?.windowScene?.effectiveGeometry.interfaceOrientation.rawValue ?? -1)")
        for device in TestLenses.all {
            let c = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
            let l = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
            try await Task.sleep(for: .milliseconds(300))
            lines.append("\(device.localizedName) | preview \(c.videoRotationAngleForHorizonLevelPreview) | capture \(c.videoRotationAngleForHorizonLevelCapture) | with layer: preview \(l.videoRotationAngleForHorizonLevelPreview) capture \(l.videoRotationAngleForHorizonLevelCapture)")
        }
        layer.removeFromSuperlayer()
        let text = lines.joined(separator: "\n")
        print(text)
        let a = XCTAttachment(string: text)
        a.name = "rotation-survey"
        a.lifetime = .keepAlways
        add(a)
        #endif
    }
}
