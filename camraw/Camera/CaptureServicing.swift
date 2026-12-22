@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import os

/// Receives preview frames on the capture's video queue. Never called on the main thread.
protocol FrameSink: AnyObject, Sendable {
    /// `lensID` is the lens the frame came from.
    func consume(_ pixelBuffer: CVPixelBuffer, mirrored: Bool, lensID: String?)
}

struct ShotTiming: Sendable, Identifiable, Equatable {
    let id: Int64
    let kind: CaptureKind
    var pressToReadyMs: Double?
    var pressToPhotoMs: Double?
    var width: Int32 = 0
    var height: Int32 = 0
    /// The photo connection's rotation angle at the shot, and the EXIF orientation the photo carries (1–8).
    var captureAngle: Double?
    var orientation: UInt32?
}

enum CaptureEvent: Sendable {
    case running(Bool)
    /// A reason while interrupted; nil when the interruption ends.
    case interrupted(String?)
    case lensChanged(LensCapabilities)
    case readiness(Bool)
    case shotReady(ShotTiming)
    case photoReceived(ShotTiming)
    case failed(String)
}

enum CaptureError: Error, Equatable {
    case unknownLens(String)
    case unsupported(CaptureKind)
    case notRunning
}

/// The boundary the app and the tests talk to. `CaptureService` drives the real camera;
/// `FakeCaptureService` plays frames and reports a fixture's capabilities, for the simulator and tests.
/// The hidden preview layer the rotation coordinator reads. The service only hands it to the coordinator, which
/// reads the layer's window orientation itself; it never touches the layer, so crossing actors is safe.
struct OrientationLayer: @unchecked Sendable {
    let layer: AVCaptureVideoPreviewLayer
}

protocol CaptureServicing: Sendable {
    /// Single consumer: the camera model in the app, or a test.
    nonisolated var events: AsyncStream<CaptureEvent> { get }
    /// Builds the capability table, starts the session on the main lens and returns the table.
    func start() async -> CameraCapabilities
    func resume() async
    func stop() async
    func select(lensID: String) async throws
    /// The square front sensor's own shape: wide (4:3 held portrait) or tall. Remembered while another lens is in use.
    func setFrontWide(_ wide: Bool) async throws
    /// Readies the photo output for the kind the next shots will use; remembered across lenses, and safe to call before
    /// `start`. `maxDimensions` caps ProRAW and processed photos: each lens uses its largest size within it.
    func prepare(_ kind: CaptureKind, maxDimensions: PhotoDimensions?) async throws
    /// `pressedAt` is taken when the shutter is pressed, so timings include every hop after it.
    func capture(_ kind: CaptureKind, pressedAt: ContinuousClock.Instant) async throws
    /// A shutter press. Never dropped: taken at once if the output is ready, otherwise queued and taken, in order,
    /// as soon as it is. Timings still count from `pressedAt`.
    func press(_ kind: CaptureKind, pressedAt: ContinuousClock.Instant) async throws
    func setFrameSink(_ sink: FrameSink?) async
    /// A hidden preview layer in the app's window. The rotation coordinator reads the interface orientation from it.
    func setOrientationLayer(_ layer: OrientationLayer?) async
}

enum Signposts {
    static let pipeline = OSSignposter(subsystem: "camraw", category: "pipeline")
}

extension Duration {
    var milliseconds: Double {
        let c = components
        return Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15
    }
}
