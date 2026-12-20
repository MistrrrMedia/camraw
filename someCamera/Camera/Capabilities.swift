import Foundation

enum LensPosition: String, Codable, Sendable {
    case back, front
}

enum RawKind: String, Codable, Sendable, CaseIterable {
    case bayer, proRAW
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
    var aperture: Float
    var hasFlash: Bool
    var minISO: Float
    var maxISO: Float
    var minExposureSeconds: Double
    var maxExposureSeconds: Double
    var maxPreviewFrameRate: Double
    var maxPhotoDimensions: [PhotoDimensions]
    var bayerRAWFormats: [UInt32]
    var proRAWFormats: [UInt32]

    var supportsBayerRAW: Bool { !bayerRAWFormats.isEmpty }
    var supportsProRAW: Bool { !proRAWFormats.isEmpty }
    func supports(_ kind: RawKind) -> Bool { kind == .bayer ? supportsBayerRAW : supportsProRAW }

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
        let zoom = lens.equivalentFocalLength / main.equivalentFocalLength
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

/// A camera format reduced to what the format choice needs, so the choice can be tested without hardware.
struct FormatSummary: Equatable {
    var videoWidth: Int32
    var videoHeight: Int32
    var maxFrameRate: Double
    var maxPhotoPixels: Int64

    var isFourThree: Bool { Int64(videoWidth) * 3 == Int64(videoHeight) * 4 }

    /// Picks the format for photos plus preview: 4:3 only, the largest photo, then 60 fps if any format
    /// has it, then the smallest video frame (cheapest preview).
    static func best(_ formats: [FormatSummary]) -> Int? {
        let candidates = formats.indices.filter { formats[$0].isFourThree }
        guard let maxPhoto = candidates.map({ formats[$0].maxPhotoPixels }).max() else { return nil }
        let largest = candidates.filter { formats[$0].maxPhotoPixels == maxPhoto }
        let fast = largest.filter { formats[$0].maxFrameRate >= 60 }
        let pool = fast.isEmpty ? largest : fast
        return pool.min {
            let a = formats[$0], b = formats[$1]
            return Int64(a.videoWidth) * Int64(a.videoHeight) < Int64(b.videoWidth) * Int64(b.videoHeight)
        }
    }
}
