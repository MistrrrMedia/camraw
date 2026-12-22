import AVFoundation
import Metal
import QuartzCore
import CoreVideo
import os

struct PreviewStats: Equatable, Sendable {
    var fps: Double = 0
    var gpuMs: Double = 0
    var maxGpuMs: Double = 0
}

/// Draws each camera frame into a CAMetalLayer on the video queue. Step 1 is a pass-through shader;
/// step 6 adds the film look, peaking and zebras to the same pass.
final class PreviewRenderer: NSObject, FrameSink, @unchecked Sendable {
    /// Never shown. Lives in the window so `AVCaptureDevice.RotationCoordinator` can read the interface orientation.
    let orientationLayer = AVCaptureVideoPreviewLayer(sessionWithNoConnection: AVCaptureSession())
    let layer = CAMetalLayer()
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var textureCache: CVMetalTextureCache?

    /// The camera frame is kept so it can stay on screen while the next lens starts.
    private struct Frame: @unchecked Sendable {
        var buffer: CVPixelBuffer
        var mirrored: Bool
        var look: PreviewLook
    }
    private struct LensView { var magnification: Double; var front: Bool }
    private struct Layer {
        var frame: Frame
        var scale: Double
        var alpha: Double
        /// Opaque out to this share of the way from the centre to the corners, behind a soft edge.
        var reveal: Double?
        /// How much of the image's edges is feathered into the one below.
        var feather = 0.0
        /// Fills the view around a shrunken image with its mirrored edges.
        var mirroredEdges = false
    }

    private struct State {
        var lenses: [String: LensView] = [:]
        var last: Frame?
        /// The images of a running transition: the one leaving and, once it has arrived, the one coming in.
        var from: Frame?
        var to: Frame?
        var transition: PreviewTransition?
        var ticking = false
        var pipeline: MTLRenderPipelineState?
        var drawableSize: CGSize = .zero
        var frames = 0
        var gpuTotal = 0.0
        var gpuMax = 0.0
        var windowStart = CACurrentMediaTime()
        var onStats: (@Sendable (PreviewStats) -> Void)?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Camera frames draw on the video queue and transitions on `transitionQueue`, one at a time.
    private let drawLock = NSLock()
    private let transitionQueue = DispatchQueue(label: "someCamera.previewTransition", qos: .userInteractive)
    @MainActor private var ticker: FrameTicker?
    override init() {
        device = MTLCreateSystemDefaultDevice()
        commandQueue = device?.makeCommandQueue()
        super.init()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 3
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        if let device {
            CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
            buildPipeline(device)
        }
    }

    /// Called about once a second, on the GPU completion thread.
    func setStatsHandler(_ handler: @escaping @Sendable (PreviewStats) -> Void) {
        state.withLock { $0.onStats = handler }
    }

    /// Called from the hosting view's layout, on the main thread.
    func setDrawableSize(_ size: CGSize) {
        layer.drawableSize = size
        state.withLock { $0.drawableSize = size }
    }

    private func buildPipeline(_ device: MTLDevice) {
        // Compiled from source off the main thread, like the film engine's kernels.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let library = try device.makeLibrary(source: previewShaderSource, options: nil)
                let d = MTLRenderPipelineDescriptor()
                d.vertexFunction = library.makeFunction(name: "previewVertex")
                d.fragmentFunction = library.makeFunction(name: "previewFragment")
                d.colorAttachments[0].pixelFormat = .bgra8Unorm
                d.colorAttachments[0].isBlendingEnabled = true
                d.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                let pipeline = try device.makeRenderPipelineState(descriptor: d)
                self?.state.withLock { $0.pipeline = pipeline }
            } catch {
                Logger(subsystem: "someCamera", category: "preview").error("Preview shader failed: \(error)")
            }
        }
    }

    // MARK: transitions

    /// How much each lens magnifies the scene, from its field of view.
    func setLenses(_ lenses: [LensCapabilities]) {
        let views = lenses.reduce(into: [String: LensView]()) {
            $0[$1.id] = LensView(magnification: 1 / tan(Double($1.fieldOfView) * .pi / 360), front: $1.position == .front)
        }
        state.withLock { $0.lenses = views }
    }

    private static func magnification(_ look: PreviewLook, _ lenses: [String: LensView]) -> Double {
        // The wide shape spans 4 sensor pixels for every 3 across the tall one.
        (look.lensID.flatMap { lenses[$0]?.magnification } ?? 1) * (look.wide ? 0.75 : 1)
    }

    /// Animates to a look that was just asked for, carrying on from the zoom on screen. Never delays the switch.
    @MainActor func transition(to target: PreviewLook, reduceMotion: Bool) {
        let now = CACurrentMediaTime()
        let started = state.withLock { s -> Bool in
            guard let shown = s.to ?? s.from ?? s.last else { return false }
            let lenses = s.lenses
            let front = { (look: PreviewLook) in look.lensID.flatMap { lenses[$0]?.front } ?? false }
            let style: TransitionStyle = reduceMotion ? .fade : front(shown.look) == front(target) ? .zoom : .reveal
            let end = Self.magnification(target, s.lenses)
            let here = s.transition.flatMap { $0.style == .zoom ? $0.magnification(at: now) : nil }
                ?? Self.magnification(shown.look, s.lenses)
            let there = shown.look == target
            s.transition = PreviewTransition(style: style, target: target, start: style == .zoom ? here : end, end: end, began: now,
                                             arrived: there ? now : nil)
            s.from = there ? nil : shown
            s.to = there ? shown : nil
            return true
        }
        guard started, ticker == nil else { return }
        ticker = FrameTicker { [weak self] _ in
            guard let self else { return false }
            let (active, busy) = self.state.withLock { s -> (Bool, Bool) in
                defer { if s.transition != nil { s.ticking = true } }
                return (s.transition != nil, s.ticking)
            }
            guard active else { self.ticker = nil; return false }
            if !busy { self.transitionQueue.async { self.drawTransition() } }
            return true
        }
    }

    private func drawTransition() {
        let now = CACurrentMediaTime()
        let layers = state.withLock { s -> [Layer] in
            guard let t = s.transition else { return [] }
            if t.isDone(at: now) {
                if let frame = s.to ?? s.from { s.last = frame }
                s.transition = nil; s.from = nil; s.to = nil
                return s.last.map { [Layer(frame: $0, scale: 1, alpha: 1)] } ?? []
            }
            let m = t.magnification(at: now), fade = t.fade(at: now), lenses = s.lenses
            let scale = { (f: Frame) in t.style != .zoom ? 1 : m / Self.magnification(f.look, lenses) }
            guard let to = s.to else {
                return s.from.map { [Layer(frame: $0, scale: scale($0), alpha: 1, mirroredEdges: true)] } ?? []
            }
            let new = Layer(frame: to, scale: scale(to), alpha: 1)
            guard let from = s.from, fade < 1 || new.scale < 1 else { return [new] }
            let old = Layer(frame: from, scale: scale(from), alpha: 1)
            if t.style == .reveal { return [old, Layer(frame: to, scale: 1, alpha: 1, reveal: fade)] }
            if t.zoomsIn { return [old, Layer(frame: to, scale: new.scale, alpha: fade, feather: min(0.25, max(0, 1 - new.scale)))] }
            return [new, Layer(frame: from, scale: old.scale, alpha: 1 - fade, feather: min(0.25, max(0, 1 - old.scale)))]
        }
        draw(layers)
        state.withLock { $0.ticking = false }
    }

    func consume(_ pixelBuffer: CVPixelBuffer, mirrored: Bool, lensID: String?) {
        let wide = CVPixelBufferGetWidth(pixelBuffer) > CVPixelBufferGetHeight(pixelBuffer)
        let frame = Frame(buffer: pixelBuffer, mirrored: mirrored, look: PreviewLook(lensID: lensID, wide: wide))
        let direct = state.withLock { s -> Bool in
            guard let t = s.transition else { s.last = frame; return true }
            // Other frames are the new lens before its rotation or shape is set, or a lens already skipped past.
            if frame.look == t.target {
                if t.arrived == nil { s.transition?.arrived = CACurrentMediaTime() }
                s.to = frame
            } else if frame.look == s.from?.look {
                s.from = frame
            }
            return false
        }
        if direct { draw([Layer(frame: frame, scale: 1, alpha: 1)]) }
    }

    private func texture(_ pixelBuffer: CVPixelBuffer) -> (CVMetalTexture, MTLTexture)? {
        guard let textureCache else { return nil }
        var cvTexture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pixelBuffer, nil, .bgra8Unorm,
                                                  CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer), 0, &cvTexture)
        guard let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        return (cvTexture, texture)
    }

    /// Draws the layers back to front.
    private func draw(_ layers: [Layer]) {
        drawLock.lock()
        defer { drawLock.unlock() }
        let (pipeline, size) = state.withLock { ($0.pipeline, $0.drawableSize) }
        guard let pipeline, let commandQueue, size.width > 0, !layers.isEmpty else { return }
        let textures = layers.compactMap { texture($0.frame.buffer) }
        guard textures.count == layers.count,
              let drawable = layer.nextDrawable(),
              let buffer = commandQueue.makeCommandBuffer() else { return }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 11.0 / 255, green: 11.0 / 255, blue: 12.0 / 255, alpha: 1) // Palette.background
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        // The whole frame, never cropped. A 3:4 frame fills the 3:4 viewfinder (rounding of a pixel or two aside); the
        // square front sensor's wide shape spans the width with bars above and below (layout › Front aspect).
        let viewAspect = Float(size.width / size.height)
        encoder.setRenderPipelineState(pipeline)
        for (item, (_, texture)) in zip(layers, textures) {
            let ratio = Float(texture.width) / Float(texture.height) / viewAspect
            let fit = abs(ratio - 1) < 0.02 ? SIMD2<Float>(1, 1) : ratio > 1 ? SIMD2(1, 1 / ratio) : SIMD2(ratio, 1)
            let mirrored = item.mirroredEdges && item.scale < 1
            let scaled = mirrored ? fit : fit * Float(item.scale)
            var zoom = mirrored ? Float(1 / item.scale) : 1
            encoder.setVertexBytes(&zoom, length: MemoryLayout<Float>.size, index: 1)
            var quad = SIMD4<Float>(scaled.x, scaled.y, item.frame.mirrored ? 1 : 0, Float(item.alpha))
            encoder.setVertexBytes(&quad, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
            encoder.setFragmentBytes(&quad, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
            var mask = SIMD4<Float>(Float(size.width), Float(size.height), Float(item.reveal ?? -1), Float(item.feather))
            encoder.setFragmentBytes(&mask, length: MemoryLayout<SIMD4<Float>>.size, index: 1)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()

        buffer.present(drawable)
        buffer.addCompletedHandler { [weak self] done in
            _ = textures // keep the camera buffers alive until the GPU is done with them
            self?.record(gpuMs: (done.gpuEndTime - done.gpuStartTime) * 1000)
        }
        buffer.commit()
    }

    private func record(gpuMs: Double) {
        Signposts.pipeline.emitEvent("previewFrame", "\(gpuMs, format: .fixed(precision: 2)) ms")
        let now = CACurrentMediaTime()
        let (stats, onStats): (PreviewStats?, (@Sendable (PreviewStats) -> Void)?) = state.withLock { s in
            s.frames += 1
            s.gpuTotal += gpuMs
            s.gpuMax = max(s.gpuMax, gpuMs)
            let elapsed = now - s.windowStart
            guard elapsed >= 1 else { return (nil, nil) }
            let out = PreviewStats(fps: Double(s.frames) / elapsed, gpuMs: s.gpuTotal / Double(s.frames), maxGpuMs: s.gpuMax)
            s.frames = 0; s.gpuTotal = 0; s.gpuMax = 0; s.windowStart = now
            return (out, s.onStats)
        }
        if let stats { onStats?(stats) }
    }
}

private let previewShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VOut { float4 position [[position]]; float2 uv; };

// zoom above 1 shrinks the image inside its quad.
// fit.xy scales the quad to fit the frame in the view; fit.z = 1 mirrors it; fit.w is its opacity.
vertex VOut previewVertex(uint vid [[vertex_id]], constant float4 &fit [[buffer(0)]],
                          constant float &zoom [[buffer(1)]]) {
    float2 corner = float2((vid & 1) ? 1.0 : -1.0, (vid & 2) ? -1.0 : 1.0);
    float2 uv = float2((vid & 1) ? 1.0 : 0.0, (vid & 2) ? 1.0 : 0.0);
    if (fit.z > 0.5) { uv.x = 1.0 - uv.x; }
    VOut o;
    o.position = float4(corner * fit.xy, 0.0, 1.0);
    o.uv = (uv - 0.5) * zoom + 0.5;
    return o;
}

// mask.xy is the view's size in pixels; mask.z is how far a reveal has spread, below 0 for none;
// mask.w is the share of the image feathered at its edges.
fragment half4 previewFragment(VOut in [[stage_in]], constant float4 &fit [[buffer(0)]],
                               constant float4 &mask [[buffer(1)]], texture2d<half> frame [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::mirrored_repeat);
    float alpha = fit.w;
    if (mask.z >= 0.0) {
        const float soft = 0.45;
        float r = length(in.position.xy - mask.xy * 0.5) / (length(mask.xy) * 0.5);
        float edge = mask.z * (1.0 + soft);
        alpha *= 1.0 - smoothstep(edge - soft, edge, r);
    }
    if (mask.w > 0.0) {
        float2 d = min(in.uv, 1.0 - in.uv);
        alpha *= smoothstep(0.0, mask.w, min(d.x, d.y));
    }
    // Past the image's edges its mirrored copy shows, more blurred the further out.
    float2 past = max(-in.uv, in.uv - 1.0);
    float out = max(past.x, past.y);
    if (out > 0.0) {
        half3 sum = half3(0.0);
        float radius = min(0.06, out * 0.5);
        for (int i = 0; i < 24; i++) {
            float a = float(i) * 2.39996;
            sum += frame.sample(s, in.uv + float2(cos(a), sin(a)) * radius * sqrt((float(i) + 0.5) / 24.0)).rgb;
        }
        return half4(sum / 24.0h, half(alpha));
    }
    return half4(frame.sample(s, in.uv).rgb, half(alpha));
}
"""
