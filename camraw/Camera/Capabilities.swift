import Foundation

enum LensPosition: String, Codable, Sendable {
    case back, front
}

enum CaptureKind: String, Codable, Sendable, CaseIterable {
    case bayer, proRAW
    /// Apple's finished photo, with Smart HDR and Deep Fusion.
    case processed
}

struct PhotoDimensions: Codable, Sendable, Hashable {
    var width: Int32
    var height: Int32
    var pixels: Int64 { Int64(width) * Int64(height) }
}

/// What one camera can do, recorded once at launch.
struct LensCapabilities: Codable, Sendable, Hashable, Identifiable {
    var id: String
    var position: LensPosition
    var deviceType: String
    var name: String
    /// Horizontal field of view of the format used for photos, in degrees.
    var fieldOfView: Float
    /// 35 mm equivalent focal length, worked out from `fieldOfView`. The real focal length in
    /// millimetres is not exposed before capture; it is in each photo's EXIF.
    var equivalentFocalLength: Double
    /// Apple's zoom for this lens as the Camera app labels it (0.5, 1, 5), from the back virtual camera's
    /// switch-over factors times its display multiplier. Nil for front lenses and phones with one back lens.
    var zoomFactor: Double? = nil
    var aperture: Float
    /// The photo format's aperture range (iOS 27). Nil in tables probed before it was recorded.
    var minAperture: Float? = nil
    var maxAperture: Float? = nil
    var hasFlash: Bool
    var minISO: Float
    var maxISO: Float
    var minExposureSeconds: Double
    var maxExposureSeconds: Double
    /// The white balances, on the 100 K scale, whose gains the lens can reach. Nil in tables probed before.
    var minKelvin: Double? = nil
    var maxKelvin: Double? = nil
    /// False for a lens with fixed focus. Nil in tables probed before.
    var setsFocus: Bool? = nil
    var maxPreviewFrameRate: Double
    var maxPhotoDimensions: [PhotoDimensions]
    var bayerRAWFormats: [UInt32]
    var proRAWFormats: [UInt32]

    var supportsBayerRAW: Bool { !bayerRAWFormats.isEmpty }

    /// True where the lens's f-number can be set: its range spans more than a sixth of a stop.
    var hasVariableAperture: Bool {
        guard let lo = minAperture, let hi = maxAperture, lo > 0 else { return false }
        return hi / lo > pow(2, 1.0 / 12)
    }

    var supportsProRAW: Bool { !proRAWFormats.isEmpty }
    /// True for the square front sensor (iPhone 18 Pro and iPhone Air), which gets the front aspect button.
    var hasSquareSensor: Bool { maxPhotoDimensions.contains { $0.width == $0.height } }
    var supportsRAW: Bool { supportsBayerRAW || supportsProRAW }
    func supports(_ kind: CaptureKind) -> Bool {
        switch kind {
        case .bayer: supportsBayerRAW
        case .proRAW: supportsProRAW
        case .processed: true
        }
    }

    /// 35 mm equivalent from the horizontal field of view of a 4:3 frame, matched on the diagonal
    /// (43.27 mm for 36 × 24 mm film).
    static func equivalentFocalLength(horizontalFieldOfView degrees: Float) -> Double {
        let half = Double(degrees) * .pi / 360
        guard half > 0 else { return 0 }
        return 43.27 / (2 * 1.25 * tan(half))
    }
}

/// The capability table: built once, then read with dictionary lookups.
struct CameraCapabilities: Codable, Sendable {
    var model: String
    var systemVersion: String
    /// Back lenses from widest to longest, then front lenses.
    let lenses: [LensCapabilities]
    private let index: [String: Int]

    init(model: String, systemVersion: String, lenses: [LensCapabilities]) {
        self.model = model
        self.systemVersion = systemVersion
        self.lenses = lenses.sorted {
            if $0.position != $1.position { return $0.position == .back }
            return $0.equivalentFocalLength < $1.equivalentFocalLength
        }
        index = Dictionary(uniqueKeysWithValues: self.lenses.enumerated().map { ($1.id, $0) })
    }

    private enum CodingKeys: String, CodingKey { case model, systemVersion, lenses }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(model: try c.decode(String.self, forKey: .model),
                  systemVersion: try c.decode(String.self, forKey: .systemVersion),
                  lenses: try c.decode([LensCapabilities].self, forKey: .lenses))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(model, forKey: .model)
        try c.encode(systemVersion, forKey: .systemVersion)
        try c.encode(lenses, forKey: .lenses)
    }

    subscript(id: String) -> LensCapabilities? { index[id].map { lenses[$0] } }

    var backLenses: [LensCapabilities] { lenses.filter { $0.position == .back } }
    var frontLens: LensCapabilities? { lenses.first { $0.position == .front } }

    /// The 1× lens: the back wide-angle camera, else the first back lens.
    var mainLens: LensCapabilities? {
        backLenses.first { $0.deviceType == "AVCaptureDeviceTypeBuiltInWideAngleCamera" } ?? backLenses.first ?? lenses.first
    }

    /// Zoom label relative to the main lens, e.g. "0.5×", "1×", "4×".
    func label(for lens: LensCapabilities) -> String {
        guard lens.position == .back, let main = mainLens, main.equivalentFocalLength > 0 else { return "Front" }
        // Prefer Apple's own zoom: the field of view is the video crop, which reads 0.6× for a 0.5× ultra wide.
        let zoom = lens.zoomFactor ?? lens.equivalentFocalLength / main.equivalentFocalLength
        let rounded = zoom < 1 ? (zoom * 10).rounded() / 10 : zoom.rounded()
        let text = rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
        return text + "×"
    }

    func json() -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? String(decoding: e.encode(self), as: UTF8.self)) ?? "{}"
    }

    static func fixture(named name: String, in bundle: Bundle = .main) throws -> CameraCapabilities {
        guard let url = bundle.url(forResource: name, withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: name + ".json"])
        }
        return try JSONDecoder().decode(CameraCapabilities.self, from: Data(contentsOf: url))
    }
}
