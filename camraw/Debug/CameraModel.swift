import AVFoundation
import Observation

/// UI state for the step-1 debug screen. Main actor only; all camera work is in the capture service.
@Observable @MainActor
final class CameraModel {
    enum Access { case checking, allowed, denied }

    var access = Access.checking
    var capabilities: CameraCapabilities?
    var lens: LensCapabilities?
    var running = false
    var ready = false
    var notice: String?
    var rawKind = CaptureKind.bayer {
        didSet {
            guard rawKind != oldValue else { return }
            let kind = rawKind
            Task {
                do { try await service.prepare(kind, maxDimensions: nil) } catch { notice = "\(error)" }
            }
        }
    }
    var shots: [ShotTiming] = []
    var photosReceived = 0
    var preview = PreviewStats()

    @ObservationIgnored let service: CaptureServicing
    @ObservationIgnored let renderer = PreviewRenderer()
    @ObservationIgnored private let needsPermission: Bool
    @ObservationIgnored private var started = false
    @ObservationIgnored private var activating = false
    @ObservationIgnored private var lastBackLensID: String?

    init(service: CaptureServicing, needsPermission: Bool) {
        self.service = service
        self.needsPermission = needsPermission
        renderer.setStatsHandler { [weak self] stats in
            Task { @MainActor in self?.preview = stats }
        }
    }

    // MARK: lifecycle

    func activate() async {
        guard !activating else { return }
        activating = true
        defer { activating = false }
        access = await checkAccess()
        guard access == .allowed else { return }
        if started {
            await service.resume()
            return
        }
        started = true
        listen()
        await service.setFrameSink(renderer)
        await service.setOrientationLayer(OrientationLayer(layer: renderer.orientationLayer))
        let table = await service.start()
        capabilities = table
        print("Capability table:\n\(table.json())")
    }

    func deactivate() async {
        guard started else { return }
        await service.stop()
    }

    private func checkAccess() async -> Access {
        guard needsPermission else { return .allowed }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .allowed
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video) ? .allowed : .denied
        default: return .denied
        }
    }

    private func listen() {
        let events = service.events
        Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.handle(event)
            }
        }
    }

    private func handle(_ event: CaptureEvent) {
        switch event {
        case .running(let isRunning):
            running = isRunning
        case .interrupted(let reason):
            notice = reason
        case .lensChanged(let next):
            lens = next
            if next.position == .back { lastBackLensID = next.id }
            if !next.supports(rawKind) { rawKind = next.supportsBayerRAW ? .bayer : .proRAW }
        case .readiness(let isReady):
            ready = isReady
        case .pointReset, .captured:
            break
        case .shotReady(let timing):
            ready = true
            upsert(timing)
        case .photoReceived(let timing):
            photosReceived += 1
            upsert(timing)
        case .failed(let message):
            notice = message
        }
    }

    private func upsert(_ timing: ShotTiming) {
        if let i = shots.firstIndex(where: { $0.id == timing.id }) {
            var merged = shots[i]
            merged.pressToReadyMs = timing.pressToReadyMs ?? merged.pressToReadyMs
            merged.pressToPhotoMs = timing.pressToPhotoMs ?? merged.pressToPhotoMs
            if timing.width > 0 { merged.width = timing.width; merged.height = timing.height }
            shots[i] = merged
        } else {
            shots.insert(timing, at: 0)
            if shots.count > 20 { shots.removeLast() }
        }
    }

    // MARK: actions

    func select(_ next: LensCapabilities) {
        guard next.id != lens?.id else { return }
        Task {
            do { try await service.select(lensID: next.id) } catch { notice = "\(error)" }
        }
    }

    func toggleFront() {
        guard let capabilities else { return }
        let target = lens?.position == .front
            ? (lastBackLensID.flatMap { capabilities[$0] } ?? capabilities.mainLens)
            : capabilities.frontLens
        if let target { select(target) }
    }

    /// Every press is taken (performance › Quick presses); `ready` only greys the button.
    func shutter() {
        let pressedAt = ContinuousClock.now
        Signposts.pipeline.emitEvent("shutterPress")
        let kind = rawKind
        Task {
            do { try await service.press(kind, pressedAt: pressedAt) }
            catch { notice = "\(error)" }
        }
    }

    /// Worst press-to-ready over the last five shots.
    var worstRecentReadyMs: Double? {
        shots.prefix(5).compactMap(\.pressToReadyMs).max()
    }
}
