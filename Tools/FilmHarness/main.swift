// Mac test harness: runs the same FilmEngine on a photo and writes JPEGs.
// swiftc -O someCamera/FilmShaders.swift someCamera/FilmParams.swift someCamera/FilmEngine.swift Tools/FilmHarness/main.swift -o filmtest
// ./filmtest photo.HEIC outdir
import Foundation
import CoreImage
import ImageIO

let args = CommandLine.arguments
let data = try Data(contentsOf: URL(fileURLWithPath: args[1]))
let outDir = URL(fileURLWithPath: args[2])
guard let photo = LoadedPhoto(data: data) else { fatalError("could not decode photo") }
print("own gain map:", photo.gain != nil, "params:", photo.gainParams, "size:", photo.image.extent.size)

let engine = try FilmEngine()
print("GPU:", engine.device.name)

// Reference: Apple's own HDR decode (works on the Mac, not in the simulator).
let src = CGImageSourceCreateWithData(data as CFData, nil)!
let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
let o = (props?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init) ?? .up
let refCG = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR] as CFDictionary)!
let ref = LoadedPhoto(image: CIImage(cgImage: refCG).oriented(o), expandedHDR: true)
let sdr = LoadedPhoto(image: CIImage(data: data, options: [.applyOrientationProperty: true])!)
let (fg, fp) = LoadedPhoto.isoGainMap(src, useMetadata: false)!
let fallback = LoadedPhoto(image: CIImage(data: data)!.oriented(o), gain: fg.oriented(o), gainParams: fp)
for (label, ph) in [("ours", photo), ("fallback", fallback), ("apple", ref), ("sdr", sdr)] {
    let s = try engine.inputStats(ph, maxEdge: 1400)
    print(String(format: "%@ input: mean %.4f  peak %.3f", label, s.mean, s.peak))
}

func write(_ img: CGImage, _ name: String) {
    let d = CGImageDestinationCreateWithURL(outDir.appendingPathComponent(name) as CFURL, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(d, img, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    CGImageDestinationFinalize(d)
}
func show(_ label: String, _ s: DevelopStats) {
    print(String(format: "%@: %dx%d  %.0f ms  %.1f µm/px  %.0f clouds/px  halo σ %.0f px  peak %.2f× white",
                 label, s.width, s.height, s.ms, s.pixelMicrons, s.cloudsPerPixel, s.halationPx, s.peak))
}

if let img = engine.previewOriginal(photo, maxEdge: 1400) { write(img, "original.jpg") }
for i in [1, 2, 5] {
    let s = Film.stocks[i]
    _ = try engine.develop(photo, s.params, maxEdge: 1400) // warm-up
    let (img, st) = try engine.develop(photo, s.params, maxEdge: 1400)
    show(s.name, st)
    write(img, "stock\(i).jpg")
}
let (img2, _) = try engine.develop(ref, Film.stocks[2].params, maxEdge: 1400)
write(img2, "night_apple.jpg")
let (_, st3) = try engine.develop(photo, Film.stocks[1].params, maxEdge: 8192)
show("Full size", st3)
let (_, st4) = try engine.develop(photo, Film.stocks[5].params, maxEdge: 8192)
show("Full size 8 mm", st4)
let (img5, _) = try engine.develop(photo, Film.stocks[2].params, maxEdge: 8192)
write(img5, "night_full.jpg")
