import AVFoundation
import SwiftUI

/// What the user turned off. Empty while iOS has not asked yet.
struct NoAccess: OptionSet, Sendable {
    let rawValue: Int
    static let camera = NoAccess(rawValue: 1)
    static let photos = NoAccess(rawValue: 2)

    var title: String {
        if self == [.camera, .photos] { return "No access to Camera or Photos" }
        return contains(.camera) ? "No access to Camera" : "No access to Photos"
    }
    var action: String { self == [.camera, .photos] ? "Allow them in Settings" : "Allow it in Settings" }
}

/// Camera access as the screen needs it; the tests have their own.
struct CameraAccess: Sendable {
    var isOff: @Sendable () -> Bool
    /// Asks the first time only.
    var ask: @Sendable () async -> Void

    static let system = CameraAccess(
        isOff: { [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .video)) },
        ask: { _ = await AVCaptureDevice.requestAccess(for: .video) })
}

/// Takes the camera screen's place while something is off (camera-device › Permission handling).
struct NoAccessScreen: View {
    let missing: NoAccess
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        } label: {
            VStack(spacing: 8) {
                Text(missing.title).font(.system(size: 17, weight: .semibold))
                Text(missing.action).font(.system(size: 15)).foregroundStyle(Palette.secondaryText)
            }
            .multilineTextAlignment(.center)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.background)
    }
}
