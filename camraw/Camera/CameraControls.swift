import CoreGraphics
import Foundation

/// How the camera sets exposure (exposure › AUTO mode, MANUAL mode).
enum ExposureControl: Equatable, Sendable {
    /// The camera's metering, with compensation in ⅓ stops and the shutter never slower than the handheld limit.
    case auto(thirds: Int)
    /// Fixed values; a nil aperture is one the lens can't change.
    case manual(iso: Double, seconds: Double, aperture: Double?)
}

/// Everything the control row and the sun slider set. Kept across lenses; each lens clamps it to its own range.
struct CameraControls: Equatable, Sendable {
    var exposure = ExposureControl.auto(thirds: 0)
    /// Fixed white balance in kelvin; nil is auto.
    var kelvin: Double?
    /// Fixed focus by lens, 0 (nearest) to 1; nil is autofocus. A lens without a position goes on focusing by itself.
    var focus: [String: Double]?
}

/// What the sensor is using now.
struct ExposureReading: Equatable, Sendable {
    var iso: Double
    var seconds: Double
    var aperture: Double
    var kelvin: Double
}

enum ExposureProgram {
    /// The slowest standard speed at or above 1 ÷ the 35 mm equivalent focal length.
    static func handheldLimit(for lens: LensCapabilities) -> Double {
        let limit = 1 / max(lens.equivalentFocalLength, 1)
        let speeds = ControlScales.values(.shutter, for: lens).map(\.value)
        return speeds.last { $0 <= limit * 1.001 } ?? speeds.first ?? limit
    }

    /// Standard values for the same exposure: the lowest ISO that keeps the shutter at or above the handheld limit.
    static func settings(iso: Double, seconds: Double, on lens: LensCapabilities) -> (iso: Double, seconds: Double)? {
        let isos = ControlScales.values(.iso, for: lens).map(\.value)
        let speeds = ControlScales.values(.shutter, for: lens).map(\.value)
        guard let lowest = isos.first, iso > 0, seconds > 0 else { return nil }
        let light = iso * seconds, limit = handheldLimit(for: lens)
        guard let speed = nearest(light / lowest, in: speeds.filter { $0 <= limit }),
              let gain = nearest(light / speed, in: isos) else { return nil }
        return (gain, speed)
    }

    /// The closest value in stops.
    static func nearest(_ x: Double, in values: [Double]) -> Double? {
        values.min { abs(log($0 / x)) < abs(log($1 / x)) }
    }

    /// "+⅔", "−1⅓", "0".
    static func label(thirds: Int) -> String {
        guard thirds != 0 else { return "0" }
        let whole = abs(thirds) / 3, part = ["", "⅓", "⅔"][abs(thirds) % 3]
        return (thirds < 0 ? "−" : "+") + (whole > 0 ? String(whole) : "") + part
    }

    /// A point in the upright picture as the sensor's own coordinates: (0, 0) top left with the phone held landscape,
    /// before the preview's rotation (clockwise degrees) and mirroring.
    static func sensorPoint(_ p: CGPoint, rotation: Double, mirrored: Bool) -> CGPoint {
        let x = mirrored ? 1 - p.x : p.x
        return switch (Int(rotation.rounded()) % 360 + 360) % 360 {
        case 90: CGPoint(x: p.y, y: 1 - x)
        case 180: CGPoint(x: 1 - x, y: 1 - p.y)
        case 270: CGPoint(x: 1 - p.y, y: x)
        default: CGPoint(x: x, y: p.y)
        }
    }
}
