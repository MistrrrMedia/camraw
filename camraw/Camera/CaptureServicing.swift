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
    /// What the photo's EXIF says it was taken with.
    var iso: Double?
    var exposureSeconds: Double?
    var aperture: Double?
    var flashFired: Bool?
}

enum CaptureEvent: Sendable {
    case running(Bool)
    /// A reason while interrupted; nil when the interruption ends.
    case interrupted(String?)
    case lensChanged(LensCapabilities)
    case readiness(Bool)
    /// The scene changed, so a tapped point was dropped.
    case pointReset
    /// The camera is exposing a photo now.
    case captured
    case shotReady(ShotTiming)
    case photoReceived(ShotTiming)
    /// The photo is on disk; only sent with a job store.
    case stored(Job)
    case failed(String)
}

enum CaptureError: Error, Equatable {
    case unknownLens(String)
    case unsupported(CaptureKind)
    case notRunning
}

/// The hidden preview layer the rotation coordinator reads. The service only hands it to the coordinator, which
/// reads the layer's window orientation itself; it never touches the layer, so crossing actors is safe.
struct OrientationLayer: @unchecked Sendable {
    let layer: AVCaptureVideoPreviewLayer
}

/// The boundary the app and the tests talk to. `CaptureService` drives the real camera;
/// `FakeCaptureService` plays frames and reports a fixture's capabilities, for the simulator and tests.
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
    /// Checks the lens has the kind the next shots will use, and sets that kind's size; remembered across lenses, and safe
    /// to call before `start`.
    /// - Parameter maxDimensions: Caps ProRAW and processed photos: each lens uses its largest size within it.
    /// - Throws: `CaptureError.unsupported` if the lens can't take this kind.
    func prepare(_ kind: CaptureKind, maxDimensions: PhotoDimensions?) async throws
    /// Takes a photo at once, without waiting for the output to be ready. Only the tests use it directly.
    /// - Parameter pressedAt: When the shutter was pressed, so timings include every hop after it.
    func capture(_ kind: CaptureKind, pressedAt: ContinuousClock.Instant) async throws
    /// A shutter press. Never dropped: taken at once if the output is ready, otherwise queued and taken, in order,
    /// as soon as it is. Timings still count from `pressedAt`.
    /// - Parameter flash: Does nothing on a lens without one.
    func press(_ kind: CaptureKind, flash: Bool, pressedAt: ContinuousClock.Instant) async throws
    /// Exposure and white balance; remembered across lenses, and safe to call before `start`. Presses wait until fixed
    /// values are in effect.
    func apply(_ controls: CameraControls) async
    /// What the sensor is using now; nil before the camera runs.
    func reading() async -> ExposureReading?
    /// Meters and focuses on a point, and ends this lens's lock.
    /// - Parameter point: In the upright picture, (0, 0) at its top left. Nil goes back to the whole scene and ends every
    ///   lens's lock.
    func setPoint(_ point: CGPoint?, meter: Bool, focus: Bool) async
    /// Locks exposure, focus or both on this lens once they have settled.
    /// - Returns: False if a new point or lens came first, or nothing could be locked.
    func lock(meter: Bool, focus: Bool) async -> Bool
    /// Stops focus where it is.
    /// - Parameter settled: Waits for autofocus to settle first.
    /// - Returns: The lens position, 0 (nearest) to 1. Nil if the lens can't be held, or focus was set by hand or the lens
    ///   changed while waiting.
    func holdPosition(settled: Bool) async -> Double?
    func setFrameSink(_ sink: FrameSink?) async
    /// A hidden preview layer in the app's window. The rotation coordinator reads the interface orientation from it.
    func setOrientationLayer(_ layer: OrientationLayer?) async
}

extension CaptureServicing {
    func press(_ kind: CaptureKind, pressedAt: ContinuousClock.Instant) async throws {
        try await press(kind, flash: false, pressedAt: pressedAt)
    }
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
