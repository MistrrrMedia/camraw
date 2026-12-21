import CoreGraphics

/// Where everything in the control row sits for one scroll position, as the design canvas computes it
/// (layout › Scrollable control row, Pull to lock the control row, New tabs come into view).
/// The row is the three toggles, then one tab per MANUAL control, then a slot for the chevrons or lock when it scrolls.
struct ControlRowGeometry: Equatable {
    /// Visible width: the screen less the edge padding.
    var visibleWidth: CGFloat
    /// Toggle and tab width (they are always the same).
    var itemWidth: CGFloat
    var tabCount: Int
    /// The user asked for a lock; it only applies while the row scrolls.
    var lockRequested: Bool

    static let gap: CGFloat = 4
    static let chevronSlot: CGFloat = 28
    /// How far past the end a drag must pull to count as one pull.
    static let pullDistance: CGFloat = 24

    private var g: CGFloat { Self.gap }
    var togglesWidth: CGFloat { 3 * itemWidth + 3 * g }
    var base: CGFloat { togglesWidth + CGFloat(tabCount) * itemWidth + CGFloat(max(0, tabCount - 1)) * g }
    /// The row scrolls only when it is wider than the screen.
    var scrolls: Bool { base > visibleWidth }
    var locked: Bool { lockRequested && scrolls }
    var tabsWidth: CGFloat { CGFloat(tabCount) * itemWidth + CGFloat(max(0, tabCount - 1)) * g }
    /// When locked, the tabs sit centred and the space after them, matching the space before, holds the lock.
    var lockMargin: CGFloat { max(24, (visibleWidth - tabsWidth) / 2) }
    var slotWidth: CGFloat { locked ? lockMargin - g : Self.chevronSlot }
    var contentWidth: CGFloat { base + (scrolls ? g + slotWidth : 0) }
    var maxOffset: CGFloat { max(0, contentWidth - visibleWidth) }

    func clamp(_ x: CGFloat) -> CGFloat { locked ? maxOffset : min(max(0, x), maxOffset) }
    func tabX(_ i: Int) -> CGFloat { togglesWidth + CGFloat(i) * (itemWidth + g) }
    func fullyVisible(_ i: Int, at x: CGFloat) -> Bool {
        tabX(i) >= x - 0.5 && tabX(i) + itemWidth <= x + visibleWidth + 0.5
    }

    /// The selected tab, or the nearest fully visible one if the selected tab is cut off.
    func follow(_ selected: Int, at x: CGFloat) -> Int {
        guard selected >= 0, selected < tabCount, !fullyVisible(selected, at: x) else { return selected }
        let visible = (0..<tabCount).filter { fullyVisible($0, at: x) }
        return visible.min { abs($0 - selected) < abs($1 - selected) } ?? selected
    }

    /// The smallest scroll from `x` that brings tab `i` fully on screen.
    func reveal(_ i: Int, from x: CGFloat) -> CGFloat {
        if locked { return maxOffset }
        let x0 = tabX(i)
        if x0 < x { return clamp(x0) }
        if x0 + itemWidth > x + visibleWidth { return clamp(x0 + itemWidth - visibleWidth) }
        return clamp(x)
    }
}
