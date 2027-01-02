import AVFoundation
import CoreGraphics
import os

/// Stands in for the camera in the simulator and in tests. Reports a fixture's capabilities and plays
/// frames: a recorded clip if one is given, otherwise a generated test pattern.
actor FakeCaptureService: CaptureServicing {
    nonisolated let events: AsyncStream<CaptureEvent>
    private let emit: AsyncStream<CaptureEvent>.Continuation

    private let table: CameraCapabilities
    private let feed: FakeFeed
    /// How long the shutter reports not ready after each shot.
    private let busyTime: Duration
    private let photoTime: Duration
    /// How long the preview stops for a lens change.
    private let switchTime: Duration
    /// Off for snapshot tests: the viewfinder stays black instead of showing a moving picture.
    private let plays: Bool
    private var lens: LensCapabilities?
    private(set) var frontWide = false
    private(set) var preparedKind: CaptureKind?
    private(set) var sizeLimits: [CaptureKind: PhotoDimensions] = [:]
    private(set) var controls = CameraControls()
    /// Whether each press asked for the flash.
    private(set) var flashes: [Bool] = []
    private(set) var point: CGPoint?
    /// What each lens has locked, and where its autofocus is.
    private(set) var locks: [String: [String]] = [:]
    private var positions: [String: Double] = [:]
    /// What AUTO is using, for tests to set.
    private var metered = ExposureReading(iso: 400, seconds: 1.0 / 100, aperture: 1.8, kelvin: 5230)
    private var running = false
    private var nextID: Int64 = 1

    init(capabilities: CameraCapabilities, clip: URL? = nil,
         busyTime: Duration = .milliseconds(30), photoTime: Duration = .milliseconds(150),
         switchTime: Duration = .zero, plays: Bool = true) {
        (events, emit) = AsyncStream.makeStream(of: CaptureEvent.self)
        table = capabilities
        feed = FakeFeed(clip: clip)
        self.busyTime = busyTime
        self.photoTime = photoTime
        self.switchTime = switchTime
        self.plays = plays
    }

    func start() async -> CameraCapabilities {
        if lens == nil, let main = table.mainLens {
            try? await select(lensID: main.id)
        }
        await resume()
        return table
    }

    func resume() async {
        guard !running else { return }
        running = true
        if plays { feed.start() }
        emit.yield(.running(true))
        emit.yield(.readiness(true))
    }

    func stop() async {
        running = false
        feed.stop()
        emit.yield(.running(false))
    }

    func setOrientationLayer(_ layer: OrientationLayer?) async {}

    func apply(_ controls: CameraControls) async { self.controls = controls }
    func reading() async -> ExposureReading? { lens == nil ? nil : metered }
    func setReading(_ reading: ExposureReading) { metered = reading }
    func setPoint(_ point: CGPoint?, meter: Bool, focus: Bool) async {
        self.point = point
        if point == nil { locks = [:] } else if let lens { locks[lens.id] = nil }
    }
    func lock(meter: Bool, focus: Bool) async -> Bool {
        guard let lens else { return false }
        locks[lens.id] = (meter ? ["AE"] : []) + (focus ? ["AF"] : [])
        return true
    }
    func holdPosition(settled: Bool) async -> Double? { lens.map { positions[$0.id] ?? 0.624 } }
    func setPosition(_ position: Double, for lensID: String) { positions[lensID] = position }

    func setFrameSink(_ sink: FrameSink?) async { feed.sink = sink }

    func select(lensID: String) async throws {
        guard let next = table[lensID] else { throw CaptureError.unknownLens(lensID) }
        if lens != nil, switchTime > .zero {
            feed.paused = true
            try? await Task.sleep(for: switchTime)
        }
        defer { feed.paused = false }
        lens = next
        feed.mirrored = next.position == .front
        feed.lensID = next.id
        feed.wide = frontWide && next.hasSquareSensor
        emit.yield(.lensChanged(next))
    }

    func setFrontWide(_ wide: Bool) async throws {
        frontWide = wide
        feed.wide = wide && lens?.hasSquareSensor == true
    }

    func prepare(_ kind: CaptureKind, maxDimensions: PhotoDimensions?) async throws {
        if let lens, !lens.supports(kind) { throw CaptureError.unsupported(kind) }
        preparedKind = kind
        sizeLimits[kind] = maxDimensions
    }

    func press(_ kind: CaptureKind, flash: Bool, pressedAt: ContinuousClock.Instant) async throws {
        flashes.append(flash)
        try await capture(kind, pressedAt: pressedAt)
    }

    func capture(_ kind: CaptureKind, pressedAt: ContinuousClock.Instant) async throws {
        guard running else { throw CaptureError.notRunning }
        guard let lens, lens.supports(kind) else { throw CaptureError.unsupported(kind) }
        let id = nextID
        nextID += 1
        let limit = sizeLimits[kind]?.pixels ?? .max
        let size = kind == .bayer ? lens.maxPhotoDimensions.first
            : lens.maxPhotoDimensions.last { $0.pixels <= limit } ?? lens.maxPhotoDimensions.first
        var timing = ShotTiming(id: id, kind: kind, width: size?.width ?? 0, height: size?.height ?? 0)

        emit.yield(.captured)
        emit.yield(.readiness(false))
        try? await Task.sleep(for: busyTime)
        timing.pressToReadyMs = (ContinuousClock.now - pressedAt).milliseconds
        emit.yield(.readiness(true))
        emit.yield(.shotReady(timing))

        let emit = emit
        Task {
            try? await Task.sleep(for: photoTime)
            var done = timing
            done.pressToPhotoMs = (ContinuousClock.now - pressedAt).milliseconds
            emit.yield(.photoReceived(done))
        }
    }
}

/// Delivers frames to a sink at 30 fps on its own queue.
final class FakeFeed: @unchecked Sendable {
    private struct State {
        var sink: FrameSink?
        var mirrored = false
        var paused = false
        var lensID: String?
        var wide = false
        var frame = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "camraw.fakeFeed", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var reader: ClipReader?
    private let tallPool = FakeFeed.pool(width: 720, height: 960)
    private let widePool = FakeFeed.pool(width: 960, height: 720)

    var sink: FrameSink? {
        get { state.withLock { $0.sink } }
        set { state.withLock { $0.sink = newValue } }
    }
    var mirrored: Bool {
        get { state.withLock { $0.mirrored } }
        set { state.withLock { $0.mirrored = newValue } }
    }
    var paused: Bool {
        get { state.withLock { $0.paused } }
        set { state.withLock { $0.paused = newValue } }
    }
    var lensID: String? {
        get { state.withLock { $0.lensID } }
        set { state.withLock { $0.lensID = newValue } }
    }
    /// Generated frames are 4:3 instead of 3:4, as from the square front sensor's wide shape.
    var wide: Bool {
        get { state.withLock { $0.wide } }
        set { state.withLock { $0.wide = newValue } }
    }

    init(clip: URL?) {
        reader = clip.map(ClipReader.init)
    }

    private static func pool(width: Int, height: Int) -> CVPixelBufferPool? {
        var pool: CVPixelBufferPool?
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        return pool
    }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(33))
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            t.resume()
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }

    private func tick() {
        let (sink, mirrored, lensID, wide, frame) = state.withLock { s -> (FrameSink?, Bool, String?, Bool, Int) in
            s.frame += 1
            return (s.paused ? nil : s.sink, s.mirrored, s.lensID, s.wide, s.frame)
        }
        guard let sink else { return }
        if let buffer = reader?.next() ?? pattern(frame, wide: wide) {
            sink.consume(buffer, mirrored: mirrored, lensID: lensID)
        }
    }

    /// Colour bars with a white bar sweeping across, drawn with Core Graphics.
    private func pattern(_ frame: Int, wide: Bool) -> CVPixelBuffer? {
        guard let pool = wide ? widePool : tallPool else { return nil }
        let (width, height) = wide ? (960, 720) : (720, 960)
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }

        let bars: [(CGFloat, CGFloat, CGFloat)] = [
            (0.75, 0.75, 0.75), (0.75, 0.75, 0), (0, 0.75, 0.75), (0, 0.75, 0), (0.75, 0, 0.75), (0.75, 0, 0), (0, 0, 0.75),
        ]
        let barWidth = CGFloat(width) / CGFloat(bars.count)
        for (i, c) in bars.enumerated() {
            ctx.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
            ctx.fill(CGRect(x: CGFloat(i) * barWidth, y: CGFloat(height) / 3, width: barWidth, height: CGFloat(height) * 2 / 3))
        }
        for step in 0..<10 {
            let v = CGFloat(step) / 9
            ctx.setFillColor(red: v, green: v, blue: v, alpha: 1)
            ctx.fill(CGRect(x: CGFloat(step) * CGFloat(width) / 10, y: 0, width: CGFloat(width) / 10, height: CGFloat(height) / 3))
        }
        // A marker in the top-left corner shows which way round the frame is.
        ctx.setFillColor(red: 1, green: 0.31, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: CGFloat(height) - 80, width: 80, height: 80))
        let x = CGFloat(frame % 90) / 90 * CGFloat(width)
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: x, y: 0, width: 12, height: CGFloat(height)))
        return buffer
    }
}

/// Reads a clip frame by frame as BGRA, looping at the end.
private final class ClipReader {
    private let asset: AVURLAsset
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?

    init(_ url: URL) { asset = AVURLAsset(url: url) }

    func next() -> CVPixelBuffer? {
        if reader == nil || reader?.status != .reading { open() }
        if let sample = output?.copyNextSampleBuffer() { return CMSampleBufferGetImageBuffer(sample) }
        open()
        return output?.copyNextSampleBuffer().flatMap(CMSampleBufferGetImageBuffer)
    }

    private var track: AVAssetTrack?

    /// Runs on the feed's own queue, never the main thread, so waiting for the track to load once is fine.
    private func loadTrack() -> AVAssetTrack? {
        if let track { return track }
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var found: AVAssetTrack?
        asset.loadTracks(withMediaType: .video) { tracks, _ in found = tracks?.first; done.signal() }
        done.wait()
        track = found
        return found
    }

    private func open() {
        guard let track = loadTrack(), let r = try? AVAssetReader(asset: asset) else { return }
        let o = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        o.alwaysCopiesSampleData = false
        r.add(o)
        r.startReading()
        reader = r
        output = o
    }
}
