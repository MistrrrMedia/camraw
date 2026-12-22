import Foundation

struct FilmParams: Codable, Equatable {
    var iso = 5, fmt = 1
    var ev = 0.0, pb = 0.0, grain = 1.0, hal = 0.08, sat = 0.25, con = 1.0, warm = 0.1, vig = 0.2, hl = 3.0
    var seed: UInt32 = 7
}

struct Stock: Identifiable {
    let name: String
    let params: FilmParams
    var id: String { name }
}

struct SliderSpec: Identifiable {
    let name: String
    let key: WritableKeyPath<FilmParams, Double>
    let range: ClosedRange<Double>
    let step: Double
    let stops: Bool
    var id: String { name }

    func label(_ v: Double) -> String {
        stops ? String(format: "%+.1f st", v) : String(format: "%.2f", v)
    }
}

enum Film {
    static let isos = [25, 50, 100, 160, 200, 400, 800, 1600, 3200]

    /// Long edge of the frame in millimetres: sets how big grain and halation are per pixel.
    static let formats: [(name: String, mm: Double)] = [
        ("120 medium format", 56), ("35 mm", 36), ("Half frame", 18), ("Super 8", 5.79), ("Regular 8 mm", 4.8),
    ]

    static let stocks: [Stock] = [
        Stock(name: "Portrait 160", params: .init(iso: 3, fmt: 1, ev: 0.3, pb: 0, grain: 1, hal: 0.05, sat: 0.12, con: 0.9, warm: 0.25, vig: 0.15, hl: 2)),
        Stock(name: "Street 400", params: .init(iso: 5, fmt: 1, ev: 0, pb: 0, grain: 1, hal: 0.08, sat: 0.25, con: 1, warm: 0.1, vig: 0.2, hl: 3)),
        Stock(name: "Night 800", params: .init(iso: 6, fmt: 1, ev: 0, pb: 0.2, grain: 1, hal: 0.4, sat: 0.3, con: 1.05, warm: -0.25, vig: 0.2, hl: 5)),
        Stock(name: "Slide 100", params: .init(iso: 2, fmt: 1, ev: -0.3, pb: -0.2, grain: 0.8, hal: 0.04, sat: 0.5, con: 1.4, warm: 0, vig: 0.3, hl: 2)),
        Stock(name: "Medium format 400", params: .init(iso: 5, fmt: 0, ev: 0.3, pb: 0, grain: 1, hal: 0.06, sat: 0.2, con: 0.95, warm: 0.15, vig: 0.25, hl: 3)),
        Stock(name: "Home movie 8 mm", params: .init(iso: 4, fmt: 4, ev: 0, pb: 0.1, grain: 1.1, hal: 0.12, sat: 0.3, con: 1.15, warm: 0.3, vig: 0.45, hl: 3)),
    ]

    static let sliders: [SliderSpec] = [
        SliderSpec(name: "Camera exposure", key: \.ev, range: -3...3, step: 0.1, stops: true),
        SliderSpec(name: "Print brightness", key: \.pb, range: -2...2, step: 0.1, stops: true),
        SliderSpec(name: "Grain amount", key: \.grain, range: 0...2, step: 0.05, stops: false),
        SliderSpec(name: "Halation", key: \.hal, range: 0...0.6, step: 0.01, stops: false),
        SliderSpec(name: "Colour separation", key: \.sat, range: 0...0.6, step: 0.01, stops: false),
        SliderSpec(name: "Print contrast", key: \.con, range: 0.6...1.6, step: 0.02, stops: false),
        SliderSpec(name: "Warmth", key: \.warm, range: -1...1, step: 0.05, stops: false),
        SliderSpec(name: "Lens falloff", key: \.vig, range: 0...0.7, step: 0.01, stops: false),
        SliderSpec(name: "Highlight rebuild (non-HDR)", key: \.hl, range: 0...8, step: 0.1, stops: false),
    ]
}
