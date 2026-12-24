import AVFoundation

/// Every camera on the phone, back lenses widest first, then the front ones.
enum TestLenses {
    static var all: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .unspecified).devices
            .sorted { ($0.position == .back ? 0 : 1, $0.activeFormat.videoFieldOfView * -1) < ($1.position == .back ? 0 : 1, $1.activeFormat.videoFieldOfView * -1) }
    }

    /// The main lens if it shoots 48 MP. Experiments that compare settings need only one lens.
    static var mainLarge: [AVCaptureDevice] {
        large.filter { $0.position == .back && $0.deviceType == .builtInWideAngleCamera }
    }

    /// Lenses with a photo size over 40 MP in any format.
    static var large: [AVCaptureDevice] {
        all.filter { d in d.formats.contains { $0.supportedMaxPhotoDimensions.contains { Int($0.width) * Int($0.height) > 40_000_000 } } }
    }
}
