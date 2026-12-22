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

    private struct State {
        var pipeline: MTLRenderPipelineState?
        var drawableSize: CGSize = .zero
        var frames = 0
        var gpuTotal = 0.0
        var gpuMax = 0.0
        var windowStart = CACurrentMediaTime()
        var onStats: (@Sendable (PreviewStats) -> Void)?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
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
                let pipeline = try device.makeRenderPipelineState(descriptor: d)
                self?.state.withLock { $0.pipeline = pipeline }
            } catch {
                Logger(subsystem: "someCamera", category: "preview").error("Preview shader failed: \(error)")
            }
        }
    }

    func consume(_ pixelBuffer: CVPixelBuffer, mirrored: Bool) {
        let (pipeline, size) = state.withLock { ($0.pipeline, $0.drawableSize) }
        guard let pipeline, let commandQueue, let textureCache, size.width > 0 else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)

        var cvTexture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pixelBuffer, nil, .bgra8Unorm, width, height, 0, &cvTexture)
        guard let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture),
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
        let frameAspect = Float(width) / Float(height), viewAspect = Float(size.width / size.height)
        let ratio = frameAspect / viewAspect
        let flip: Float = mirrored ? 1 : 0
        var fit = abs(ratio - 1) < 0.02 ? SIMD4<Float>(1, 1, flip, 0)
            : ratio > 1 ? SIMD4<Float>(1, 1 / ratio, flip, 0) : SIMD4<Float>(ratio, 1, flip, 0)
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&fit, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        buffer.present(drawable)
        buffer.addCompletedHandler { [weak self] done in
            _ = cvTexture // keep the camera buffer alive until the GPU is done with it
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

// fit.xy scales the quad to fit the frame in the view; fit.z = 1 mirrors it.
vertex VOut previewVertex(uint vid [[vertex_id]], constant float4 &fit [[buffer(0)]]) {
    float2 corner = float2((vid & 1) ? 1.0 : -1.0, (vid & 2) ? -1.0 : 1.0);
    float2 uv = float2((vid & 1) ? 1.0 : 0.0, (vid & 2) ? 1.0 : 0.0);
    if (fit.z > 0.5) { uv.x = 1.0 - uv.x; }
    VOut o;
    o.position = float4(corner * fit.xy, 0.0, 1.0);
    o.uv = uv;
    return o;
}

fragment half4 previewFragment(VOut in [[stage_in]], texture2d<half> frame [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return frame.sample(s, in.uv);
}
"""
