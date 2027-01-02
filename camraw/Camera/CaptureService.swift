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
    /// By kind, so presses still waiting when the mode changes keep their size.
    private var sizeLimits: [CaptureKind: PhotoDimensions] = [:]
    private var nextKind: CaptureKind?
    /// When the output can take 48 MP again after `sizeOutput` raised it.
    private var raised = ContinuousClock.now
    private var frontWide = false
    private var controls = CameraControls()
    /// The lens whose white balance is on its way back to AUTO.
    private var whiteBalanceReturn: String?
    /// The lens whose focus is held for a slow shutter, and where autofocus last settled.
    private var focusHeld: AVCaptureDevice?
    private var settledFocus: Float?
    private var focusObservation: NSKeyValueObservation?
    /// Counts exposure changes; `settling` is the one whose fixed values aren't in effect yet.
    private var exposureChange = 0
    /// The last change iOS has reported as in effect.
    private var reported = 0
    private var settling: Int?
    /// The exposure change whose restart is due; presses wait for it.
    private var cutting: Int?
    /// A slow shutter lowered the frame rate, which stays low until it is reset.
    private var slowed = false
    private var pointSet = false
    /// What each lens has locked.
    private var locks: [String: Lock] = [:]
    /// Counts new points and lenses, so a lock waiting for focus to settle knows it is out of date.
    private var pointChange = 0
    private var pointedAt = ContinuousClock.now

    private struct Lock {
        var meter, focus: Bool
        /// The locked exposure and the compensation it was locked with.
        var iso = 0.0, seconds = 0.0, aperture = 0.0
        var thirds = 0
        /// iOS meters again when a lens comes back, locked or not: up to 3 stops off on the iPhone 18 Pro. From then on
        /// the exposure is fixed to the values above instead.
        var fixed = false
    }
    private struct Shot {
        let pressedAt: ContinuousClock.Instant
        var timing: ShotTiming
        var signpost: OSSignpostIntervalState
    }
    private var shots: [Int64: Shot] = [:]
    private var awaitingReady: Set<Int64> = []
    /// Presses that came while the output wasn't ready, oldest first.
    private var queuedPresses: [(kind: CaptureKind, flash: Bool, pressedAt: ContinuousClock.Instant)] = []
    private var drainScheduled = false
    /// The flash photo being taken. iOS changes even a fixed or locked exposure for it and doesn't put it back, so the
    /// next press waits until that is done.
    private var flashing: Int64?

    /// Where photos are written; without one they are counted and dropped.
    private let store: JobStore?
    private var writing = 0

    init(store: JobStore? = nil) {
        self.store = store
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
        // A restarted camera meters again too.
        if let id = input?.device.uniqueID, locks[id]?.fixed == true { applyControls() }
        emit.yield(.running(session.isRunning))
    }

    func stop() async {
        wantsRunning = false
        // Shots already pressed come first. iOS gives up the camera itself soon after the app leaves the screen.
        let deadline = ContinuousClock.now + .seconds(5)
        while shotsUnderway, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        // Reopened meanwhile.
        guard !wantsRunning else { return }
        rememberLock()
        session.stopRunning()
        emit.yield(.running(false))
    }

    /// Photos not taken, not received or not on disk yet.
    private var shotsUnderway: Bool {
        writing > 0 || !queuedPresses.isEmpty || shots.values.contains { $0.timing.pressToPhotoMs == nil }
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
        rememberLock()
        try configure(device)
        pointSet = false
        pointChange += 1
        pointedAt = .now
        if locks[lensID] == nil { centrePoint(device) }
        applyControls()
        try await applyFrontShape(to: device)
        emit.yield(.lensChanged(lens))
    }

    func setFrontWide(_ wide: Bool) async throws {
        frontWide = wide
        guard let device = input?.device else { return }
        try await applyFrontShape(to: device)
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

    // MARK: exposure and white balance

    func apply(_ controls: CameraControls) async {
        guard controls != self.controls else { return }
        self.controls = controls
        // A control set by hand is no longer locked, on any lens.
        var fixed = false
        if case .manual = controls.exposure { fixed = true }
        locks = locks.compactMapValues { l in
            var l = l
            l.meter = l.meter && !fixed; l.focus = l.focus && controls.focus == nil
            return l.meter || l.focus ? l : nil
        }
        // Before the slow frames start: held during them, focus took about 7 s to count as still at 1".
        if slowShutter { holdFocus() } else { releaseFocus() }
        applyControls()
        if leavesSlowFrames {
            let change = exposureChange
            cutting = change
            Task { await cutSlowFrames(change) }
        }
    }

    /// Slow frames already under way hold a faster shutter back: 3.5 s from 1 s to 1/125 on the iPhone 18 Pro, against
    /// 0.8 s with the session restarted.
    private var leavesSlowFrames: Bool {
        guard session.isRunning, let now = input?.device.exposureDuration.seconds, now >= Self.slowest else { return false }
        if case .manual(_, let seconds, _) = controls.exposure { return seconds <= now / 2 }
        return true
    }

    /// Restarts the session to drop them, once the strip has stopped moving and photos under way are done.
    private func cutSlowFrames(_ change: Int) async {
        defer { if cutting == change { cutting = nil } }
        try? await Task.sleep(for: .milliseconds(150))
        while !shots.isEmpty, exposureChange == change { try? await Task.sleep(for: .milliseconds(20)) }
        guard exposureChange == change, leavesSlowFrames, let device = input?.device,
              let lens = capabilities?[device.uniqueID] else { return }
        session.stopRunning()
        if (try? device.lockForConfiguration()) != nil {
            setExposure(controls.exposure, on: device, lens)
            device.unlockForConfiguration()
        }
        videoReceiver.skip(until: .positiveInfinity)
        session.startRunning()
        // The first frames fade in from black, so the last one before them stays up.
        videoReceiver.skip(until: CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(value: 300, timescale: 1000))
    }

    private func applyControls() {
        guard let device = input?.device, let lens = capabilities?[device.uniqueID] else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            setExposure(controls.exposure, on: device, lens)
            setWhiteBalance(controls.kelvin, on: device)
            setFocus(on: device)
        } catch {
            emit.yield(.failed("Exposure: \(error.localizedDescription)"))
        }
    }

    private func setExposure(_ exposure: ExposureControl, on device: AVCaptureDevice, _ lens: LensCapabilities) {
        exposureChange += 1
        settling = nil
        let f = device.activeFormat
        switch exposure {
        case .auto(let thirds):
            // Locked exposure still follows compensation.
            if let lock = locks[device.uniqueID], lock.meter {
                if lock.fixed { hold(lockedExposure(lock, at: thirds, on: device, lens), on: device) } else { setBias(thirds, on: device) }
                return
            }
            restoreFrameRate(device)
            setBias(thirds, on: device)
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        case .manual(let iso, let seconds, let aperture):
            guard device.isExposureModeSupported(.custom) else { return }
            setBias(0, on: device)
            makeRoom(for: seconds, on: device)
            hold(FixedExposure(iso: Double(min(max(Float(iso), f.minISO), f.maxISO)),
                               seconds: clamp(seconds, f).seconds,
                               aperture: lens.hasVariableAperture ? aperture : nil), on: device)
        }
    }

    /// Fixes the exposure; presses wait until it is in effect. Call with the device locked for configuration.
    private func hold(_ fixed: FixedExposure, on device: AVCaptureDevice) {
        let change = exposureChange
        settling = change
        // A change takes about five frames of the slower shutter: 5 s to 1" on the iPhone 18 Pro.
        let time = 0.35 + 6 * max(fixed.seconds, device.exposureDuration.seconds)
        set(fixed, on: device, change)
        Task { await confirm(change, fixed, within: time) }
    }

    /// A lock's exposure with compensation, by ISO first and by shutter where ISO runs out.
    private func lockedExposure(_ lock: Lock, at thirds: Int, on device: AVCaptureDevice, _ lens: LensCapabilities) -> FixedExposure {
        let f = device.activeFormat
        let light = lock.iso * lock.seconds * pow(2, Double(thirds - lock.thirds) / 3)
        let iso = min(max(light / lock.seconds, Double(f.minISO)), Double(f.maxISO))
        let seconds = min(light / iso, max(lock.seconds, device.activeMaxExposureDuration.seconds))
        return FixedExposure(iso: iso, seconds: clamp(seconds, f).seconds, aperture: lens.hasVariableAperture ? lock.aperture : nil)
    }

    /// Notes the locked exposure before the lens or the session stops.
    private func rememberLock() {
        guard let device = input?.device, var lock = locks[device.uniqueID], lock.meter, !lock.fixed else { return }
        lock.iso = Double(device.iso); lock.seconds = device.exposureDuration.seconds; lock.aperture = Double(device.lensAperture)
        if case .auto(let thirds) = controls.exposure { lock.thirds = thirds }
        lock.fixed = true
        locks[device.uniqueID] = lock
    }

    /// Values to hold; a nil aperture is one the lens can't change.
    private struct FixedExposure {
        var iso, seconds: Double
        var aperture: Double?

        func inEffect(on device: AVCaptureDevice) -> Bool {
            func near(_ a: Double, _ b: Double, _ stops: Double) -> Bool { abs(log2(a / b)) <= stops }
            if !near(Double(device.iso), iso, 0.05) { return false }
            if !near(device.exposureDuration.seconds, seconds, 1.0 / 6) { return false }
            if let aperture, !near(Double(device.lensAperture), aperture, 0.05) { return false }
            return true
        }
    }

    /// Call with the device locked for configuration.
    private func set(_ fixed: FixedExposure, on device: AVCaptureDevice, _ change: Int) {
        let done: @Sendable (CMTime) -> Void = { [weak self] _ in Task { await self?.report(change) } }
        let f = device.activeFormat
        let duration = clamp(fixed.seconds, f), gain = Float(fixed.iso)
        if #available(iOS 27.0, *), let aperture = fixed.aperture {
            let stop = min(max(Float(aperture), f.minLensAperture), f.maxLensAperture)
            device.setExposureModeCustom(lensAperture: stop, duration: duration, iso: gain, completionHandler: done)
        } else {
            device.setExposureModeCustom(duration: duration, iso: gain, completionHandler: done)
        }
    }

    /// Presses wait until the fixed values are in effect, but never for good.
    private func confirm(_ change: Int, _ fixed: FixedExposure, within time: Double) async {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .seconds(time) {
            guard settling == change, let device = input?.device else { return }
            if reported == change, fixed.inEffect(on: device) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        settled(change)
    }

    private func report(_ change: Int) { reported = max(reported, change) }

    /// The fixed values are in effect; presses that waited for them go ahead.
    private func settled(_ change: Int) {
        guard settling == change else { return }
        settling = nil
        drainPresses()
    }

    // MARK: manual focus and lock

    /// Call with the device locked for configuration.
    private func setFocus(on device: AVCaptureDevice) {
        let id = device.uniqueID
        if let position = controls.focus?[id] {
            guard device.isLockingFocusWithCustomLensPositionSupported else { return }
            focusHeld = nil
            let position = Float(min(max(position, 0), 1))
            guard device.focusMode != .locked || abs(device.lensPosition - position) > 0.001 else { return }
            device.setFocusModeLocked(lensPosition: position, completionHandler: nil)
        } else if device.focusMode == .locked, focusHeld == nil, locks[id]?.focus != true,
                  device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }
    }

    func holdPosition(settled: Bool) async -> Double? {
        guard let device = input?.device, device.isLockingFocusWithCustomLensPositionSupported else { return nil }
        if settled {
            await settle(device, meter: false, focus: true)
            // Set by hand, or another lens, while waiting.
            guard input?.device === device, controls.focus?[device.uniqueID] == nil else { return nil }
        }
        guard (try? device.lockForConfiguration()) != nil else { return nil }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            device.setFocusModeLocked(lensPosition: AVCaptureDevice.currentLensPosition) { _ in c.resume() }
            device.unlockForConfiguration()
        }
        if focusHeld === device { focusHeld = nil }
        return Double(device.lensPosition)
    }

    func lock(meter: Bool, focus: Bool) async -> Bool {
        guard let device = input?.device else { return false }
        let change = pointChange
        // From here on the scene may change without dropping the point.
        pointSet = false
        await settle(device, meter: meter, focus: focus)
        guard change == pointChange, input?.device === device, (try? device.lockForConfiguration()) != nil else { return false }
        defer { device.unlockForConfiguration() }
        device.isSubjectAreaChangeMonitoringEnabled = false
        var held = Lock(meter: false, focus: false)
        if meter, case .auto = controls.exposure, device.isExposureModeSupported(.locked) {
            device.exposureMode = .locked
            held.meter = true
        }
        if focus, controls.focus == nil, device.isFocusModeSupported(.locked) {
            device.focusMode = .locked
            focusHeld = nil
            held.focus = true
        }
        guard held.meter || held.focus else { return false }
        locks[device.uniqueID] = held
        return true
    }

    /// Waits for the camera to finish focusing and metering on the last point, but not for good. Both work by the frame,
    /// so slow ones take longer: at 1/2 s on the iPhone 18 Pro focus starts after 0.9 s and may need 10 s.
    private func settle(_ device: AVCaptureDevice, meter: Bool, focus: Bool) async {
        let start = ContinuousClock.now, change = pointChange
        let frame = device.exposureDuration.seconds
        while ContinuousClock.now - start < .seconds(2 + 20 * frame), input?.device === device, change == pointChange {
            let begun = ContinuousClock.now - pointedAt > .seconds(0.4 + 2.5 * frame)
            if begun, !(focus && device.isAdjustingFocus), !(meter && device.isAdjustingExposure) { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The device keeps its point while another lens is in use.
    private func centrePoint(_ device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let centre = CGPoint(x: 0.5, y: 0.5)
        if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = centre }
        if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = centre }
        device.isSubjectAreaChangeMonitoringEnabled = false
    }

    // MARK: focus at slow shutter speeds

    /// 1/5 s, with room for rounding.
    private static let slowest = 0.199

    /// iOS waits for autofocus before it takes a photo, and at 1/5 s and slower autofocus may hunt for good in dim light:
    /// on the iPhone 18 Pro a 1 s photo then never came. So focus is held where it last settled; a tap still refocuses.
    private var slowShutter: Bool {
        if case .manual(_, let seconds, _) = controls.exposure { return seconds >= Self.slowest }
        return false
    }

    private func holdFocus() {
        guard slowShutter, focusHeld == nil, let device = input?.device, device.focusMode == .continuousAutoFocus,
              (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if device.isAdjustingFocus, let settledFocus, device.isLockingFocusWithCustomLensPositionSupported {
            device.setFocusModeLocked(lensPosition: settledFocus, completionHandler: nil)
        } else if device.isFocusModeSupported(.locked) {
            device.focusMode = .locked
        } else { return }
        focusHeld = device
    }

    private func releaseFocus() {
        guard let device = focusHeld else { return }
        focusHeld = nil
        guard device.focusMode == .locked, (try? device.lockForConfiguration()) != nil else { return }
        device.focusMode = .continuousAutoFocus
        device.unlockForConfiguration()
    }

    private func watchFocus(_ device: AVCaptureDevice) {
        settledFocus = nil
        focusObservation = device.observe(\.isAdjustingFocus) { [weak self] device, _ in
            guard !device.isAdjustingFocus else { return }
            let id = device.uniqueID, position = device.lensPosition
            Task { await self?.focusSettled(id, position) }
        }
    }

    private func focusSettled(_ id: String, _ position: Float) {
        guard focusHeld == nil, input?.device.uniqueID == id else { return }
        settledFocus = position
        holdFocus()
    }

    private func setBias(_ thirds: Int, on device: AVCaptureDevice) {
        let bias = min(max(Float(thirds) / 3, device.minExposureTargetBias), device.maxExposureTargetBias)
        if device.exposureTargetBias != bias { device.setExposureTargetBias(bias, completionHandler: nil) }
    }

    private func restoreFrameRate(_ device: AVCaptureDevice) {
        guard slowed else { return }
        slowed = false
        device.activeVideoMinFrameDuration = .invalid
        device.activeVideoMaxFrameDuration = .invalid
        raiseFrameRate(device)
    }

    /// Frames long enough for a shutter speed. iOS lengthens them itself, but not always by enough: on the iPhone 18 Pro
    /// 1/6 s stayed at 1/8 (it allowed frames of exactly 1/6 s), and 1/40 at 1/48 on the 0.5x and 4x.
    private func makeRoom(for seconds: Double, on device: AVCaptureDevice) {
        restoreFrameRate(device)
        guard seconds > 1.0 / 50,
              let longest = device.activeFormat.videoSupportedFrameRateRanges.map(\.maxFrameDuration).max() else { return }
        slowed = true
        // From 1/5 s iOS manages alone, and with frames set here it sometimes held back a 1/2 or 1 s photo until the
        // shutter speed changed.
        guard seconds < 1.0 / 5 else { return }
        func frame(_ s: Double) -> CMTime { min(CMTime(seconds: s, preferredTimescale: 1_000_000), longest) }
        if seconds < 1.0 / 30 {
            // Room for the sensor's readout as well.
            device.activeVideoMinFrameDuration = frame(seconds + 0.015)
        } else if seconds * 1.02 > device.activeVideoMaxFrameDuration.seconds {
            device.activeVideoMaxFrameDuration = frame(seconds * 1.02)
        }
    }

    private func clamp(_ seconds: Double, _ f: AVCaptureDevice.Format) -> CMTime {
        CMTimeClampToRange(CMTime(seconds: seconds, preferredTimescale: 1_000_000_000),
                           range: CMTimeRange(start: f.minExposureDuration, end: f.maxExposureDuration))
    }

    /// iOS's own white balance glides from a fixed value for one to three seconds. Its gray-world estimate, held briefly
    /// first, puts it near the right value in about 0.15 s, and AUTO goes on from there. Call with the device locked.
    private func returnToAutoWhiteBalance(_ device: AVCaptureDevice) {
        guard device.whiteBalanceMode != .continuousAutoWhiteBalance,
              device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance), whiteBalanceReturn != device.uniqueID else { return }
        guard device.isLockingWhiteBalanceWithCustomDeviceGainsSupported else {
            device.whiteBalanceMode = .continuousAutoWhiteBalance
            return
        }
        var g = device.grayWorldDeviceWhiteBalanceGains
        let top = device.maxWhiteBalanceGain
        g.redGain = min(max(g.redGain, 1), top)
        g.greenGain = min(max(g.greenGain, 1), top)
        g.blueGain = min(max(g.blueGain, 1), top)
        device.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
        whiteBalanceReturn = device.uniqueID
        Task {
            // Going straight to AUTO skips the held value and glides all the way.
            try? await Task.sleep(for: .milliseconds(200))
            if whiteBalanceReturn == device.uniqueID { whiteBalanceReturn = nil }
            guard controls.kelvin == nil, (try? device.lockForConfiguration()) != nil else { return }
            device.whiteBalanceMode = .continuousAutoWhiteBalance
            device.unlockForConfiguration()
        }
    }

    private func setWhiteBalance(_ kelvin: Double?, on device: AVCaptureDevice) {
        guard let kelvin else {
            returnToAutoWhiteBalance(device)
            return
        }
        guard device.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { return }
        var g = Self.gains(kelvin, on: device)
        let top = device.maxWhiteBalanceGain
        g.redGain = min(g.redGain, top); g.greenGain = min(g.greenGain, top); g.blueGain = min(g.blueGain, top)
        device.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
    }

    /// The lens's gains for a white balance, scaled so the smallest is 1, as iOS applies them.
    private static func gains(_ kelvin: Double, on device: AVCaptureDevice) -> AVCaptureDevice.WhiteBalanceGains {
        var g = device.deviceWhiteBalanceGains(for: .init(temperature: Float(kelvin), tint: 0))
        let low = min(g.redGain, g.greenGain, g.blueGain)
        guard low > 0 else { return g }
        g.redGain = max(1, g.redGain / low); g.greenGain = max(1, g.greenGain / low); g.blueGain = max(1, g.blueGain / low)
        return g
    }

    /// The white balances this lens can reach, to 100 K.
    private static func kelvinRange(_ device: AVCaptureDevice) -> (min: Double, max: Double)? {
        guard device.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { return nil }
        let ok = stride(from: ControlScales.kelvin.lowerBound, through: ControlScales.kelvin.upperBound, by: 100).filter {
            let raw = device.deviceWhiteBalanceGains(for: .init(temperature: Float($0), tint: 0))
            let g = gains($0, on: device)
            return min(raw.redGain, raw.greenGain, raw.blueGain) > 0
                && max(g.redGain, g.greenGain, g.blueGain) <= device.maxWhiteBalanceGain
        }
        guard let lo = ok.first, let hi = ok.last else { return nil }
        return (lo, hi)
    }

    func reading() async -> ExposureReading? {
        guard let device = input?.device else { return nil }
        var g = device.deviceWhiteBalanceGains
        let top = device.maxWhiteBalanceGain
        g.redGain = min(max(g.redGain, 1), top); g.greenGain = min(max(g.greenGain, 1), top); g.blueGain = min(max(g.blueGain, 1), top)
        return ExposureReading(iso: Double(device.iso), seconds: device.exposureDuration.seconds,
                               aperture: Double(device.lensAperture),
                               kelvin: Double(device.temperatureAndTintValues(for: g).temperature))
    }

    func setPoint(_ point: CGPoint?, meter: Bool, focus: Bool) async {
        if point == nil { locks = [:] }
        usePoint(point, meter: meter, focus: focus)
    }

    private func usePoint(_ point: CGPoint?, meter: Bool, focus: Bool) {
        guard let device = input?.device else { return }
        locks[device.uniqueID] = nil
        pointChange += 1
        pointedAt = .now
        let c = videoOutput.connection(with: .video)
        let p = point.map {
            ExposureProgram.sensorPoint($0, rotation: Double(c?.videoRotationAngle ?? 90), mirrored: c?.isVideoMirrored ?? false)
        } ?? CGPoint(x: 0.5, y: 0.5)
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if meter, device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = p
                // Setting the mode again is what makes the camera use the new point.
                if case .auto = controls.exposure, device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
            }
            // Not while focus is set by hand: the scene can change after a tap that only meters.
            if focus, controls.focus == nil, device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusPointOfInterest = p
                device.focusMode = .continuousAutoFocus
                focusHeld = nil
            }
            pointSet = point != nil
            device.isSubjectAreaChangeMonitoringEnabled = pointSet
        } catch {
            emit.yield(.failed("Metering: \(error.localizedDescription)"))
        }
    }

    func prepare(_ kind: CaptureKind, maxDimensions: PhotoDimensions?) async throws {
        if let id = input?.device.uniqueID, capabilities?[id]?.supports(kind) != true {
            throw CaptureError.unsupported(kind)
        }
        sizeLimits[kind] = maxDimensions
        nextKind = kind
        sizeOutput()
    }

    /// The output's largest size follows the next shot's kind: 12 MP for Bayer, the lens's largest otherwise. Left at
    /// 48 MP, iOS 27.2 on the iPhone 18 Pro's 1x writes the Bayer DNGs after a 48 MP ProRAW shot with mixed-up pixels:
    /// blue and stretched, or half black. `setPreparedPhotoSettingsArray` doesn't cure it, and causes it at 12 MP.
    /// Waits for the shots being taken. True once the output is right for the next one.
    @discardableResult private func sizeOutput() -> Bool {
        guard let kind = queuedPresses.first?.kind ?? nextKind, let size = outputSize(for: kind) else { return true }
        if pixels(size) != pixels(photoOutput.maxPhotoDimensions) {
            guard !shots.values.contains(where: { $0.timing.pressToPhotoMs == nil }) else { return false }
            let raising = pixels(size) > pixels(photoOutput.maxPhotoDimensions)
            photoOutput.maxPhotoDimensions = size
            // ProRAW taken at once comes out at 12 MP; after 300 ms it was 48.
            if raising { raised = .now + .milliseconds(400) }
        }
        return kind == .bayer || ContinuousClock.now >= raised
    }

    private func outputSize(for kind: CaptureKind?) -> CMVideoDimensions? {
        let sizes = (input?.device.activeFormat.supportedMaxPhotoDimensions ?? []).sorted { pixels($0) < pixels($1) }
        // Only lenses with 48 MP need it.
        guard let largest = sizes.last, kind == .bayer, pixels(largest) > 40_000_000 else { return sizes.last }
        return sizes.first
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

        photoReceiver = PhotoReceiver(captured: { [emit] in emit.yield(.captured) }) { [weak self] id, at, dims, exif, photo, error in
            Task { await self?.photoArrived(id, at: at, dimensions: dims, exif: exif, photo: photo, error: error) }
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
        releaseFocus()
        flashing = nil
        watchFocus(device)

        try device.lockForConfiguration()
        raiseFrameRate(device)
        device.unlockForConfiguration()

        // Always on where the lens has it: Bayer RAW stays available beside it, and turning it on or off stops the
        // preview for 0.2-0.3 s on the iPhone 18 Pro.
        photoOutput.isAppleProRAWEnabled = photoOutput.isAppleProRAWSupported
        if let size = outputSize(for: nextKind) { photoOutput.maxPhotoDimensions = size }
        // Measured on the iPhone 18 Pro (80 shots each): 48 MP ProRAW median 575 ms against 767 ms at the default
        // .balanced. RAW shots don't ask for .quality, but the output's ceiling still changes the wait.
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
    /// Call with the device locked for configuration.
    private func raiseFrameRate(_ device: AVCaptureDevice) {
        let maxRate = device.activeFormat.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
        guard maxRate >= 60 else { return }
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
        let kelvins = Self.kelvinRange(device)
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
            minKelvin: kelvins?.min, maxKelvin: kelvins?.max,
            setsFocus: device.isLockingFocusWithCustomLensPositionSupported,
            maxPreviewFrameRate: f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0,
            maxPhotoDimensions: f.supportedMaxPhotoDimensions
                .map { PhotoDimensions(width: $0.width, height: $0.height) }
                .sorted { $0.pixels < $1.pixels },
            bayerRAWFormats: bayer,
            proRAWFormats: proRAW)
    }

    // MARK: capture

    func press(_ kind: CaptureKind, flash: Bool, pressedAt: ContinuousClock.Instant) async throws {
        guard session.isRunning else { throw CaptureError.notRunning }
        guard makeSettings(kind) != nil else { throw CaptureError.unsupported(kind) }
        queuedPresses.append((kind, flash, pressedAt))
        drainPresses()
    }

    /// Takes the oldest queued press if the output is ready. Readiness may not drop between quick shots, so while
    /// presses are queued it also checks again shortly, as well as on every readiness change.
    private func drainPresses() {
        guard !queuedPresses.isEmpty else { return }
        if settling == nil, cutting == nil, flashing == nil, sizeOutput(), coordinator.captureReadiness == .ready {
            let next = queuedPresses.removeFirst()
            do { try startCapture(next.kind, flash: next.flash, pressedAt: next.pressedAt) }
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
        try startCapture(kind, flash: false, pressedAt: pressedAt)
    }

    private func startCapture(_ kind: CaptureKind, flash: Bool, pressedAt: ContinuousClock.Instant) throws {
        guard session.isRunning else { throw CaptureError.notRunning }
        guard let settings = makeSettings(kind) else { throw CaptureError.unsupported(kind) }
        // Asking for what the lens doesn't have is an exception. iOS sets its own exposure for a flash photo, even when
        // it is fixed or locked, and ProRAW comes out at 12 MP.
        let id = settings.uniqueID
        if flash, photoOutput.supportedFlashModes.contains(.on) {
            settings.flashMode = .on
            rememberLock()
            flashing = id
        }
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
        // Usually held already; autofocus may still be hunting after a tap or a lens switch.
        holdFocus()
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
            // Anything but .speed lets iOS change fixed exposure values for its multi-frame photo. Even so, on the iPhone
            // 18 Pro's 1x at 24 and 48 MP iOS raises a fixed ISO by 1.17 as it takes the photo, if .quality was readied
            // before. That phone has no Basic mode; check on one that does.
            if case .manual = controls.exposure { settings.photoQualityPrioritization = .speed }
            else { settings.photoQualityPrioritization = .quality }
            settings.maxPhotoDimensions = photoSize(kind)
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
        if kind == .proRAW {
            settings.maxPhotoDimensions = photoSize(kind)
            // As for Apple's own photo: at the default, iOS used earlier or different values on the iPhone 18 Pro.
            if case .manual = controls.exposure { settings.photoQualityPrioritization = .speed }
        }
        return settings
    }

    /// The lens's largest photo size within the limit, or its smallest if none is.
    private func photoSize(_ kind: CaptureKind) -> CMVideoDimensions {
        let sizes = (input?.device.activeFormat.supportedMaxPhotoDimensions ?? []).sorted { pixels($0) < pixels($1) }
        // More than the output's own is an exception.
        let limit = min(sizeLimits[kind]?.pixels ?? .max, pixels(photoOutput.maxPhotoDimensions))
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

    private var exposureHeld: Bool {
        if case .manual = controls.exposure { return true }
        return input.flatMap { locks[$0.device.uniqueID] }?.meter == true
    }

    private func photoArrived(_ id: Int64, at: ContinuousClock.Instant, dimensions: CMVideoDimensions, exif: PhotoExif, photo: PhotoData, error: Error?) {
        if flashing == id {
            flashing = nil
            if exposureHeld { applyControls() }
        }
        guard var shot = shots[id] else { return }
        if let error { emit.yield(.failed("Shot \(id): \(error.localizedDescription)")) }
        shot.timing.pressToPhotoMs = (at - shot.pressedAt).milliseconds
        shot.timing.width = dimensions.width
        shot.timing.height = dimensions.height
        shot.timing.orientation = exif.orientation
        shot.timing.iso = exif.iso
        shot.timing.exposureSeconds = exif.seconds
        shot.timing.aperture = exif.aperture
        shot.timing.flashFired = exif.flashFired
        shots[id] = shot
        Signposts.pipeline.emitEvent("photoReceived")
        emit.yield(.photoReceived(shot.timing))
        if error == nil { keep(photo, of: shot) }
        finishIfDone(id)
        sizeOutput()
    }

    private func keep(_ photo: PhotoData, of shot: Shot) {
        guard let store else { return }
        let taken = Date.now.addingTimeInterval(-(ContinuousClock.now - shot.pressedAt).milliseconds / 1000)
        writing += 1
        Task {
            defer { writing -= 1 }
            do {
                emit.yield(.stored(try await store.add(shot.timing.kind, taken: taken) { photo.photo.fileDataRepresentation() }))
            } catch {
                emit.yield(.failed("Shot \(shot.timing.id) wasn't saved: \(error.localizedDescription)"))
            }
        }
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
            for await _ in center.notifications(named: AVCaptureDevice.subjectAreaDidChangeNotification) {
                guard pointSet else { continue }
                usePoint(nil, meter: true, focus: true)
                emit.yield(.pointReset)
            }
        }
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
        var resumeAt = CMTime.zero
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

    /// Frames taken before `time` aren't shown.
    func skip(until time: CMTime) { lock.withLock { $0.resumeAt = time } }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // Mirroring for the front camera is done by the connection.
        let taken = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let s = lock.withLock { $0 }
        if taken < s.resumeAt { return }
        if taken < s.changedAt {
            s.sink?.consume(buffer, mirrored: false, lensID: s.oldLensID)
        } else if taken > s.changedAt + Self.changeover || s.oldLensID == nil || s.oldLensID == s.lensID {
            s.sink?.consume(buffer, mirrored: false, lensID: s.lensID)
        }
    }
}

private struct PhotoExif: Sendable {
    var orientation: UInt32?
    var iso: Double?
    var seconds: Double?
    var aperture: Double?
    var flashFired: Bool?
}

/// A finished photo, read once, by the job store. Nothing changes it after the delegate call.
private struct PhotoData: @unchecked Sendable {
    let photo: AVCapturePhoto
}

private final class PhotoReceiver: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    typealias Handler = @Sendable (Int64, ContinuousClock.Instant, CMVideoDimensions, PhotoExif, PhotoData, Error?) -> Void
    private let handler: Handler
    private let captured: @Sendable () -> Void
    init(captured: @escaping @Sendable () -> Void, _ handler: @escaping Handler) {
        self.captured = captured
        self.handler = handler
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        captured()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let now = ContinuousClock.now
        let tags = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let exif = PhotoExif(
            orientation: (photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value,
            iso: (tags?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue,
            seconds: (tags?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue,
            aperture: tags?[kCGImagePropertyExifFNumber as String] as? Double,
            // The lowest bit says it fired.
            flashFired: (tags?[kCGImagePropertyExifFlash as String] as? NSNumber).map { $0.intValue & 1 == 1 })
        handler(photo.resolvedSettings.uniqueID, now, photo.isRawPhoto ? photo.resolvedSettings.rawPhotoDimensions : photo.resolvedSettings.photoDimensions, exif, PhotoData(photo: photo), error)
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
