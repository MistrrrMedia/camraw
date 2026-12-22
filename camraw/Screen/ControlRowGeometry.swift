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
    /// The value panel's corner radius, and how far a tab's foot reaches past its side.
    static let panelRadius: CGFloat = 10
    static let footRadius: CGFloat = 6.75
    /// A tab's side never comes closer than this to either end of the panel, so its foot always stands on the
    /// panel's straight top edge (layout › Control tabs read as tabs).
    static let tabInset: CGFloat = panelRadius + footRadius
    static let chevronSlot: CGFloat = 28
    /// How far past the end a drag must pull to count as one pull.
    static let pullDistance: CGFloat = 24

    private var g: CGFloat { Self.gap }
    var togglesWidth: CGFloat { 3 * itemWidth + 3 * g }
    /// The row at its usual width; whether it scrolls is decided on this.
    var base: CGFloat { togglesWidth + CGFloat(tabCount) * itemWidth + CGFloat(max(0, tabCount - 1)) * g }
    /// The lock's space at the right end when locked.
    static let lockReserve: CGFloat = 36
    /// Tab width: the usual width, except when locked, where the tabs fill from 16.75 pt in to the lock's space at
    /// the largest equal width, never wider than usual (layout › Pull to lock the control row).
    var tabWidth: CGFloat {
        guard locked, tabCount > 0 else { return itemWidth }
        let n = CGFloat(tabCount)
        let room = visibleWidth - Self.tabInset - Self.lockReserve - (n - 1) * g
        return min(itemWidth, (room / n).rounded(.down))
    }
    /// The row scrolls only when it is wider than the screen.
    var scrolls: Bool { base + Self.tabInset > visibleWidth }
    var locked: Bool { lockRequested && scrolls }
    var tabsWidth: CGFloat { CGFloat(tabCount) * tabWidth + CGFloat(max(0, tabCount - 1)) * g }
    /// Where the tabs start on screen when locked: centred when they fit at their usual width (kept clear of the
    /// lock's space), otherwise 16.75 pt in, narrowed to fit (layout › Pull to lock the control row).
    var lockedLeft: CGFloat {
        guard tabWidth >= itemWidth else { return Self.tabInset }
        let centred = (visibleWidth - tabsWidth) / 2
        return max(Self.tabInset, min(centred, visibleWidth - Self.lockReserve - tabsWidth))
    }
    /// When locked, the rest of the row after the tabs holds the lock, which stays at the chevrons' spot.
    var slotWidth: CGFloat { locked ? visibleWidth - lockedLeft - tabsWidth - g : Self.chevronSlot }
    var contentWidth: CGFloat { togglesWidth + tabsWidth + (scrolls ? g + slotWidth : 0) }
    var maxOffset: CGFloat { max(0, contentWidth - visibleWidth) }

    func clamp(_ x: CGFloat) -> CGFloat { locked ? maxOffset : min(max(0, x), maxOffset) }
    func tabX(_ i: Int) -> CGFloat { togglesWidth + CGFloat(i) * (tabWidth + g) }
    func fullyVisible(_ i: Int, at x: CGFloat) -> Bool {
        tabX(i) >= x + Self.tabInset - 0.5 && tabX(i) + tabWidth <= x + visibleWidth - Self.tabInset + 0.5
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
        let e = Self.tabInset
        if x0 < x + e { return clamp(x0 - e) }
        if x0 + tabWidth > x + visibleWidth - e { return clamp(x0 + tabWidth - visibleWidth + e) }
        return clamp(x)
    }

    func toggleX(_ k: Int) -> CGFloat { CGFloat(k) * (itemWidth + g) }

    /// How a control starting at `x0` in the row is drawn at scroll `x`: narrowed to the part still on screen instead
    /// of clipped, its text fading out from 100% to 60% of its width and the whole control from 24 pt to 10 pt
    /// (layout › Scrollable control row).
    /// Tabs pass `inset` so they narrow at the 16.75 pt limits rather than at the screen edge.
    func fit(_ x0: CGFloat, at x: CGFloat, inset: CGFloat = 0, width w: CGFloat? = nil) -> EdgeFit {
        let w = w ?? itemWidth
        let left = x0 - x, right = left + w
        let width = max(0, min(right, visibleWidth - inset) - max(left, inset))
        func ramp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> Double { Double(min(max((v - lo) / (hi - lo), 0), 1)) }
        return EdgeFit(width: width, cutLeading: left < inset,
                       textOpacity: ramp(width / w, 0.6, 1), opacity: ramp(width, 10, 24))
    }
}

struct EdgeFit: Equatable {
    /// The drawn width.
    var width: CGFloat
    /// Cut by the left edge, so it hugs that edge; otherwise it keeps its left side.
    var cutLeading: Bool
    var textOpacity: Double
    var opacity: Double
}
