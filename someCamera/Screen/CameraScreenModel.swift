import AVFoundation
import Observation
import UIKit

enum CaptureMode: String, CaseIterable, Identifiable, Sendable {
    case proRAW = "ProRAW", veryRAW = "VeryRAW", filmRAW = "FilmRAW"
    var id: String { rawValue }
    var rawKind: RawKind { self == .proRAW ? .proRAW : .bayer }
}

enum SelfTimer: Int, CaseIterable, Sendable {
    case off = 0, three = 3, ten = 10
    var next: SelfTimer { Self.allCases[(Self.allCases.firstIndex(of: self)! + 1) % Self.allCases.count] }
}

/// UI state for the camera screen. Main actor only; all camera work is in the capture service.
@Observable @MainActor
final class CameraScreenModel {
    var capabilities: CameraCapabilities?
    var lens: LensCapabilities?
    var running = false
    var ready = false
    var notice: String?

    var mode = CaptureMode.veryRAW {
        didSet {
            guard mode.rawKind != oldValue.rawKind else { return }
            let kind = mode.rawKind
            Task { do { try await service.prepare(kind, maxDimensions: nil) } catch { notice = "\(error)" } }
        }
    }
    var flashOn = false
    var hdrOn = true
    var timer = SelfTimer.off
    var expManual = false
    var wbManual = false
    var focusManual = false
    /// Icon rotation for how the phone is held; the layout itself stays portrait (layout › Rotation).
    var iconRotation: Double = 0

    @ObservationIgnored let service: CaptureServicing
    @ObservationIgnored let renderer = PreviewRenderer()
    @ObservationIgnored private let needsPermission: Bool
    @ObservationIgnored private var started = false
    @ObservationIgnored private var lastBackLensID: String?
    @ObservationIgnored private var orientationObserver: NSObjectProtocol?

    init(service: CaptureServicing, needsPermission: Bool) {
        self.service = service
        self.needsPermission = needsPermission
    }

    /// Back lenses in zoom order: what the lens button cycles through (layout › Lens switcher).
    var backLenses: [LensCapabilities] {
        (capabilities?.backLenses ?? []).sorted { ($0.zoomFactor ?? 1) < ($1.zoomFactor ?? 1) }
    }
    var onFront: Bool { lens?.position == .front }
    var showsLensButton: Bool { !onFront && backLenses.count > 1 }
    var lensLabel: String { lens.flatMap { capabilities?.label(for: $0) } ?? "" }
    var anyManual: Bool { expManual || wbManual || focusManual }
    /// The tabs shown, in their fixed order (layout › MANUAL controls only).
    var tabs: [String] {
        var t: [String] = []
        if expManual { t += ["ISO", "SHUTTER"]; if hasAperture { t.append("APERTURE") } }
        if wbManual { t.append("WB") }
        if focusManual { t.append("FOCUS") }
        return t
    }
    /// No lens in the capability table reports a variable aperture yet.
    var hasAperture: Bool { false }

    // MARK: lifecycle

    func activate() async {
        if started { await service.resume(); return }
        if needsPermission {
            let allowed = switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: true
            case .notDetermined: await AVCaptureDevice.requestAccess(for: .video)
            default: false
            }
            guard allowed else { notice = "Camera access is off."; return }
        }
        started = true
        listen()
        followDeviceOrientation()
        await service.setFrameSink(renderer)
        await service.setOrientationLayer(OrientationLayer(layer: renderer.orientationLayer))
        capabilities = await service.start()
    }

    func deactivate() async {
        guard started else { return }
        await service.stop()
    }

    private func listen() {
        let events = service.events
        Task { [weak self] in
            for await event in events {
                guard let self else { return }
                switch event {
                case .running(let r): running = r
                case .interrupted(let reason): notice = reason
                case .lensChanged(let next):
                    lens = next
                    if next.position == .back { lastBackLensID = next.id }
                case .readiness(let r): ready = r
                case .shotReady, .photoReceived: break
                case .failed(let message): notice = message
                }
            }
        }
    }

    private func followDeviceOrientation() {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                switch UIDevice.current.orientation {
                case .portrait: self?.iconRotation = 0
                case .landscapeLeft: self?.iconRotation = 90
                case .landscapeRight: self?.iconRotation = -90
                default: break
                }
            }
        }
    }

    // MARK: actions

    func shutter() {
        let pressedAt = ContinuousClock.now
        let kind = mode.rawKind
        Task { do { try await service.press(kind, pressedAt: pressedAt) } catch { notice = "\(error)" } }
    }

    /// A tap selects the next lens, wrapping round (layout › Lens switcher).
    func nextLens() {
        let lenses = backLenses
        guard let lens, let i = lenses.firstIndex(of: lens), !lenses.isEmpty else { return }
        select(lenses[(i + 1) % lenses.count])
    }

    func flipCamera() {
        guard let capabilities else { return }
        let target = onFront ? (lastBackLensID.flatMap { capabilities[$0] } ?? capabilities.mainLens) : capabilities.frontLens
        if let target { select(target) }
    }

    private func select(_ next: LensCapabilities) {
        guard next.id != lens?.id else { return }
        Task { do { try await service.select(lensID: next.id) } catch { notice = "\(error)" } }
    }
}
