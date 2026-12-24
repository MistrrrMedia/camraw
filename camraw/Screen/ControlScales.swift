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

    /// White balance in 100 K steps.
    static let kelvin: [Double] = Array(stride(from: 2500.0, through: 10000, by: 100))

    /// Focus distances in metres; infinity last.
    static let focus: [(String, Double)] = [("10cm", 0.1), ("15cm", 0.15), ("20cm", 0.2), ("30cm", 0.3), ("50cm", 0.5),
                                            ("70cm", 0.7), ("1m", 1), ("1.5m", 1.5), ("2m", 2), ("3m", 3), ("5m", 5),
                                            ("10m", 10), ("∞", .infinity)]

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
        case .wb:
            let lo = lens?.minKelvin ?? 0, hi = lens?.maxKelvin ?? .infinity
            return kelvin.filter { $0 >= lo && $0 <= hi }.map { ScaleValue(label: "\(Int($0))K", value: $0) }
        case .focus:
            return focus.map { ScaleValue(label: $0.0, value: $0.1) }
        }
    }

    /// The default position for a tab: ISO 100, 1/125, 5500 K, ∞, clamped into the lens's list.
    static func defaultIndex(_ tab: ControlTab, in values: [ScaleValue]) -> Int {
        guard !values.isEmpty else { return 0 }
        if tab == .focus { return values.count - 1 }
        let target: Double = switch tab {
        case .iso: 100
        case .shutter: 1.0 / 125
        case .aperture: values[0].value
        case .wb: 5500
        case .focus: .infinity
        }
        return values.indices.min { abs(log(values[$0].value / target)) < abs(log(values[$1].value / target)) } ?? 0
    }
}
