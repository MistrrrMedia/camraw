import SwiftUI

/// The front camera's framing on a square-sensor phone, named for the phone held portrait. Both are the
/// sensor's own shapes, not crops (layout › Front aspect).
enum FrontAspect: Int, CaseIterable, Sendable {
    case tall, wide

    /// Names the photo's shape as the phone is held.
    func label(landscape: Bool) -> String {
        switch self {
        case .tall: landscape ? "4:3" : "3:4"
        case .wide: landscape ? "3:4" : "4:3"
        }
    }

    /// Height of each mask bar over a 3:4 viewfinder of this size.
    func barHeight(width: CGFloat, height: CGFloat) -> CGFloat {
        let shown = switch self {
        case .tall: height
        case .wide: width * 3 / 4
        }
        return ((height - shown) / 2).rounded()
    }
}

/// Follows one finger through an open lens or aspect picker. Pure geometry, in shutter-row coordinates
/// (layout › Lens picker opens on the current lens).
struct PickerDrag: Equatable {
    static let target: CGFloat = 44
    static let spacing: CGFloat = 4
    /// Padding plus border, on each side of the options.
    static let inset: CGFloat = 5.5
    static let threshold: CGFloat = 8
    /// How far past the centre of the last option on screen the finger goes before the picker moves into frame.
    static let nudgeDistance: CGFloat = 14

    let count: Int
    let current: Int
    /// Centre of the button the picker opened from.
    let buttonX: CGFloat
    let rowWidth: CGFloat
    private(set) var hovered: Int
    private(set) var nudged = false

    init(count: Int, current: Int, buttonX: CGFloat, rowWidth: CGFloat) {
        self.count = count
        self.current = current
        self.buttonX = buttonX
        self.rowWidth = rowWidth
        hovered = current
    }

    static func width(_ count: Int) -> CGFloat {
        2 * inset + CGFloat(count) * target + CGFloat(count - 1) * spacing
    }
    private func centre(_ i: Int) -> CGFloat {
        Self.inset + Self.target / 2 + CGFloat(i) * (Self.target + Self.spacing)
    }
    /// The left edge with the current option under the finger, then the same kept inside the row.
    private var openX: CGFloat { buttonX - centre(current) }
    private var maxX: CGFloat { rowWidth - Self.width(count) }
    private var framedX: CGFloat { max(0, min(maxX, openX)) }

    var x: CGFloat { nudged ? framedX : openX }

    /// `dx` is how far the finger has moved since it went down.
    mutating func move(_ dx: CGFloat) {
        let last = lastVisible
        if !nudged, last < count - 1, dx > centre(last) - centre(current) + Self.nudgeDistance { nudged = true }
        let inPicker = buttonX + dx - x
        let i = clamp(Int(((inPicker - Self.inset + Self.spacing / 2) / (Self.target + Self.spacing)).rounded(.down)))
        hovered = nudged ? i : min(i, last)
    }

    /// The last option fully on screen where the picker opens. The button is near the right edge, so only that side
    /// can run off.
    private var lastVisible: Int {
        (0..<count).last { openX + centre($0) + Self.target / 2 <= rowWidth + ScreenMetrics.edgePadding } ?? current
    }

    private func clamp(_ i: Int) -> Int { max(0, min(count - 1, i)) }
}

/// The pill of 44 pt targets that replaces the shutter and the right-hand buttons while a finger is down.
struct PickerPill: View {
    let labels: [String]
    let drag: PickerDrag

    var body: some View {
        HStack(spacing: PickerDrag.spacing) {
            ForEach(labels.indices, id: \.self) { i in
                let on = i == drag.hovered
                Text(labels[i])
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(on ? Palette.background : Palette.text)
                    .frame(width: PickerDrag.target, height: PickerDrag.target)
                    .background(on ? Palette.accent : .clear, in: Circle())
                    .scaleEffect(on ? 1.08 : 1)
                    .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.16), value: on)
            }
        }
        .padding(PickerDrag.inset)
        .background(Palette.lensButton, in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.accent, lineWidth: 1.5))
        .offset(x: drag.x)
        .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.24), value: drag.nudged)
    }
}
