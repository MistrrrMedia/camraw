import Foundation

/// A value tab in the control row, in its fixed order (layout › MANUAL controls only).
enum ControlTab: String, CaseIterable, Identifiable, Sendable {
    case iso, shutter, aperture, wb, focus
    var id: String { rawValue }
    var label: String {
        switch self {
        case .iso: "ISO"
        case .shutter: "SHUTTER"
        case .aperture: "APERTURE"
        case .wb: "WB"
        case .focus: "FOCUS"
        }
    }
}

/// One settable value: what the strip shows and the number behind it.
struct ScaleValue: Equatable, Sendable {
    var label: String
    var value: Double
}

/// Standard photographic scales (exposure › Standard values only), cut to what a lens can set.
enum ControlScales {
    /// ISO in ⅓ stops.
    static let iso: [Double] = [16, 20, 25, 32, 40, 50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800,
                                1000, 1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000, 10000, 12800]

    /// Shutter speeds in ⅓ stops, fastest first, as (label, seconds).
    static let shutter: [(String, Double)] = {
        // Under a second every speed is a fraction (1/2.5, not 0.4"); from 1" up, seconds.
        let fractions: [Double] = [8000, 6400, 5000, 4000, 3200, 2500, 2000, 1600, 1250, 1000, 800, 640, 500, 400, 320,
                                   250, 200, 160, 125, 100, 80, 60, 50, 40, 30, 25, 20, 15, 13, 10, 8, 6, 5, 4, 3,
                                   2.5, 2, 1.6, 1.3]
        let seconds: [Double] = [1, 1.3, 1.6, 2, 2.5, 3.2, 4, 5, 6, 8, 10, 13, 15, 20, 25, 30]
        return fractions.map { ("1/" + short($0), 1 / $0) } + seconds.map { (short($0) + "\"", $0) }
    }()

    private static func short(_ x: Double) -> String {
        x == x.rounded() ? String(Int(x)) : String(format: "%.1f", x)
    }

    /// f-numbers in ⅓ stops.
    static let aperture: [Double] = [1, 1.1, 1.2, 1.4, 1.6, 1.8, 2, 2.2, 2.5, 2.8, 3.2, 3.5, 4, 4.5, 5, 5.6, 6.3, 7.1,
                                     8, 9, 10, 11, 13, 14, 16]

    /// The white balances on offer.
    static let kelvin = 2500.0...10000

    /// Covers rounding only: every value shown is one the lens accepts.
    private static let slack = 1.001

    static func values(_ tab: ControlTab, for lens: LensCapabilities?) -> [ScaleValue] {
        switch tab {
        case .iso:
            let all = iso.map { ScaleValue(label: String(Int($0)), value: $0) }
            guard let lens else { return all }
            return all.filter { $0.value * slack >= Double(lens.minISO) && $0.value <= Double(lens.maxISO) * slack }
        case .shutter:
            let all = shutter.map { ScaleValue(label: $0.0, value: $0.1) }
            guard let lens else { return all }
            return all.filter { $0.value * slack >= lens.minExposureSeconds && $0.value <= lens.maxExposureSeconds * slack }
        case .aperture:
            guard let lens, lens.hasVariableAperture, let lo = lens.minAperture, let hi = lens.maxAperture else { return [] }
            // f-numbers move as the square root of light, so a sixth of a stop is 2^(1/12).
            let s = pow(2, 1.0 / 12)
            return aperture.filter { $0 * s >= Double(lo) && $0 <= Double(hi) * s }
                .map { ScaleValue(label: "ƒ/" + short($0), value: $0) }
        case .wb, .focus:
            return []
        }
    }

    /// The default position for a tab: ISO 100, 1/125, clamped into the lens's list.
    static func defaultIndex(_ tab: ControlTab, in values: [ScaleValue]) -> Int {
        guard !values.isEmpty else { return 0 }
        let target: Double = switch tab {
        case .iso: 100
        case .shutter: 1.0 / 125
        case .aperture: values[0].value
        case .wb, .focus: values[0].value
        }
        return values.indices.min { abs(log(values[$0].value / target)) < abs(log(values[$1].value / target)) } ?? 0
    }

    // MARK: rulers (layout › WB and FOCUS rulers)

    static func isRuler(_ tab: ControlTab) -> Bool { tab == .wb || tab == .focus }

    /// What a ruler runs over: kelvin, or lens position from nearest (0) to farthest (1). iOS gives no distances
    /// (focus › Focus modes).
    static func range(_ tab: ControlTab, for lens: LensCapabilities?) -> ClosedRange<Double>? {
        switch tab {
        case .wb:
            let lo = max(kelvin.lowerBound, lens?.minKelvin ?? 0), hi = min(kelvin.upperBound, lens?.maxKelvin ?? .infinity)
            return lo < hi ? lo...hi : nil
        case .focus:
            return lens?.setsFocus == false ? nil : 0...1
        default:
            return nil
        }
    }

    /// The value at a place along a ruler, 0 to 1. Kelvin runs evenly in mired (1/K), as the eye sees it.
    static func value(_ tab: ControlTab, at place: Double, in range: ClosedRange<Double>) -> Double {
        let p = min(max(place, 0), 1), lo = range.lowerBound, hi = range.upperBound
        guard tab == .wb else { return lo + (hi - lo) * p }
        return min(max(1 / (1 / lo + (1 / hi - 1 / lo) * p), lo), hi)
    }

    static func place(_ tab: ControlTab, of value: Double, in range: ClosedRange<Double>) -> Double {
        let lo = range.lowerBound, hi = range.upperBound, v = min(max(value, lo), hi)
        return tab == .wb ? (1 / v - 1 / lo) / (1 / hi - 1 / lo) : (v - lo) / (hi - lo)
    }
}
