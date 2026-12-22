import Foundation
import Metal
import MetalPerformanceShaders
import CoreImage
import ImageIO

/// A decoded photo: the SDR base image plus, when present, the ISO 21496-1 gain map that FilmEngine applies itself.
/// Applying it ourselves keeps real highlight values on any device: ImageIO's and CoreImage's own HDR decodes
/// depend on the display's headroom and on float surfaces the simulator can't create.
struct LoadedPhoto {
    let id = UUID()
    let image: CIImage
    /// Gain map, oriented like `image`, holding the raw encoded 0...1 values (not colour managed).
    var gain: CIImage? = nil
    /// Per channel r,g,b: log2 min[3], log2 max[3], gamma[3], base offset[3], alternate offset[3].
    var gainParams: [Float] = []
    /// Fallback for gain maps we don't parse: CoreImage already expanded `image`.
    var expandedHDR = false

    var hasGainMap: Bool { gain != nil || expandedHDR }
}

extension LoadedPhoto {
    init?(data: Data) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let o = (props?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init) ?? .up
        if let (g, prm) = Self.isoGainMap(src), let base = CIImage(data: data) {
            self.init(image: base.oriented(o), gain: g.oriented(o), gainParams: prm)
            return
        }
        let legacy = CIImage(data: data, options: [.auxiliaryHDRGainMap: true]) != nil
        guard let img = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: legacy]) else { return nil }
        self.init(image: img, expandedHDR: legacy)
    }

    /// Reads the single-channel 8-bit ISO gain map and its metadata straight from ImageIO.
    /// Some ImageIO builds (the iOS simulator's) return the map without its metadata; then the headroom from
    /// Apple's older HDRGainMap record gives the maximum gain, with gamma 1 and no offsets.
    static func isoGainMap(_ src: CGImageSource, useMetadata: Bool = true) -> (CIImage, [Float])? {
        guard let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) as? [String: Any],
              let data = info[kCGImageAuxiliaryDataInfoData as String] as? Data,
              let desc = info[kCGImageAuxiliaryDataInfoDataDescription as String] as? [String: Any],
              let w = desc["Width"] as? Int, let h = desc["Height"] as? Int, let bpr = desc["BytesPerRow"] as? Int,
              (desc["PixelFormat"] as? UInt32) == 0x4C30_3038 // 'L008': one 8-bit channel
        else { return nil }
        let img = CIImage(bitmapData: data, bytesPerRow: bpr, size: CGSize(width: w, height: h), format: .L8, colorSpace: nil)
        guard useMetadata, let meta = info[kCGImageAuxiliaryDataInfoMetadata as String] else {
            guard let head = legacyHeadroom(src), head > 1 else { return nil }
            let mx = log2f(head)
            return (img, [0, 0, 0, mx, mx, mx, 1, 1, 1, 0, 0, 0, 0, 0, 0])
        }

        // Walk the XMP tree: every leaf under ChannelMetadata[i] becomes channel i's name -> value.
        var channels: [[String: Float]] = []
        func leaves(_ v: Any, _ d: inout [String: Float]) {
            let cf = v as CFTypeRef
            if CFGetTypeID(cf) == CGImageMetadataTagGetTypeID() {
                let t = cf as! CGImageMetadataTag
                guard let val = CGImageMetadataTagCopyValue(t) else { return }
                if CFGetTypeID(val) == CFStringGetTypeID(), let n = CGImageMetadataTagCopyName(t) as String?,
                   let f = Float(val as! String) { d[n] = f } else { leaves(val, &d) }
            } else if let a = v as? [Any] { a.forEach { leaves($0, &d) } }
            else if let m = v as? [String: Any] { m.values.forEach { leaves($0, &d) } }
        }
        let tags = CGImageMetadataCopyTags(meta as! CGImageMetadata) as? [CGImageMetadataTag] ?? []
        for t in tags where (CGImageMetadataTagCopyName(t) as String?) == "ChannelMetadata" {
            for ch in (CGImageMetadataTagCopyValue(t) as? [Any]) ?? [] { var d: [String: Float] = [:]; leaves(ch, &d); channels.append(d) }
        }
        guard !channels.isEmpty, channels.allSatisfy({ $0["GainMapMax"] != nil }) else { return nil }
        let pick = { (k: String, def: Float) in (0..<3).map { channels[min($0, channels.count - 1)][k] ?? def } }
        let prm = pick("GainMapMin", 0) + pick("GainMapMax", 0) + pick("Gamma", 1) + pick("BaseOffset", 0) + pick("AlternateOffset", 0)
        return (img, prm)
    }

    /// HDRGainMapHeadroom from Apple's pre-ISO gain map record: the largest linear boost in the map.
    static func legacyHeadroom(_ src: CGImageSource) -> Float? {
        guard let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap) as? [String: Any],
              let meta = info[kCGImageAuxiliaryDataInfoMetadata as String] else { return nil }
        let tags = CGImageMetadataCopyTags(meta as! CGImageMetadata) as? [CGImageMetadataTag] ?? []
        for t in tags where (CGImageMetadataTagCopyName(t) as String?) == "HDRGainMapHeadroom" {
            if let v = CGImageMetadataTagCopyValue(t), CFGetTypeID(v) == CFStringGetTypeID() { return Float(v as! String) }
        }
        return nil
    }
}

struct DevelopStats {
    var ms = 0.0, pixelMicrons = 0.0, cloudsPerPixel = 0.0, halationPx = 0.0
    var peak: Float = 1
    var width = 0, height = 0
}

enum FilmError: Error { case noMetal, encode }

/// Not thread-safe on its own: DarkroomModel only calls it from one serial queue.
final class FilmEngine: @unchecked Sendable {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let ci: CIContext
    private let pGain, pExpose, pHal, pNoise, pDevelop, pPrint: MTLComputePipelineState
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    private let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
    private var cached: (id: UUID, edge: Int, tex: MTLTexture)?

    /// Crystal populations: relative sensitivity, share of silver, dye-cloud diameter in µm at ISO 100.
    static let pops: [(s: Double, w: Double, d: Double)] = [(1, 0.5, 2.5), (4, 0.32, 4), (16, 0.18, 6.5)]
    static let haloMicrons = 350.0, irrMicrons = 6.0, emulsionDepth = 80.0

    init() throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { throw FilmError.noMetal }
        device = d
        queue = q
        let lib = try d.makeLibrary(source: filmShaderSource, options: nil)
        func make(_ n: String) throws -> MTLComputePipelineState { try d.makeComputePipelineState(function: lib.makeFunction(name: n)!) }
        pGain = try make("applygain"); pExpose = try make("expose"); pHal = try make("halsrc"); pNoise = try make("noise")
        pDevelop = try make("develop"); pPrint = try make("printk")
        let lin = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        ci = CIContext(mtlDevice: d, options: [.workingColorSpace: lin, .workingFormat: CIFormat.RGBAh, .cacheIntermediates: false])
    }

    // MARK: helpers

    private func tex(_ w: Int, _ h: Int, _ f: MTLPixelFormat, readable: Bool = false) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        #if os(macOS)
        d.storageMode = readable ? .managed : .private
        #else
        d.storageMode = readable ? .shared : .private
        #endif
        return device.makeTexture(descriptor: d)!
    }

    private func run(_ cb: MTLCommandBuffer, _ ps: MTLComputePipelineState, _ w: Int, _ h: Int, _ t: [MTLTexture], _ p: [Float]) {
        let e = cb.makeComputeCommandEncoder()!
        for (i, x) in t.enumerated() { e.setTexture(x, index: i) }
        var q = p.isEmpty ? [0] : p
        e.setBytes(&q, length: q.count * 4, index: 0)
        e.setComputePipelineState(ps)
        let tw = ps.threadExecutionWidth, th = max(1, ps.maxTotalThreadsPerThreadgroup / tw)
        e.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        e.endEncoding()
    }

    private func sync(_ cb: MTLCommandBuffer, _ r: [MTLResource]) {
        #if os(macOS)
        let b = cb.makeBlitCommandEncoder()!
        r.forEach { b.synchronize(resource: $0) }
        b.endEncoding()
        #endif
    }

    /// Working size for a photo: long edge capped at maxEdge.
    private func size(_ photo: LoadedPhoto, maxEdge: Int) -> (Int, Int) {
        let e = photo.image.extent
        let s = min(1, Double(maxEdge) / Double(max(e.width, e.height)))
        return (max(1, Int((e.width * s).rounded())), max(1, Int((e.height * s).rounded())))
    }

    /// Resamples any image (base or the smaller gain map) onto exactly w×h with its origin at 0,0.
    private func fit(_ img: CIImage, _ w: Int, _ h: Int) -> CIImage {
        let e = img.extent
        let sx = Double(w) / e.width, sy = Double(h) / e.height
        return img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: sx, kCIInputAspectRatioKey: sy / sx])
            .cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
    }

    /// Renders into a float texture. Metal's origin is top-left and CoreImage's bottom-left, so flip.
    private func render(_ img: CIImage, _ t: MTLTexture, _ cb: MTLCommandBuffer) {
        let h = CGFloat(t.height)
        let flipped = img.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -h))
        ci.render(flipped, to: t, commandBuffer: cb, bounds: CGRect(x: 0, y: 0, width: CGFloat(t.width), height: h), colorSpace: linear)
    }

    /// Linear-light input texture at the working size (gain map applied), cached so slider moves skip decoding.
    private func input(_ photo: LoadedPhoto, maxEdge: Int) throws -> MTLTexture {
        if let c = cached, c.id == photo.id, c.edge == maxEdge { return c.tex }
        let (w, h) = size(photo, maxEdge: maxEdge)
        let base = tex(w, h, .rgba16Float)
        guard let cb = queue.makeCommandBuffer() else { throw FilmError.encode }
        render(fit(photo.image, w, h), base, cb)
        var t = base
        if let g = photo.gain {
            let gm = tex(w, h, .rgba16Float), hdr = tex(w, h, .rgba16Float)
            render(fit(g, w, h), gm, cb)
            run(cb, pGain, w, h, [base, gm, hdr], photo.gainParams)
            t = hdr
        }
        cb.commit(); cb.waitUntilCompleted()
        if let e = cb.error { throw e }
        cached = (photo.id, maxEdge, t)
        return t
    }

    /// Mean and peak of the linear input, to check HDR decoding.
    func inputStats(_ photo: LoadedPhoto, maxEdge: Int) throws -> (mean: Float, peak: Float) {
        let src = try input(photo, maxEdge: maxEdge)
        let mean = tex(1, 1, .rgba32Float, readable: true), mm = tex(2, 1, .rgba32Float, readable: true)
        guard let cb = queue.makeCommandBuffer() else { throw FilmError.encode }
        MPSImageStatisticsMean(device: device).encode(commandBuffer: cb, sourceTexture: src, destinationTexture: mean)
        MPSImageStatisticsMinAndMax(device: device).encode(commandBuffer: cb, sourceTexture: src, destinationTexture: mm)
        sync(cb, [mean, mm])
        cb.commit(); cb.waitUntilCompleted()
        var m = [Float](repeating: 0, count: 4), pk = [Float](repeating: 0, count: 8)
        mean.getBytes(&m, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        mm.getBytes(&pk, bytesPerRow: 32, from: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0)
        return ((m[0] + m[1] + m[2]) / 3, max(pk[4], pk[5], pk[6]))
    }

    /// The untouched SDR photo at preview size, for before/after.
    func previewOriginal(_ photo: LoadedPhoto, maxEdge: Int) -> CGImage? {
        let (w, h) = size(photo, maxEdge: maxEdge)
        let img = fit(photo.image, w, h)
        return ci.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: p3)
    }

    // MARK: develop

    func develop(_ photo: LoadedPhoto, _ p: FilmParams, maxEdge: Int) throws -> (CGImage, DevelopStats) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let src = try input(photo, maxEdge: maxEdge)
        let W = src.width, H = src.height

        // Physical scale: how many µm of film one pixel covers decides grain and halation size.
        let pix = Film.formats[p.fmt].mm * 1000 / Double(max(W, H))
        let gs = (Double(Film.isos[p.iso]) / 100).squareRoot()
        let N = Self.pops.map { $0.w * pix * pix * Self.emulsionDepth / (Double.pi * pow($0.d * gs / 2, 2)) }
        let sg = 3 * gs / pix
        let noiseScale = sg >= 0.4 ? max(1, (4 * Double.pi * sg * sg).squareRoot()) : 1
        let haloSigma = Self.haloMicrons / pix
        let K = 1.68 / (0.18 * 4)
        let hl = photo.hasGainMap ? 0 : p.hl
        let prm: [Float] = [p.ev, p.vig, hl, p.hal, p.grain, p.sat, 0, 0, 0, K, N[0], N[1], N[2], noiseScale].map { Float($0) }

        let lay = tex(W, H, .rgba16Float), lay2 = tex(W, H, .rgba16Float)
        let nz = tex(W, H, .rgba16Float), nz2 = tex(W, H, .rgba16Float), lt = tex(W, H, .rgba16Float)
        // Halation at full resolution: every bright pixel spreads its own glow, so thin highlights
        // (blind slats, specular glints) keep their halo shape instead of a smeared block average.
        let hs = tex(W, H, .r16Float), hs2 = tex(W, H, .r16Float)
        let mean = tex(1, 1, .rgba32Float, readable: true), peak = tex(2, 1, .rgba32Float, readable: true)

        guard let cb = queue.makeCommandBuffer() else { throw FilmError.encode }
        MPSImageStatisticsMinAndMax(device: device).encode(commandBuffer: cb, sourceTexture: src, destinationTexture: peak)
        run(cb, pExpose, W, H, [src, lay], prm)
        var layers = lay
        let irr = Self.irrMicrons / pix
        if irr >= 0.4 {
            MPSImageGaussianBlur(device: device, sigma: Float(irr)).encode(commandBuffer: cb, sourceTexture: lay, destinationTexture: lay2)
            layers = lay2
        }
        run(cb, pHal, W, H, [layers, hs], [])
        MPSImageGaussianBlur(device: device, sigma: Float(max(0.5, haloSigma))).encode(commandBuffer: cb, sourceTexture: hs, destinationTexture: hs2)
        run(cb, pNoise, W, H, [nz], [Float(bitPattern: p.seed)])
        var noiseTex = nz
        if sg >= 0.4 {
            MPSImageGaussianBlur(device: device, sigma: Float(sg)).encode(commandBuffer: cb, sourceTexture: nz, destinationTexture: nz2)
            noiseTex = nz2
        }
        run(cb, pDevelop, W, H, [layers, hs2, noiseTex, lt], prm)
        MPSImageStatisticsMean(device: device).encode(commandBuffer: cb, sourceTexture: lt, destinationTexture: mean)
        sync(cb, [mean, peak])
        cb.commit(); cb.waitUntilCompleted()
        if let e = cb.error { throw e }

        var m = [Float](repeating: 0, count: 4)
        mean.getBytes(&m, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        var pk = [Float](repeating: 0, count: 8)
        peak.getBytes(&pk, bytesPerRow: 32, from: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0)

        // Printer lights, metered like a lab: partly neutralise casts, then the user's warmth and brightness.
        let mr = Double(m[0]), mg = Double(m[1]), mb = Double(m[2]), ma = (mr + mg + mb) / 3, bal = 0.75
        let gam = 1.7 * p.con, o = 0.275 / gam
        let lights = [
            -(ma + bal * (mr - ma)) - p.warm * 0.08 - p.pb * 0.3,
            -(ma + bal * (mg - ma)) - p.pb * 0.3,
            -(ma + bal * (mb - ma)) + p.warm * 0.08 - p.pb * 0.3,
        ]
        let out = tex(W, H, .rgba8Unorm, readable: true)
        guard let cb2 = queue.makeCommandBuffer() else { throw FilmError.encode }
        run(cb2, pPrint, W, H, [lt, out], (lights + [gam, o]).map { Float($0) })
        sync(cb2, [out])
        cb2.commit(); cb2.waitUntilCompleted()
        if let e = cb2.error { throw e }

        var bytes = Data(count: W * H * 4)
        bytes.withUnsafeMutableBytes { out.getBytes($0.baseAddress!, bytesPerRow: W * 4, from: MTLRegionMake2D(0, 0, W, H), mipmapLevel: 0) }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let cg = CGImage(width: W, height: H, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: W * 4, space: p3,
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw FilmError.encode }

        let st = DevelopStats(ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000, pixelMicrons: pix, cloudsPerPixel: N.reduce(0, +),
                              halationPx: haloSigma, peak: max(pk[4], pk[5], pk[6]), width: W, height: H)
        return (cg, st)
    }
}
