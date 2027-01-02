import CoreImage

/// What a photo looks like, very roughly: 12 by 12 patches of color. Two photos of one scene are close in it; one whose
/// sensor data iOS mixed up is not.
struct Looks {
    private var patches: [SIMD3<Float>] = []

    /// With `kelvin`, developed for that white balance instead of the one the DNG says it was shot with.
    init?(_ url: URL, kelvin: Float? = nil) {
        let side = 12
        guard let raw = CIRAWFilter(imageURL: url) else { return nil }
        if let kelvin { (raw.neutralTemperature, raw.neutralTint) = (kelvin, 0) }
        guard let image = raw.outputImage else { return nil }
        let small = image.transformed(by: CGAffineTransform(scaleX: 240 / image.extent.width, y: 240 / image.extent.height))
            .applyingFilter("CIBoxBlur", parameters: ["inputRadius": 10])
            .transformed(by: CGAffineTransform(scaleX: Double(side) / 240, y: Double(side) / 240))
        var rgba = [Float](repeating: 0, count: side * side * 4)
        CIContext().render(small, toBitmap: &rgba, rowBytes: side * 16, bounds: CGRect(x: 0, y: 0, width: side, height: side),
                           format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        patches = (0..<side * side).map { SIMD3(rgba[$0 * 4], rgba[$0 * 4 + 1], rgba[$0 * 4 + 2]) }
        let mean = max(patches.reduce(0) { $0 + $1.sum() } / Float(patches.count * 3), 1e-6)
        patches = patches.map { $0 / mean }
    }

    /// 0 for the same picture, whatever its brightness.
    func difference(_ other: Looks) -> Float {
        zip(patches, other.patches).reduce(0) { let d = $1.0 - $1.1; return $0 + (abs(d.x) + abs(d.y) + abs(d.z)) / 3 } / Float(patches.count)
    }
}
