@preconcurrency import AVFoundation
import ImageIO
import os

/// Owns the AVCaptureSession. Runs on its own serial queue (the actor's executor), so the main thread
/// never waits on session work.
actor CaptureService: CaptureServicing {
    nonisolated let events: AsyncStream<CaptureEvent>
    private let emit: AsyncStream<CaptureEvent>.Continuation

    private let queue = DispatchSerialQueue(label: "camraw.capture", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "camraw.video", qos: .userInteractive)
    private let videoReceiver = VideoReceiver()
    private var photoReceiver: PhotoReceiver!
    private var coordinator: AVCapturePhotoOutputReadinessCoordinator!
    private var readinessReceiver: ReadinessReceiver!

    private var devices: [String: AVCaptureDevice] = [:]
    private var input: AVCaptureDeviceInput?
    private var orientationLayer: AVCaptureVideoPreviewLayer?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var capabilities: CameraCapabilities?
    private var wantsRunning = false
    private var wantedKind = CaptureKind.bayer
    private var sizeLimit: PhotoDimensions?
    private var frontWide = false

    private struct Shot {
        let pressedAt: ContinuousClock.Instant
        var timing: ShotTiming
        var signpost: OSSignpostIntervalState
    }
    private var shots: [Int64: Shot] = [:]
    private var awaitingReady: Set<Int64> = []
    /// Presses that came while the output wasn't ready, oldest first.
    private var queuedPresses: [(kind: CaptureKind, pressedAt: ContinuousClock.Instant)] = []
    private var drainScheduled = false

    init() {
        (events, emit) = AsyncStream.makeStream(of: CaptureEvent.self)
    }

    // MARK: lifecycle

    func start() async -> CameraCapabilities {
        if let capabilities {
            await resume()
            return capabilities
        }
        setUpOutputs()
        observeSession()

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .unspecified)
        var lenses: [LensCapabilities] = []
        for device in discovery.devices {
            do {
                try configure(device)
                lenses.append(describe(device))
                devices[device.uniqueID] = device
            } catch {
                emit.yield(.failed("\(device.localizedName): \(error.localizedDescription)"))
            }
        }
        Self.applyZoomFactors(to: &lenses)
        let table = CameraCapabilities(model: Self.modelIdentifier, systemVersion: Self.systemVersion, lenses: lenses)
        capabilities = table

        if let main = table.mainLens {
            try? await select(lensID: main.id)
        }
        await resume()
        return table
    }

    /// Reads the back virtual camera (triple, dual wide or dual): its constituent lenses run widest first, and a
    /// switch-over factor is the zoom, in units of the widest lens, at which the next lens takes over. Times the
    /// display multiplier (0.5 when an ultra wide is present) that gives the Camera app's labels.
    private static func applyZoomFactors(to lenses: inout [LensCapabilities]) {
        let virtual = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera],
            mediaType: .video, position: .back).devices.first
        guard let virtual else { return }
        let parts = virtual.constituentDevices
        let switchOvers = virtual.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue }
        guard switchOvers.count == parts.count - 1 else { return }
        let multiplier = Double(virtual.displayVideoZoomFactorMultiplier)
        for (i, part) in parts.enumerated() {
            let zoom = (i == 0 ? 1 : switchOvers[i - 1]) * multiplier
            if let j = lenses.firstIndex(where: { $0.id == part.uniqueID }) { lenses[j].zoomFactor = zoom }
        }
    }

    func resume() async {
        wantsRunning = true
        guard input != nil, !session.isRunning else { return }
        session.startRunning()
        emit.yield(.running(session.isRunning))
    }

    func stop() async {
        wantsRunning = false
        session.stopRunning()
        emit.yield(.running(false))
    }

    func setOrientationLayer(_ layer: OrientationLayer?) async {
        orientationLayer = layer?.layer
        if let device = input?.device { followRotation(of: device) }
    }

    /// Preview: the coordinator's horizon-level preview angle, which follows the interface (portrait) through the
    /// hidden preview layer. Photos: its capture angle, which follows how the phone is held (set at each shot).
    private func followRotation(of device: AVCaptureDevice) {
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: orientationLayer)
        rotation = coordinator
        // Without a layer (tests), the preview angle reads 0; use the capture angle instead.
        let initial = orientationLayer == nil ? coordinator.videoRotationAngleForHorizonLevelCapture
                                              : coordinator.videoRotationAngleForHorizonLevelPreview
        setPreviewAngle(initial)
        rotationObservation = orientationLayer == nil ? nil :
            coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] c, _ in
                let angle = c.videoRotationAngleForHorizonLevelPreview
                Task { await self?.setPreviewAngle(angle) }
            }
    }

    private func setPreviewAngle(_ angle: CGFloat) {
        guard let c = videoOutput.connection(with: .video), c.isVideoRotationAngleSupported(angle) else { return }
        c.videoRotationAngle = angle
    }

    func setFrameSink(_ sink: FrameSink?) async {
        videoReceiver.sink = sink
    }

    // MARK: lenses

    func select(lensID: String) async throws {
        guard let device = devices[lensID], let lens = capabilities?[lensID] else {
            throw CaptureError.unknownLens(lensID)
        }
        try configure(device)
        try await applyFrontShape(to: device)
        prepareSettings()
        emit.yield(.lensChanged(lens))
    }

    func setFrontWide(_ wide: Bool) async throws {
        frontWide = wide
        guard let device = input?.device else { return }
        try await applyFrontShape(to: device)
        prepareSettings()
    }

    /// Sets the square front sensor to its tall or wide shape; preview and RAW both follow. The photo format offers
    /// the two shapes, and the wide one is the one that sees further across. 1:1 formats have no RAW
    /// (benchmarks/square-sensor-probe.md in the specs repo).
    private func applyFrontShape(to device: AVCaptureDevice) async throws {
        guard #available(iOS 26.0, *), device.position == .front else { return }
        let format = device.activeFormat
        let shapes = format.supportedDynamicAspectRatios.filter { $0 == .ratio4x3 || $0 == .ratio3x4 }.sorted {
            format.videoFieldOfView(for: $0, geometricDistortionCorrected: false)
                < format.videoFieldOfView(for: $1, geometricDistortionCorrected: false)
        }
        guard shapes.count == 2 else { return }
        let shape = shapes[frontWide ? 1 : 0]
        guard device.dynamicAspectRatio != shape else { return }
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            device.setDynamicAspectRatio(shape) { _, error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            }
        }
    }

    func prepare(_ kind: CaptureKind, maxDimensions: PhotoDimensions?) async throws {
        if let id = input?.device.uniqueID, capabilities?[id]?.supports(kind) != true {
            throw CaptureError.unsupported(kind)
        }
        wantedKind = kind
        sizeLimit = maxDimensions
        prepareSettings()
    }

    private func prepareSettings() {
        if let settings = makeSettings(wantedKind) {
            photoOutput.setPreparedPhotoSettingsArray([settings], completionHandler: nil)
        }
    }

    private func setUpOutputs() {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .photo
        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.setSampleBufferDelegate(videoReceiver, queue: videoQueue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }

        photoReceiver = PhotoReceiver { [weak self] id, at, dims, orientation, error in
            Task { await self?.photoArrived(id, at: at, dimensions: dims, orientation: orientation, error: error) }
        }
        coordinator = AVCapturePhotoOutputReadinessCoordinator(photoOutput: photoOutput)
        readinessReceiver = ReadinessReceiver { [weak self] ready, at in
            Task { await self?.readinessChanged(ready, at: at) }
        }
        coordinator.delegate = readinessReceiver
    }

    private func configure(_ device: AVCaptureDevice) throws {
        session.beginConfiguration()
        defer {
            videoReceiver.lensWillChange(to: input?.device.uniqueID)
            session.commitConfiguration()
        }
        if let input { session.removeInput(input) }
        let newInput = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(newInput) else {
            if let input { session.addInput(input) }
            throw CaptureError.unknownLens(device.uniqueID)
        }
        session.addInput(newInput)
        input = newInput

        try raiseFrameRate(device)

        // Always on where the lens has it: Bayer RAW stays available beside it, and turning it on or off stops the
        // preview for 0.2-0.3 s on the iPhone 18 Pro.
        photoOutput.isAppleProRAWEnabled = photoOutput.isAppleProRAWSupported
        if let largest = device.activeFormat.supportedMaxPhotoDimensions.max(by: { pixels($0) < pixels($1) }) {
            photoOutput.maxPhotoDimensions = largest
        }
        // Measured on the iPhone 18 Pro (80 shots each): 48 MP ProRAW median 575 ms against 767 ms at the default
        // .balanced. RAW shots can't set a per-shot prioritization, but the output's ceiling still changes the wait.
        photoOutput.maxPhotoQualityPrioritization = .quality
        if photoOutput.isZeroShutterLagSupported { photoOutput.isZeroShutterLagEnabled = true }
        if photoOutput.isResponsiveCaptureSupported { photoOutput.isResponsiveCaptureEnabled = true }

        if let c = videoOutput.connection(with: .video) {
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = device.position == .front
            }
        }
        followRotation(of: device)
    }

    /// Keeps the `.photo` preset's format: choosing a format by hand (input priority) removes Bayer RAW on the
    /// iPhone 18 Pro. Raises the preview to 60 fps only where that format allows it.
    private func raiseFrameRate(_ device: AVCaptureDevice) throws {
        let maxRate = device.activeFormat.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
        guard maxRate >= 60 else { return }
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 60)
    }

    /// The format's settable aperture range; the API is new in iOS 27.
    private func apertureRange(_ f: AVCaptureDevice.Format) -> (min: Float, max: Float)? {
        guard #available(iOS 27.0, *) else { return nil }
        return (f.minLensAperture, f.maxLensAperture)
    }

    private func describe(_ device: AVCaptureDevice) -> LensCapabilities {
        let f = device.activeFormat
        // With ProRAW on, the output lists only ProRAW formats; with it off, only Bayer. Read both.
        let wasProRAW = photoOutput.isAppleProRAWEnabled
        photoOutput.isAppleProRAWEnabled = false
        let bayer = photoOutput.availableRawPhotoPixelFormatTypes.filter { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
        var proRAW: [OSType] = []
        if photoOutput.isAppleProRAWSupported {
            photoOutput.isAppleProRAWEnabled = true
            proRAW = photoOutput.availableRawPhotoPixelFormatTypes.filter { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        }
        photoOutput.isAppleProRAWEnabled = wasProRAW
        return LensCapabilities(
            id: device.uniqueID,
            position: device.position == .front ? .front : .back,
            deviceType: device.deviceType.rawValue,
            name: device.localizedName,
            fieldOfView: f.videoFieldOfView,
            equivalentFocalLength: LensCapabilities.equivalentFocalLength(horizontalFieldOfView: f.videoFieldOfView),
            aperture: device.lensAperture,
            minAperture: apertureRange(f)?.min,
            maxAperture: apertureRange(f)?.max,
            hasFlash: device.hasFlash,
            minISO: f.minISO, maxISO: f.maxISO,
            minExposureSeconds: f.minExposureDuration.seconds,
            maxExposureSeconds: f.maxExposureDuration.seconds,
            maxPreviewFrameRate: f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0,
            maxPhotoDimensions: f.supportedMaxPhotoDimensions
                .map { PhotoDimensions(width: $0.width, height: $0.height) }
                .sorted { $0.pixels < $1.pixels },
            bayerRAWFormats: bayer,
            proRAWFormats: proRAW)
    }

    // MARK: capture

    func press(_ kind: CaptureKind, pressedAt: ContinuousClock.Instant) async throws {
        guard session.isRunning else { throw CaptureError.notRunning }
        guard makeSettings(kind) != nil else { throw CaptureError.unsupported(kind) }
        queuedPresses.append((kind, pressedAt))
        drainPresses()
    }

    /// Takes the oldest queued press if the output is ready. Readiness may not drop between quick shots, so while
    /// presses are queued it also checks again shortly, as well as on every readiness change.
    private func drainPresses() {
        guard !queuedPresses.isEmpty else { return }
        if coordinator.captureReadiness == .ready {
            let next = queuedPresses.removeFirst()
            do { try startCapture(next.kind, pressedAt: next.pressedAt) }
            catch { emit.yield(.failed("Queued press: \(error)")) }
        }
        guard !queuedPresses.isEmpty, !drainScheduled else { return }
        drainScheduled = true
        Task {
            try? await Task.sleep(for: .milliseconds(20))
            drainScheduled = false
            drainPresses()
        }
    }

    func capture(_ kind: CaptureKind, pressedAt: ContinuousClock.Instant) async throws {
        try startCapture(kind, pressedAt: pressedAt)
    }

    private func startCapture(_ kind: CaptureKind, pressedAt: ContinuousClock.Instant) throws {
        guard session.isRunning else { throw CaptureError.notRunning }
        guard let settings = makeSettings(kind) else { throw CaptureError.unsupported(kind) }
        let id = settings.uniqueID
        let signpost = Signposts.pipeline.beginInterval("pressToReady", id: Signposts.pipeline.makeSignpostID())

        var angle: Double?
        if let c = photoOutput.connection(with: .video), let a = rotation?.videoRotationAngleForHorizonLevelCapture,
           c.isVideoRotationAngleSupported(a) {
            c.videoRotationAngle = a
            angle = Double(a)
        }
        var timing = ShotTiming(id: id, kind: kind)
        timing.captureAngle = angle
        shots[id] = Shot(pressedAt: pressedAt, timing: timing, signpost: signpost)
        coordinator.startTrackingCaptureRequest(using: settings)
        photoOutput.capturePhoto(with: settings, delegate: photoReceiver)
        let returned = ContinuousClock.now
        awaitingReady.insert(id)

        // If readiness never drops for this shot, the shutter was ready as soon as the request was in.
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            if awaitingReady.contains(id), coordinator.captureReadiness == .ready {
                finishReady(id, at: returned)
            }
        }
    }

    private func makeSettings(_ kind: CaptureKind) -> AVCapturePhotoSettings? {
        if kind == .processed {
            let hevc = photoOutput.availablePhotoCodecTypes.contains(.hevc)
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : .jpeg])
            settings.photoQualityPrioritization = .quality
            settings.maxPhotoDimensions = photoSize()
            return settings
        }
        let formats = photoOutput.availableRawPhotoPixelFormatTypes
        let type = kind == .bayer
            ? formats.first { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
            : formats.first { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        guard let type else { return nil }
        let settings = AVCapturePhotoSettings(rawPixelFormatType: type)
        // Bayer RAW is left at its default size: a larger request than the sensor's RAW size is not
        // documented as supported.
        if kind == .proRAW { settings.maxPhotoDimensions = photoSize() }
        return settings
    }

    /// The lens's largest photo size within the limit, or its smallest if none is.
    private func photoSize() -> CMVideoDimensions {
        let sizes = (input?.device.activeFormat.supportedMaxPhotoDimensions ?? []).sorted { pixels($0) < pixels($1) }
        let limit = sizeLimit?.pixels ?? .max
        return sizes.last { pixels($0) <= limit } ?? sizes.first ?? photoOutput.maxPhotoDimensions
    }

    private func readinessChanged(_ ready: Bool, at: ContinuousClock.Instant) {
        emit.yield(.readiness(ready))
        guard ready else { return }
        for id in awaitingReady { finishReady(id, at: at) }
        drainPresses()
    }

    private func finishReady(_ id: Int64, at: ContinuousClock.Instant) {
        guard awaitingReady.remove(id) != nil, var shot = shots[id] else { return }
        shot.timing.pressToReadyMs = (at - shot.pressedAt).milliseconds
        Signposts.pipeline.endInterval("pressToReady", shot.signpost)
        shots[id] = shot
        emit.yield(.shotReady(shot.timing))
        finishIfDone(id)
    }

    private func photoArrived(_ id: Int64, at: ContinuousClock.Instant, dimensions: CMVideoDimensions, orientation: UInt32?, error: Error?) {
        guard var shot = shots[id] else { return }
        if let error { emit.yield(.failed("Shot \(id): \(error.localizedDescription)")) }
        shot.timing.pressToPhotoMs = (at - shot.pressedAt).milliseconds
        shot.timing.width = dimensions.width
        shot.timing.height = dimensions.height
        shot.timing.orientation = orientation
        shots[id] = shot
        Signposts.pipeline.emitEvent("photoReceived")
        emit.yield(.photoReceived(shot.timing))
        finishIfDone(id)
    }

    private func finishIfDone(_ id: Int64) {
        if let t = shots[id]?.timing, t.pressToReadyMs != nil, t.pressToPhotoMs != nil {
            shots[id] = nil
        }
    }

    // MARK: interruptions

    private func observeSession() {
        let center = NotificationCenter.default
        Task {
            for await n in center.notifications(named: AVCaptureSession.wasInterruptedNotification, object: session) {
                let raw = (n.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
                emit.yield(.interrupted(Self.describe(reason: raw)))
            }
        }
        Task {
            for await _ in center.notifications(named: AVCaptureSession.interruptionEndedNotification, object: session) {
                emit.yield(.interrupted(nil))
                await resume()
            }
        }
        Task {
            for await n in center.notifications(named: AVCaptureSession.runtimeErrorNotification, object: session) {
                let error = n.userInfo?[AVCaptureSessionErrorKey] as? AVError
                emit.yield(.failed("Session error: \(error?.localizedDescription ?? "unknown")"))
                if wantsRunning {
                    session.startRunning()
                    emit.yield(.running(session.isRunning))
                }
            }
        }
    }

    private static func describe(reason raw: Int?) -> String {
        guard let raw, let reason = AVCaptureSession.InterruptionReason(rawValue: raw) else { return "Interrupted" }
        switch reason {
        case .videoDeviceNotAvailableInBackground: return "In background"
        case .videoDeviceInUseByAnotherClient: return "Camera in use by another app"
        case .videoDeviceNotAvailableWithMultipleForegroundApps: return "Not available while multitasking"
        case .videoDeviceNotAvailableDueToSystemPressure: return "Stopped by system pressure"
        case .audioDeviceInUseByAnotherClient: return "Audio in use by another app"
        default: return "Interrupted (\(raw))"
        }
    }

    // MARK: device info

    private static var modelIdentifier: String {
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return sim }
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static var systemVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
}

private func pixels(_ d: CMVideoDimensions) -> Int64 { Int64(d.width) * Int64(d.height) }

// MARK: delegates

private final class VideoReceiver: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private struct State {
        var sink: FrameSink?
        var lensID: String?
        var oldLensID: String?
        var changedAt = CMTime.zero
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())
    var sink: FrameSink? {
        get { lock.withLock { $0.sink } }
        set { lock.withLock { $0.sink = newValue } }
    }

    /// Call just before the session switches input. The connection already names the new lens while the old one's
    /// last frames are still coming in, so frames are told apart by when they were taken.
    func lensWillChange(to id: String?) {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        lock.withLock { $0.oldLensID = $0.lensID; $0.lensID = id; $0.changedAt = now }
    }
    /// The old lens may still finish a frame this long after the switch starts; the new one needs far longer to begin.
    private static let changeover = CMTime(value: 50, timescale: 1000)

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // Mirroring for the front camera is done by the connection.
        let taken = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let s = lock.withLock { $0 }
        if taken < s.changedAt {
            s.sink?.consume(buffer, mirrored: false, lensID: s.oldLensID)
        } else if taken > s.changedAt + Self.changeover || s.oldLensID == nil || s.oldLensID == s.lensID {
            s.sink?.consume(buffer, mirrored: false, lensID: s.lensID)
        }
    }
}

private final class PhotoReceiver: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    typealias Handler = @Sendable (Int64, ContinuousClock.Instant, CMVideoDimensions, UInt32?, Error?) -> Void
    private let handler: Handler
    init(_ handler: @escaping Handler) { self.handler = handler }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let now = ContinuousClock.now
        // Counted and dropped: saving starts in step 3.
        let orientation = (photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value
        handler(photo.resolvedSettings.uniqueID, now, photo.isRawPhoto ? photo.resolvedSettings.rawPhotoDimensions : photo.resolvedSettings.photoDimensions, orientation, error)
    }
}

private final class ReadinessReceiver: NSObject, AVCapturePhotoOutputReadinessCoordinatorDelegate, @unchecked Sendable {
    typealias Handler = @Sendable (Bool, ContinuousClock.Instant) -> Void
    private let handler: Handler
    init(_ handler: @escaping Handler) { self.handler = handler }

    func readinessCoordinator(_ coordinator: AVCapturePhotoOutputReadinessCoordinator,
                              captureReadinessDidChange captureReadiness: AVCapturePhotoOutput.CaptureReadiness) {
        handler(captureReadiness == .ready, ContinuousClock.now)
    }
}
