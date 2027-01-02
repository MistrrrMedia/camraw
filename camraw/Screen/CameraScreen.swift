import SwiftUI

/// Colours from the design canvas (Camera.dc.html).
enum Palette {
    static let background = Color(hex: 0x000000)
    static let text = Color(hex: 0xEDEDED)
    static let secondaryText = Color(hex: 0x8E8E93)
    static let outline = Color(hex: 0x3A3A3F)
    static let panel = Color(hex: 0x1E1E22)
    static let inactiveTab = Color(hex: 0x141416)
    static let stepButton = Color(hex: 0x2C2C31)
    static let accent = Color(hex: 0xF2B544)
    static let settings = Color(hex: 0x46464D)
    static let thumbnail = Color(hex: 0x2A2B2F)
    static let lensButton = Color(hex: 0x1C1C1F)
    static let shutter = Color(hex: 0xF2F2F2)
    static let viewfinder = Color(hex: 0x1A1B1E)
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

private let ease = Animation.timingCurve(0.22, 1, 0.36, 1, duration: 0.32)

/// The camera screen: top bar, 3:4 viewfinder, control row, shutter row. Portrait only; icons rotate.
struct CameraScreen: View {
    @Bindable var model: CameraScreenModel

    var body: some View {
        GeometryReader { geo in
            // Phones with a home button hide the status bar and use its space (layout › Status bar on small phones).
            let homeButton = geo.safeAreaInsets.bottom == 0
            let m = ScreenMetrics(width: geo.size.width,
                                  height: geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom,
                                  safeTop: homeButton ? 0 : geo.safeAreaInsets.top,
                                  safeBottom: geo.safeAreaInsets.bottom)
            ZStack(alignment: .topLeading) {
                if model.noAccess.isEmpty {
                    Palette.background
                    TopBar(model: model, metrics: m)
                        .frame(width: m.width, height: ScreenMetrics.topBarHeight)
                        .offset(y: m.safeTop)
                    PreviewView(renderer: model.renderer)
                        .background(Palette.viewfinder)
                        .frame(width: m.width, height: m.viewfinderHeight)
                        .clipped()
                        .overlay { AspectBars(height: model.shownAspect.barHeight(width: m.width, height: m.viewfinderHeight)) }
                        .overlay { ShutterDip(shots: model.shots) }
                        .overlay { FocusTouch(model: model) }
                        .offset(y: m.viewfinderTop)
                    ControlArea(model: model, metrics: m)
                        .frame(width: m.width, height: m.controlsHeight)
                        .offset(y: m.controlsTop)
                } else {
                    NoAccessScreen(missing: model.noAccess)
                }
            }
            .frame(width: m.width, height: m.height, alignment: .topLeading)
            .ignoresSafeArea()
            .statusBarHidden(homeButton)
        }
        .foregroundStyle(Palette.text)
        .preferredColorScheme(.dark)
    }
}

/// Masks the viewfinder to the front aspect; the viewfinder itself never resizes (layout › Front aspect).
private struct AspectBars: View {
    let height: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            Palette.background.frame(height: height)
            Spacer(minLength: 0)
            Palette.background.frame(height: height)
        }
        .animation(.timingCurve(0.22, 1, 0.36, 1, duration: PreviewTransition.shapeWait + PreviewTransition.fade), value: height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The viewfinder dips to black as each photo is taken (layout › Shutter feedback).
private struct ShutterDip: View {
    let shots: Int
    @State private var dark = false

    var body: some View {
        Color.black
            .opacity(dark ? 1 : 0)
            // A photo taken during a dip starts it again; every dip ends clear.
            .task(id: shots) {
                guard shots > 0 else { return }
                dark = true
                try? await Task.sleep(for: .milliseconds(30))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.09)) { dark = false }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Tap to focus and meter, slide for exposure compensation (exposure › Exposure compensation gesture).
private struct FocusTouch: View {
    let model: CameraScreenModel

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack(alignment: .topLeading) {
                Color.clear.contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { v in model.touchViewfinder(at: fraction(v.startLocation, size), moved: v.translation) }
                            .onEnded { v in model.endTouch(at: fraction(v.startLocation, size)) }
                    )
                    .accessibilityElement()
                    .accessibilityLabel("Viewfinder")
                    .accessibilityHidden(!model.showsSun)
                    .accessibilityValue("Exposure compensation \(ExposureProgram.label(thirds: model.ev))")
                    .accessibilityAdjustableAction { model.stepEV($0 == .increment ? 1 : -1) }
                if let p = model.focusPoint {
                    FocusMarker(ev: model.ev, sun: model.showsSun, circle: model.metersOnly, flipped: flipped(p.at))
                        .rotationEffect(.degrees(model.iconRotation))
                        .position(x: p.at.x * size.width, y: p.at.y * size.height)
                        .id(p.id)
                        .transition(.asymmetric(insertion: .scale(scale: 1.3).combined(with: .opacity), removal: .opacity))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                if let lock = model.lock {
                    LockLabel(text: lock.label)
                        .rotationEffect(.degrees(model.iconRotation))
                        .position(labelPlace(size))
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeOut(duration: 0.2), value: model.focusPoint)
            .animation(.easeOut(duration: 0.15), value: model.lock)
        }
        .clipped()
        .sensoryFeedback(.selection, trigger: model.ev)
        .sensoryFeedback(trigger: model.lock) { old, new in old == nil && new != nil ? .impact : nil }
    }

    /// The top of the picture as the phone is held.
    private func labelPlace(_ s: CGSize) -> CGPoint {
        let inset: CGFloat = 22
        return switch model.iconRotation {
        case 90: CGPoint(x: s.width - inset, y: s.height / 2)
        case -90: CGPoint(x: inset, y: s.height / 2)
        default: CGPoint(x: s.width / 2, y: model.shownAspect.barHeight(width: s.width, height: s.height) + inset)
        }
    }

    private func fraction(_ p: CGPoint, _ s: CGSize) -> CGPoint {
        CGPoint(x: min(max(p.x / s.width, 0), 1), y: min(max(p.y / s.height, 0), 1))
    }
    /// The sun goes to the box's other side near the edge it would run off, as the phone is held.
    private func flipped(_ p: CGPoint) -> Bool {
        switch model.iconRotation {
        case 90: p.y > 0.84
        case -90: p.y < 0.16
        default: p.x > 0.78
        }
    }
}

private struct LockLabel: View {
    let text: String

    var body: some View {
        Text(text).font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Palette.background)
            .padding(.horizontal, 7).frame(height: 20)
            .background(Palette.accent, in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
    }
}

/// The square, or a circle when only metering, with the sun on its line.
private struct FocusMarker: View {
    let ev: Int, sun: Bool, circle: Bool, flipped: Bool

    var body: some View {
        let side: CGFloat = circle ? 56 : 72
        let x = (side / 2 + 13) * (flipped ? -1 : 1)
        ZStack {
            RoundedRectangle(cornerRadius: circle ? side / 2 : 0).strokeBorder(Palette.accent, lineWidth: 1.5)
                .frame(width: side, height: side)
            if sun {
                Rectangle().fill(Palette.accent.opacity(0.55)).frame(width: 1.5, height: 88).offset(x: x)
                Image(systemName: "sun.max.fill").font(.system(size: 18, weight: .medium))
                    .foregroundStyle(Palette.accent)
                    .offset(x: x, y: CGFloat(-ev) * 4)
                    .animation(.easeOut(duration: 0.1), value: ev)
            }
        }
        .frame(width: 130, height: 90)
    }
}

// MARK: top bar

private struct TopBar: View {
    @Bindable var model: CameraScreenModel
    let metrics: ScreenMetrics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // The pill sits exactly centred between two equal sides. Each side holds two 36 pt slots spread evenly:
        // the gaps from the screen edge, between the slots and to the pill are all the same.
        HStack(spacing: 0) {
            side {
                Button { withAnimation(ease) { model.flashOn.toggle() } } label: {
                    Image(systemName: model.flashOn ? "bolt.fill" : "bolt.slash")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(model.flashOn ? Palette.accent : Palette.text)
                        // Draws the strike across.
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .animation(reduceMotion ? nil : .default, value: model.flashOn)
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel(model.flashOn ? "Flash on" : "Flash off")
                .rotated(model.iconRotation)
                // Hidden in place, so the self-timer doesn't move.
                .opacity(model.showsFlash ? 1 : 0)
                .disabled(!model.showsFlash)
                .accessibilityHidden(!model.showsFlash)
                Button { model.timer = model.timer.next } label: {
                    // The seconds ride on the icon as a badge so the button never changes size (layout › Self-timer).
                    Image(systemName: "timer").font(.system(size: 18, weight: .medium))
                        .foregroundStyle(model.timer == .off ? Palette.text : Palette.accent)
                        .overlay(alignment: .topTrailing) {
                            if model.timer != .off {
                                Text("\(model.timer.rawValue)")
                                    .font(.system(size: 9, weight: .bold).monospacedDigit())
                                    .foregroundStyle(Palette.background)
                                    .padding(.horizontal, 3)
                                    .frame(minWidth: 13, minHeight: 13)
                                    .background(Palette.accent, in: Capsule())
                                    .offset(x: metrics.small ? 4 : 7, y: metrics.small ? -4 : -6)
                            }
                        }
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel(model.timer == .off ? "Self-timer off" : "Self-timer \(model.timer.rawValue) seconds")
                .rotated(model.iconRotation)
            }
            ModeControl(model: model, metrics: metrics)
            side {
                Button { model.hdrOn.toggle() } label: {
                    Text("HDR")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(model.hdrOn ? Palette.accent : Palette.text)
                        .overlay(alignment: .leading) {
                            Rectangle().frame(height: 2).padding(.horizontal, -2)
                                .scaleEffect(x: model.hdrOn ? 0 : 1, anchor: .leading)
                                .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.18), value: model.hdrOn)
                        }
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("HDR")
                .accessibilityValue(model.hdrOn ? "On" : "Off")
                .rotated(model.iconRotation)
                // Hidden in place, so the front camera button stays at the edge.
                .opacity(model.showsHDR ? 1 : 0)
                .disabled(!model.showsHDR)
                .accessibilityHidden(!model.showsHDR)
                Button { model.flipCamera() } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera")
                        .font(.system(size: 18, weight: .medium))
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("Switch to \(model.onFront ? "back" : "front") camera")
                .rotated(model.iconRotation)
            }
        }
    }

    private func side<A: View, B: View>(@ViewBuilder _ content: () -> TupleView<(A, B)>) -> some View {
        let (a, b) = content().value
        return HStack(spacing: 0) {
            Spacer(minLength: 0); a; Spacer(minLength: 0); b; Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }
}

/// A hollow pill with the selected mode filled in the accent (layout › Capture-mode control style). The fill
/// slides between modes; it can be dragged and snaps to the nearest mode on release.
private struct ModeControl: View {
    @Bindable var model: CameraScreenModel
    let metrics: ScreenMetrics
    /// The fill's drag offset from its mode while the finger is down.
    @State private var drag: CGFloat?
    @State private var dragFrom: CGFloat = 0

    private static let spacing: CGFloat = 2
    private var modes: [CaptureMode] { model.modes }
    /// Unselected options on small screens show the short name and narrow to this (layout › Capture-mode control
    /// style); everywhere else every option is `modeWidth`.
    private static let shortWidth: CGFloat = 40
    /// The selected option on small screens: about 10 pt either side of VeryRAW.
    private static let smallSelectedWidth: CGFloat = 70

    private func width(_ i: Int) -> CGFloat {
        guard metrics.small else { return metrics.modeWidth }
        return modes[i] == model.mode ? Self.smallSelectedWidth : Self.shortWidth
    }
    private func x(_ i: Int) -> CGFloat { (0..<i).reduce(0) { $0 + width($1) + Self.spacing } }
    /// The fractional option under a fill whose leading edge is at `pos`.
    private func slot(_ pos: CGFloat) -> CGFloat {
        let last = modes.count - 1
        for i in 0..<last where pos < x(i + 1) { return CGFloat(i) + (pos - x(i)) / (x(i + 1) - x(i)) }
        return CGFloat(last)
    }
    private func nearest(_ pos: CGFloat) -> Int { min(max(Int(slot(pos).rounded()), 0), modes.count - 1) }

    var body: some View {
        let index = modes.firstIndex(of: model.mode) ?? 0
        let last = modes.count - 1
        let maxX = x(last)
        // Past either end the fill doesn't move on; it squashes against that end instead, never crossing the
        // padding or border.
        let raw = drag ?? x(index)
        let over = raw < 0 ? -raw : max(0, raw - maxX)
        let squash = 14 * tanh(over / 40)
        let pillX = raw < 0 ? 0 : (raw > maxX ? maxX + squash : raw)
        // Between options the fill's width blends from one to the next.
        let f = min(max(slot(min(max(raw, 0), maxX)), 0), CGFloat(last))
        let lo = Int(f.rounded(.down)), hi = min(lo + 1, last)
        let fillWidth = width(lo) + (width(hi) - width(lo)) * (f - CGFloat(lo))
        let pill = Capsule().frame(width: fillWidth - squash, height: 27).offset(x: pillX)
        ZStack(alignment: .leading) {
            pill.foregroundStyle(Palette.accent)
            labels(Palette.text)
            // Dark text only where the fill is, so a label changes colour as the fill passes under it.
            labels(Palette.background).mask(alignment: .leading) { pill }.accessibilityHidden(true)
        }
        .padding(4.5)
        .frame(height: 36)
        // 1.5 pt border + 3 pt clear on every side of the fill.
        .overlay(Capsule().strokeBorder(Palette.outline, lineWidth: 1.5))
        .contentShape(Capsule())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    if drag == nil {
                        // A drag that starts on the fill moves it; a touch elsewhere waits to see if it is a tap.
                        let onPill = abs(v.startLocation.x - 4.5 - (x(index) + width(index) / 2)) < width(index) / 2
                        guard onPill || abs(v.translation.width) > 6 else { return }
                        // Wherever the drag starts, the fill moves on from where it is.
                        dragFrom = x(index)
                    }
                    // The fill moves at 35% of the finger: three modes in a short pill race by at 1:1.
                    drag = dragFrom + v.translation.width * 0.35
                }
                .onEnded { v in
                    let target: Int
                    if let d = drag {
                        // Snap to the mode the fill would coast to, so a flick carries one step.
                        let coast = (v.predictedEndTranslation.width - v.translation.width) * 0.35 * 0.25
                        target = nearest(d + coast)
                    } else {
                        // A tap: the mode under the finger.
                        let tx = v.location.x - 4.5
                        target = (0...last).last { x($0) <= tx } ?? 0
                    }
                    let m = modes[min(max(target, 0), modes.count - 1)]
                    withAnimation(.spring(duration: 0.35, bounce: 0.15)) {
                        drag = nil
                        model.choose(m)
                    }
                }
        )
        .sensoryFeedback(.selection, trigger: model.mode)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Capture mode")
    }

    private func labels(_ colour: Color) -> some View {
        HStack(spacing: Self.spacing) {
            ForEach(Array(modes.enumerated()), id: \.element) { i, mode in
                Button { withAnimation(.spring(duration: 0.35, bounce: 0.15)) { model.choose(mode) } } label: {
                    Text(metrics.small && mode != model.mode ? mode.shortName : mode.rawValue)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                        .foregroundStyle(colour)
                        .frame(width: width(i), height: 27)
                }
                .buttonStyle(TabPress())
                // Touches go to the control's drag gesture; VoiceOver still activates each mode.
                .allowsHitTesting(false)
                .accessibilityLabel(mode.rawValue)
                .accessibilityAction { model.choose(mode) }
                .accessibilityAddTraits(model.mode == mode ? .isSelected : [])
            }
        }
    }
}

// MARK: controls

private struct ControlArea: View {
    @Bindable var model: CameraScreenModel
    let metrics: ScreenMetrics
    /// False from the moment the first control goes MANUAL until the tabs and strip have been laid out; they are
    /// drawn hidden meanwhile, then fade in together. The toggles may move up before that.
    @State private var panelUp = false

    var body: some View {
        let g = model.rowGeometry(metrics)
        let sel = model.selectedTab(g)
        let hasTabs = !model.tabs.isEmpty
        let shown = hasTabs && panelUp && model.closingToggle == nil
        let rowX = model.offset(g) + model.overscroll / 3 + model.bounce + model.stretch
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            // Unselected tabs stand on the panel's top edge; the selected tab reaches 2 pt down to join it.
            VStack(spacing: 0) {
                ControlRow(model: model, metrics: metrics, geometry: g, selected: sel, panelShown: shown)
                if let sel, let i = model.tabs.firstIndex(of: sel), g.fullyVisible(i, at: model.offset(g)) {
                    let left = g.tabX(i) - rowX
                    Ruler(model: model, metrics: metrics, tab: sel, under: (left + 0.75)...(left + g.tabWidth - 0.75))
                        .transition(.identity)
                        .animation(nil, value: sel)
                        .opacity(shown ? 1 : 0)
                        .animation(ease, value: shown)
                }
            }
            // The film controls take this place (step 6); until then their side is empty.
            .opacity(model.showsFilmControls ? 0 : 1)
            .allowsHitTesting(!model.showsFilmControls)
            .accessibilityHidden(model.showsFilmControls)
            .animation(ease, value: model.showsFilmControls)
            .onChange(of: metrics, initial: true) { _, m in model.metrics = m }
            .onChange(of: hasTabs, initial: true) { _, now in
                guard now else { panelUp = false; return }
                // Give the new tabs and strip a moment to lay out and scroll to their value while hidden.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    withAnimation(ease) { panelUp = !model.tabs.isEmpty }
                }
            }
            Spacer(minLength: 0)
            ShutterRow(model: model, metrics: metrics)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, ScreenMetrics.edgePadding)
    }
}

/// EXP, WB and FOCUS toggles, then a tab per MANUAL control, scrolling sideways only when it doesn't fit
/// (layout › AUTO/manual toggles, MANUAL controls only, Scrollable control row, Pull to lock the control row).
private struct ControlRow: View {
    @Bindable var model: CameraScreenModel
    let metrics: ScreenMetrics
    let geometry: ControlRowGeometry
    let selected: ControlTab?
    /// The tabs and lock fade in with the strip when the panel first appears (ControlArea).
    let panelShown: Bool
    @State private var dragStart: CGFloat?
    /// The finger's travel when the drag was recognised; eased out so the row doesn't jump to catch up.
    @State private var slop: CGFloat = 0

    var body: some View {
        let g = geometry, w = g.itemWidth
        let tabs = model.tabs
        let selIndex = selected.flatMap { tabs.firstIndex(of: $0) } ?? -1
        let x = model.offset(g) + model.overscroll / 3 + model.bounce + model.stretch
        HStack(alignment: .bottom, spacing: ControlRowGeometry.gap) {
            Group {
                toggle("EXP", label: model.expLabel, manual: model.expManual, fit: g.fit(g.toggleX(0), at: x)) { model.toggleExp(metrics) }
                    .greyedOut(model.flashSetsExposure)
                toggle("WB", manual: model.wbManual, fit: g.fit(g.toggleX(1), at: x)) { model.toggleWB(metrics) }
                    .greyedOut(model.flashSetsWB)
                toggle("FOCUS", manual: model.focusManual, fit: g.fit(g.toggleX(2), at: x)) { model.toggleFocus(metrics) }
            }
            .opacity(g.locked ? 0 : 1)
            .allowsHitTesting(!g.locked)
            .accessibilityHidden(g.locked)
            .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.2), value: g.locked)
            ForEach(Array(tabs.enumerated()), id: \.element) { i, tab in
                let on = i == selIndex
                let fit = g.fit(g.tabX(i), at: x, inset: ControlRowGeometry.tabInset, width: g.tabWidth)
                Button { model.pick(tab, g) } label: {
                    TabLabel(label: tab.label, value: model.valueLabel(tab), on: on, keepsValue: tab == .wb, metrics: metrics)
                        .frame(width: g.tabWidth)
                        .opacity(fit.textOpacity)
                        .frame(width: fit.width, height: on ? metrics.tabRowHeight : metrics.tabRowHeight - 2,
                               alignment: fit.cutLeading ? .trailing : .leading)
                        // The fading value stays inside the tab and never crosses onto the strip's border.
                        .mask { Rectangle().padding(.bottom, on ? 4 : 2) }
                        // The outline and fill switch at once; only the label animates.
                        .background {
                            TabOutline(selected: on, closed: true).fill(on ? Palette.panel : Palette.inactiveTab)
                                .animation(nil, value: on)
                        }
                        .overlay {
                            TabOutline(selected: on, closed: false)
                                .stroke(on ? Palette.text : Palette.outline,
                                        style: StrokeStyle(lineWidth: 1.5, lineCap: .butt, lineJoin: .round))
                                .animation(nil, value: on)
                        }
                        .frame(width: g.tabWidth, alignment: fit.cutLeading ? .trailing : .leading)
                        .opacity(fit.opacity)
                }
                .buttonStyle(TabPress())
                .padding(.bottom, on ? -2 : 0)
                // Selection may change inside a scroll animation; the tab's drop onto the strip still happens at once,
                // so the strip's border never shows under it. Its label keeps its own animation.
                .animation(nil, value: on)
                // Where neighbouring curves meet, the tab nearer the selected one is on top.
                .zIndex(on ? Double(tabs.count + 2) : Double(i < selIndex ? i + 1 : tabs.count - i))
                .accessibilityLabel(tab.label)
                .accessibilityValue(model.valueLabel(tab))
                .accessibilityAddTraits(on ? .isSelected : [])
                .opacity(panelShown ? 1 : 0)
                .animation(ease, value: panelShown)
            }
            if g.scrolls {
                LockSlot(model: model, geometry: g, height: metrics.toggleHeight).padding(.bottom, 6)
                    .opacity(panelShown ? 1 : 0)
                    .animation(ease, value: panelShown)
            }
        }
        .frame(width: g.contentWidth, height: metrics.tabRowHeight, alignment: .bottomLeading)
        .offset(x: -x)
        .animation(model.dragging || model.coasting ? nil : ease, value: model.offset(g))
        .frame(width: g.visibleWidth, alignment: .leading)
        // Clip sideways only, so the selected tab can reach down into the panel.
        .mask { Rectangle().padding(.vertical, -12) }
        .contentShape(Rectangle())
        // High priority so a drag that starts on a tab or toggle scrolls instead of pressing it.
        .highPriorityGesture(
            DragGesture(minimumDistance: 6)
                .onChanged { v in
                    let t = v.translation.width
                    if dragStart == nil {
                        model.stopCoast()
                        dragStart = model.offset(g)
                        slop = t
                    }
                    // The 6 pt it took to recognise the drag are taken up over the next 40 pt, so the row eases
                    // onto the finger instead of jumping to it.
                    let catchUp = max(0, 1 - (abs(t) - abs(slop)) / 40)
                    // The row moves at 60% of the finger: it holds few items, so 1:1 races past them.
                    model.dragChanged(by: (t - slop * catchUp) * 0.6, from: dragStart ?? 0, g)
                }
                .onEnded { v in
                    dragStart = nil
                    let pulled = model.overscroll > 0
                    // A firm spring with only a hint of overshoot, like a rubber band settling.
                    withAnimation(.spring(duration: 0.45, bounce: 0.12)) { model.releaseStretch() }
                    withAnimation(ease) { model.dragEnded(g) }
                    // Momentum, frame by frame, so a touch can catch the row mid-glide.
                    if !pulled { model.coast(velocity: -v.velocity.width * 0.6, g) }
                }
        )
        .zIndex(1)
    }

    private func toggle(_ name: String, label: String? = nil, manual: Bool, fit: EdgeFit, action: @escaping () -> Void) -> some View {
        let width = geometry.itemWidth
        // A toggle waiting to go AUTO already shows AUTO.
        let on = manual && model.closingToggle != name
        let move = Animation.timingCurve(0.22, 1, 0.36, 1, duration: 0.2)
        return Button {
            guard model.closingToggle == nil else { return }
            if manual && model.manualCount == 1 {
                // The last MANUAL control: fade the tabs and strip out first, then remove them and let the
                // toggles move down.
                // The toggle flips on its usual quick curve; the panel fades on its own (ControlArea).
                withAnimation(move) { model.closingToggle = name }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    withAnimation(move) { action(); model.closingToggle = nil }
                }
            } else {
                withAnimation(move, action)
            }
        } label: {
            VStack(spacing: metrics.toggleLineGap) {
                Text(label ?? name).font(.system(size: metrics.labelSize, weight: .semibold).monospacedDigit())
                    .foregroundStyle(on ? Palette.background.opacity(0.75) : Color(hex: 0x8E8E93))
                Text(on ? "MANUAL" : "AUTO").font(.system(size: metrics.toggleValueSize, weight: .semibold).monospacedDigit())
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .foregroundStyle(on ? Palette.background : Palette.text)
            }
            .frame(width: width)
            .opacity(fit.textOpacity)
            .frame(width: fit.width, height: metrics.toggleHeight, alignment: fit.cutLeading ? .trailing : .leading)
            .clipped()
            .background(on ? Palette.accent : .clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(on ? Palette.accent : Palette.outline, lineWidth: 1.5))
            .frame(width: width, alignment: fit.cutLeading ? .trailing : .leading)
            .opacity(fit.opacity)
        }
        .buttonStyle(.plain)
        .padding(.bottom, 6)
        .accessibilityLabel("\(label ?? name): \(on ? "manual" : "auto")")
    }
}

/// A tab's label and value. The selected tab doesn't repeat the ruler's value: it fades out downward and the label
/// turns bold and centres (layout › MANUAL controls only).
private struct TabLabel: View {
    let label: String, value: String, on: Bool
    /// The strip shows the selected tab's value; WB's ruler doesn't, so its tab does.
    let keepsValue: Bool
    let metrics: ScreenMetrics

    var body: some View {
        VStack(spacing: metrics.toggleLineGap) {
            Text(label)
                .font(.system(size: metrics.labelSize, weight: on ? .bold : .semibold).monospacedDigit())
                .foregroundStyle(on ? Palette.text : Color(hex: 0x8E8E93))
            if !on || keepsValue {
                Text(value)
                    .font(.system(size: metrics.toggleValueSize, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Palette.text)
                    .transition(.opacity.combined(with: .offset(y: 6)))
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .padding(.horizontal, 2)
        // An unselected tab is 2 pt taller than a toggle at the top; this puts its two lines level with the
        // toggles' lines.
        .padding(.bottom, on ? 0 : 6)
        // Animates on every selection change, whether from a tap or from scrolling the row.
        .animation(ease, value: on)
    }
}

/// Chevrons at the end of a scrolling row; two pulls past the end swap them for the lock (layout › Pull to lock).
private struct LockSlot: View {
    @Bindable var model: CameraScreenModel
    let geometry: ControlRowGeometry
    let height: CGFloat

    var body: some View {
        let locked = geometry.locked
        // 0 at rest, 1 once a pull counts: the chevrons whiten and grow with the pull, not in one step.
        let pull = model.pulls > 0 ? 1 : min(1, model.overscroll / ControlRowGeometry.pullDistance)
        ZStack {
            ZStack {
                Image(systemName: "chevron.left.2").foregroundStyle(Color(hex: 0x6E6E74))
                Image(systemName: "chevron.left.2").foregroundStyle(Palette.text).opacity(pull)
            }
                .font(.system(size: 13, weight: .semibold))
                .scaleEffect(locked ? 1.3 : 1 + 0.3 * pull + min(0.1, max(0, model.overscroll - ControlRowGeometry.pullDistance) / 240))
                .offset(x: locked ? -20 : 0)
                .opacity(locked ? 0 : 1)
                .accessibilityHidden(true)
            Button { withAnimation(ease) { model.unlockRow() } } label: {
                Image(systemName: "lock")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(locked ? Palette.accent : Palette.text)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .opacity(locked ? 1 : 0)
            .allowsHitTesting(locked)
            .accessibilityHidden(!locked)
            .accessibilityLabel("Control row locked: tap to unlock")
        }
        // The lock takes the chevrons' place at the row's right end, wherever the tabs sit.
        .frame(width: ControlRowGeometry.chevronSlot, height: height)
        .frame(width: geometry.slotWidth, alignment: .trailing)
        // When the 2 s window ends, fade and shrink back rather than snap.
        .animation(ease, value: model.pulls)
    }
}

/// No press effect: the plain style dims a pressed tab and fades it back, which lets the strip's border show
/// through the tab and fades its feet.
private struct TabPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.contentShape(Rectangle()) }
}

/// A tab drawn as one path: outward foot, side, rounded top, side, foot, so the stroke has no joins or overlaps
/// (layout › Control tabs read as tabs). The feet flare out to the panel's top border line; the selected tab
/// reaches 2 pt lower so its fill covers that border between its feet.
private struct TabOutline: Shape {
    let selected: Bool, closed: Bool

    func path(in r: CGRect) -> Path {
        let c: CGFloat = 8, f = ControlRowGeometry.footRadius, k = 0.5523
        // Where the feet end: the centre line of the panel's 1.5 pt top border.
        let yb = r.maxY - (selected ? 1.25 : 0.75)
        var p = Path()
        p.move(to: CGPoint(x: r.minX - f, y: yb))
        p.addCurve(to: CGPoint(x: r.minX, y: yb - f),
                   control1: CGPoint(x: r.minX - f + k * f, y: yb), control2: CGPoint(x: r.minX, y: yb - k * f))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + c))
        p.addCurve(to: CGPoint(x: r.minX + c, y: r.minY),
                   control1: CGPoint(x: r.minX, y: r.minY + c - k * c), control2: CGPoint(x: r.minX + c - k * c, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - c, y: r.minY))
        p.addCurve(to: CGPoint(x: r.maxX, y: r.minY + c),
                   control1: CGPoint(x: r.maxX - c + k * c, y: r.minY), control2: CGPoint(x: r.maxX, y: r.minY + c - k * c))
        p.addLine(to: CGPoint(x: r.maxX, y: yb - f))
        p.addCurve(to: CGPoint(x: r.maxX + f, y: yb),
                   control1: CGPoint(x: r.maxX, y: yb - k * f), control2: CGPoint(x: r.maxX + f - k * f, y: yb))
        if closed {
            p.addLine(to: CGPoint(x: r.maxX + f, y: r.maxY))
            p.addLine(to: CGPoint(x: r.minX - f, y: r.maxY))
            p.closeSubpath()
        }
        return p
    }
}

/// The value strip: only the steps the lens can set, no ticks between them (layout › Value strip shows only real
/// steps). It works like the iOS picker turned sideways: the white box stays in the centre, the values scroll under it,
/// coast after a flick and snap to a step, with a tick for each value that passes the box.
/// WB and FOCUS have tick marks under a fixed marker instead, glide without snapping, and read the value from the
/// marker's place (layout › WB and FOCUS rulers).
private struct Ruler: View {
    @Bindable var model: CameraScreenModel
    let metrics: ScreenMetrics
    let tab: ControlTab
    /// The span of the top border under the selected tab, left out of the border so it never shows through the tab,
    /// even while both fade.
    let under: ClosedRange<CGFloat>
    /// The value snapped under the box, as the scroll view reports it.
    /// The value the strip is at or heading to.
    @State private var scrolled: Int?
    /// The place along WB's or FOCUS's ruler it is at or heading to, 0 to 1.
    @State private var glided = 0.0
    /// The strip's scroll offset; value i sits in the box at x = i × step width.
    @State private var position = ScrollPosition(point: .zero)
    @State private var stripWidth: CGFloat = 0
    @State private var moving = false
    /// When the strip's current animated move ends.
    @State private var settlesAt = Date.distantPast
    /// Moves the ruler while a step button is held.
    @State private var hold: Task<Void, Never>?
    @State private var held = false
    /// Where the ruler was when the hold began.
    @State private var heldFrom = 0.0

    var body: some View {
        let values = model.values(tab)
        let cur = model.index(tab)
        let isRuler = ControlScales.isRuler(tab), place = isRuler ? model.place(tab) : 0
        let key = Key(tab: tab, index: isRuler ? Int(place * Self.length / Self.tick) : cur, place: place)
        HStack(spacing: 4) {
            step(tab == .focus ? "camera.macro" : nil, 14, "‹", stepLabel(down: true), -1)
            GeometryReader { geo in
                let pitch = pitch(geo.size.width)
                let box = pitch * 1.3
                ZStack {
                    if !isRuler {
                        RoundedRectangle(cornerRadius: 6).fill(Palette.text).frame(width: box)
                    }
                    // A new tab's values fade in over the old ones; the box, frame and border stay put.
                    Group {
                        if isRuler {
                            ruler(width: geo.size.width)
                        } else {
                            strip(values, pitch: pitch, box: box, width: geo.size.width)
                        }
                    }
                        .id(tab)
                        .transition(.opacity)
                    if isRuler, model.range(tab) != nil {
                        Capsule().fill(Palette.text).frame(width: 3).padding(.vertical, 4)
                            .allowsHitTesting(false)
                    }
                }
                .animation(ease, value: tab)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            step(tab == .focus ? "mountain.2.fill" : nil, 12, "›", stepLabel(down: false), 1)
        }
        .padding(4)
        .frame(height: metrics.rulerHeight)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.text, lineWidth: 1.5)
                .mask(alignment: .topLeading) {
                    Rectangle().overlay(alignment: .topLeading) {
                        Rectangle().frame(width: under.upperBound - under.lowerBound, height: 3)
                            .offset(x: under.lowerBound)
                            .blendMode(.destinationOut)
                    }
                    .compositingGroup()
                }
        )
        // A tick per step within a tab, none when switching tabs.
        .sensoryFeedback(.selection, trigger: key) { (old: Key, new: Key) -> Bool in
            old.tab == new.tab && old.index != new.index
        }
        .onAppear { scrolled = cur; glided = place }
        .onDisappear { hold?.cancel() }
        .onChange(of: key) { (old: Key, new: Key) in
            if old.tab != new.tab {
                hold?.cancel()
                // Another tab: show its value at once, no slide or fade.
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { showCurrent() }
            } else if !moving && (isRuler ? abs(glided - place) > 1e-9 : scrolled != cur) {
                // Steppers and VoiceOver change the value directly; bring the scroll to it.
                withAnimation(.snappy) { showCurrent() }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(tab.label)
        .accessibilityValue(model.valueLabel(tab))
        .accessibilityAdjustableAction { d in
            let by = d == .increment ? 1 : -1
            if isRuler { glide(to: glided + Double(by) * Self.tick / Self.length) } else { model.step(tab, by: by) }
        }
    }

    /// The width of one value.
    private func pitch(_ width: CGFloat) -> CGFloat { width / (metrics.width >= 430 ? 7 : 5) }

    private func strip(_ values: [ScaleValue], pitch: CGFloat, box: CGFloat, width: CGFloat) -> some View {
        // Half a strip of empty space at each end, so the first and last values can reach the box.
        let margin = (width - pitch) / 2
        return ScrollView(.horizontal) {
            HStack(spacing: 0) {
                Color.clear.frame(width: margin)
                ForEach(values.indices, id: \.self) { j in
                    Cell(label: values[j].label, pitch: pitch, box: box, centre: width / 2,
                         compact: metrics.compact)
                        .id(j)
                        .contentShape(Rectangle())
                        .onTapGesture { go(to: j) }
                        .accessibilityHidden(true)
                }
                Color.clear.frame(width: margin)
            }
        }
        .coordinateSpace(.named(Self.space))
        .scrollIndicators(.hidden)
        .scrollTargetBehavior(Steps(pitch: pitch, count: values.count))
        .scrollPosition($position)
        // A new strip (first shown, or another tab's) starts on the current value.
        .onAppear {
            stripWidth = width
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { showCurrent() }
        }
        .onChange(of: width) { _, w in stripWidth = w }
        .onScrollGeometryChange(for: Int.self) { g in
            Int((g.contentOffset.x / pitch).rounded())
        } action: { _, i in
            // Only scrolling writes the value; laying out at the start position must not.
            guard moving else { return }
            let i = min(max(i, 0), values.count - 1)
            // The strip is already here; record it so the value change below doesn't scroll it again.
            scrolled = i
            if i != model.index(tab) { model.set(tab, index: i) }
        }
        // Only the user's own drag and its coast write the value; a scroll the app animates (a tap or a ‹ › press)
        // has already set it, and must not write back the values it passes on the way.
        .onScrollPhaseChange { _, phase in moving = phase == .tracking || phase == .interacting || phase == .decelerating }
    }

    /// The rulers' length from end to end, and between two ticks.
    private static let length: CGFloat = 500, tick: CGFloat = 10

    /// WB's and FOCUS's ruler: glides under the marker and stops anywhere; the value is the one at the marker's place.
    private func ruler(width: CGFloat) -> some View {
        ScrollView(.horizontal) {
            // Half a strip of empty space at each end, so both ends can reach the marker.
            ticks.padding(.horizontal, width / 2 - Self.tick / 2)
        }
        .scrollIndicators(.hidden)
        .scrollPosition($position)
        .onAppear {
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { showCurrent() }
        }
        .onScrollGeometryChange(for: Double.self) { g in
            min(max(g.contentOffset.x / Self.length, 0), 1)
        } action: { _, place in
            guard moving else { return }
            glided = place
            model.set(tab, place: place)
        }
        .onScrollPhaseChange { _, phase in moving = phase == .tracking || phase == .interacting || phase == .decelerating }
    }

    /// A ruler's marks, every fifth one longer. WB's run from blue, the cool end, to amber, the warm end.
    private var ticks: some View {
        Canvas { c, size in
            guard model.range(tab) != nil else { return }
            let last = Int(Self.length / Self.tick)
            for i in 0...last {
                let long = i % 5 == 0, h = size.height * (long ? 0.5 : 0.28), t = Double(i) / Double(last)
                let mark = CGRect(x: (CGFloat(i) + 0.5) * Self.tick - 0.75, y: (size.height - h) / 2, width: 1.5, height: h)
                let colour = tab == .wb
                    ? Color(red: 0.42 + 0.53 * t, green: 0.66 + 0.05 * t, blue: 0.96 - 0.69 * t).opacity(long ? 1 : 0.6)
                    : Color(hex: long ? 0xA8A8AE : 0x6E6E74)
                c.fill(Path(roundedRect: mark, cornerRadius: 0.75), with: .color(colour))
            }
        }
        // Half a tick of room at each end, so the outer marks aren't cut.
        .frame(width: Self.length + Self.tick)
        .contentShape(Rectangle())
        .onTapGesture { glide(to: ($0.x - Self.tick / 2) / Self.length) }
        .accessibilityHidden(true)
    }

    static let space = "ruler"

    /// Coasts as far as a plain scroll view, then lands on the nearest step (layout › Value strip shows only real steps).
    private struct Steps: ScrollTargetBehavior {
        let pitch: CGFloat, count: Int

        func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
            // Value i sits in the box when the strip is scrolled by i steps.
            let i = min(max((target.rect.minX / pitch).rounded(), 0), CGFloat(max(0, count - 1)))
            target.rect.origin.x = i * pitch
        }
    }

    /// `index` is the value on a strip and the last tick passed on a ruler.
    private struct Key: Equatable { let tab: ControlTab; let index: Int; let place: Double }

    /// One value: grey and small outside the box, dark and large where it is inside it. Both layers move together;
    /// the large one is masked to the part of the cell that is under the box.
    private struct Cell: View {
        let label: String, pitch: CGFloat, box: CGFloat, centre: CGFloat, compact: Bool

        var body: some View {
            GeometryReader { g in
                let frame = g.frame(in: .named(Ruler.space))
                let boxX = centre - frame.minX
                // Like the picker's magnifier: the large layer is the strip scaled 1.5× about the box, so the
                // neighbours' large copies sit well outside the box and only the value under it shows there.
                let spread = (frame.midX - centre) * 0.5
                let window = Rectangle().frame(width: box).offset(x: boxX - box / 2)
                ZStack {
                    text(size: compact ? 10.5 : 12, weight: .medium, color: Color(hex: 0xA8A8AE))
                        .frame(width: pitch)
                        .mask(alignment: .leading) {
                            Rectangle().overlay(alignment: .leading) { window.blendMode(.destinationOut) }
                                .compositingGroup()
                        }
                    // The large value may be wider than a cell; it has the box's width to fit in.
                    text(size: compact ? 15 : 18, weight: .semibold, color: Palette.background)
                        .frame(width: box - 6)
                        .offset(x: spread)
                        .frame(width: pitch)
                        .mask(alignment: .leading) { window }
                }
            }
            .frame(width: pitch)
        }

        private func text(size: CGFloat, weight: Font.Weight, color: Color) -> some View {
            Text(label)
                .font(.system(size: size, weight: weight).monospacedDigit())
                .lineLimit(1).minimumScaleFactor(0.6)
                .foregroundStyle(color)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func stepLabel(down: Bool) -> String {
        switch tab {
        case .iso, .shutter, .aperture: down ? "Step down one third stop" : "Step up one third stop"
        case .wb: down ? "Cooler" : "Warmer"
        case .focus: down ? "Nearer" : "Farther"
        }
    }

    private func scroll(to j: Int) {
        scrolled = j
        position.scrollTo(x: CGFloat(j) * pitch(stripWidth))
    }

    private func scroll(toPlace place: Double) {
        glided = place
        position.scrollTo(x: place * Self.length)
    }

    /// Brings the strip or ruler to the value set.
    private func showCurrent() {
        if ControlScales.isRuler(tab) { scroll(toPlace: model.place(tab)) } else { scroll(to: model.index(tab)) }
    }

    /// Sets the value and scrolls the strip to it.
    private func go(to j: Int) {
        let count = model.values(tab).count
        guard count > 0 else { return }
        let j = min(max(j, 0), count - 1)
        animate { scroll(to: j) }
        if j != model.index(tab) { model.set(tab, index: j) }
    }

    /// Sets the value at a place along the ruler and scrolls to it.
    private func glide(to place: Double) {
        guard model.range(tab) != nil else { return }
        let place = min(max(place, 0), 1)
        animate { scroll(toPlace: place) }
        model.set(tab, place: place)
    }

    /// A press while the strip is still moving doesn't start over: it aims at the new value and finishes when the
    /// current move would have, so quick presses speed the strip up.
    private func animate(_ move: () -> Void) {
        let now = Date.now
        let left = settlesAt.timeIntervalSince(now)
        let duration = left > 0 ? max(0.1, left) : 0.22
        settlesAt = now.addingTimeInterval(duration)
        withAnimation(left > 0 ? .timingCurve(0.3, 0.5, 0.3, 1, duration: duration) : .snappy(duration: duration), move)
    }

    /// Starts gliding once a press has lasted long enough to be a hold; letting go stops it where it is.
    private func press(_ down: Bool, _ d: Int) {
        hold?.cancel()
        guard down, ControlScales.isRuler(tab), model.range(tab) != nil else { return }
        held = false
        let tab = tab
        hold = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            held = true
            moving = false
            var place = model.place(tab), last = ContinuousClock.now
            heldFrom = place
            while !Task.isCancelled, !moving, d > 0 ? place < 1 : place > 0 {
                try? await Task.sleep(for: .milliseconds(8))
                guard !Task.isCancelled else { return }
                let now = ContinuousClock.now
                place = min(max(place + Double(d) * Self.holdSpeed * ((now - last) / .seconds(1)) / Self.length, 0), 1)
                last = now
                scroll(toPlace: place)
                model.set(tab, place: place)
            }
        }
    }

    /// Points a second.
    private static let holdSpeed = 40.0
    /// What one press moves the ruler, in points.
    private static let nudge = 2.0

    /// FOCUS has a flower and a mountain for its near and far ends in place of the arrows, sized to look equally large.
    private func step(_ icon: String?, _ size: CGFloat, _ glyph: String, _ label: String, _ d: Int) -> some View {
        // Steps from where the strip is heading, so quick presses add up instead of stepping from mid-animation.
        Button {
            if !ControlScales.isRuler(tab) { go(to: (scrolled ?? model.index(tab)) + d) }
            else {
                // A slow tap that only just became a hold still moves a full nudge.
                let from = held ? heldFrom : glided, least = from + Double(d) * Self.nudge / Self.length
                if !held || abs(glided - from) < abs(least - from) { glide(to: least) }
            }
            held = false
        } label: {
            Group {
                if let icon { Image(systemName: icon).font(.system(size: size, weight: .medium)) }
                else { Text(glyph).font(.system(size: 18, weight: .semibold)) }
            }
                .frame(width: 30).frame(maxHeight: .infinity)
                .background(Palette.stepButton, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(StepPress { press($0, d) })
        .accessibilityLabel(label)
    }

    /// Reports when a step button goes down and when it is let go.
    private struct StepPress: ButtonStyle {
        let changed: (Bool) -> Void

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .contentShape(Rectangle())
                .opacity(configuration.isPressed ? 0.75 : 1)
                .onChange(of: configuration.isPressed) { _, down in changed(down) }
        }
    }
}

/// Thumbnail | shutter, centred | lens and settings (layout › Shutter row arrangement).
private struct ShutterRow: View {
    @Bindable var model: CameraScreenModel
    let metrics: ScreenMetrics

    var body: some View {
        let side = metrics.sideButton
        let open = model.picker != nil
        ZStack {
            HStack(spacing: 8) {
                Button(action: model.openLastPhoto) {
                    Palette.thumbnail
                        .overlay {
                            if let photo = model.lastPhoto { Image(uiImage: photo).resizable().scaledToFill() }
                        }
                        .frame(width: side, height: side)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.outline, lineWidth: 1))
                        // 44 pt tap area on every phone.
                        .contentShape(Rectangle().inset(by: min(0, (side - 44) / 2)))
                }
                .accessibilityLabel("Last photo")
                if model.showsControlsSwitch {
                    ControlsSwitch(film: $model.filmControls, metrics: metrics).transition(.opacity)
                }
                Spacer(minLength: 0)
                if !model.pickerLabels.isEmpty {
                    PickerButton(model: model, metrics: metrics)
                }
                Button {} label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: side, height: side)
                        .background(Palette.settings, in: Circle())
                }
                .accessibilityLabel("Settings")
                .rotated(model.iconRotation)
                .opacity(open ? 0 : 1)
                .allowsHitTesting(!open)
            }
            Button(action: model.shutter) {
                Circle().fill(Palette.shutter)
                    .padding(4)
                    .frame(width: metrics.shutterSize, height: metrics.shutterSize)
                    .overlay(Circle().stroke(Palette.shutter, lineWidth: 3).padding(-1.5))
            }
            .accessibilityLabel("Take photo")
            .scaleEffect(open ? 0.2 : 1)
            .opacity(open ? 0 : 1)
            .allowsHitTesting(!open)
            if let picker = model.picker {
                PickerPill(labels: model.pickerLabels, drag: picker)
                    .fixedSize()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .frame(height: metrics.shutterRowHeight)
        .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.22), value: open)
        .sensoryFeedback(.selection, trigger: model.picker?.hovered) { old, new in old != nil && new != nil }
    }
}

/// Camera or film controls, FilmRAW only, styled like the capture-mode control (layout › Controls switch).
private struct ControlsSwitch: View {
    @Binding var film: Bool
    let metrics: ScreenMetrics

    var body: some View {
        let width = metrics.switchSegment, height = metrics.sideButton - 7
        HStack(spacing: 2) {
            segment("slider.horizontal.3", "Camera controls", film: false)
            segment("film", "Film controls", film: true)
        }
        .background(alignment: .leading) {
            Capsule().fill(Palette.accent).frame(width: width, height: height).offset(x: film ? width + 2 : 0)
        }
        .padding(3.5)
        .overlay(Capsule().strokeBorder(Palette.outline, lineWidth: 1.5))
        .animation(.spring(duration: 0.35, bounce: 0.15), value: film)
        .sensoryFeedback(.selection, trigger: film)
    }

    private func segment(_ icon: String, _ label: String, film side: Bool) -> some View {
        let height = metrics.sideButton - 7
        return Button { film = side } label: {
            Image(systemName: icon)
                .font(.system(size: metrics.compact ? 14 : 16, weight: .medium))
                .foregroundStyle(film == side ? Palette.background : Palette.text)
                .frame(width: metrics.switchSegment, height: height)
                // 44 pt tall tap area on every phone.
                .contentShape(Rectangle().size(width: metrics.switchSegment, height: 44).offset(y: (height - 44) / 2))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(film == side ? .isSelected : [])
    }
}

/// The lens button, or the front aspect button in its place: a tap steps to the next option, holding or dragging
/// opens the picker. It stays in place, hidden, while the picker is open, so it keeps the touch.
private struct PickerButton: View {
    @Bindable var model: CameraScreenModel
    let metrics: ScreenMetrics
    @State private var hold: Task<Void, Never>?
    @GestureState private var touching = false

    var body: some View {
        let side = metrics.sideButton
        Text(model.pickerLabel)
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .frame(width: side, height: side)
            .background(Palette.lensButton, in: Circle())
            .overlay(Circle().strokeBorder(Palette.outline, lineWidth: 1.5))
            .rotated(model.iconRotation)
            .opacity(model.picker == nil ? 1 : 0)
            // 44 pt tap area on every phone.
            .contentShape(Rectangle().inset(by: min(0, (side - 44) / 2)))
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .updating($touching) { _, on, _ in on = true }
                    .onChanged { v in
                        if model.picker == nil {
                            if hypot(v.translation.width, v.translation.height) < PickerDrag.threshold {
                                if hold == nil { startHold() }
                                return
                            }
                            model.openPicker(metrics)
                        }
                        model.movePicker(v.translation.width)
                    }
                    .onEnded { _ in
                        if model.picker == nil { model.cyclePicker() } else { model.closePicker(keep: true) }
                    }
            )
            .onChange(of: touching) { _, on in
                guard !on else { return }
                hold?.cancel()
                hold = nil
                // Still open here means the system took the touch away.
                model.closePicker(keep: false)
            }
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(model.showsAspectButton ? "Front aspect" : "Lens")
            .accessibilityValue(model.pickerLabel)
            .accessibilityAction { model.cyclePicker() }
            .accessibilityActions {
                ForEach(Array(model.pickerLabels.enumerated()), id: \.offset) { i, label in
                    Button(label) { model.pickOption(i) }
                }
            }
    }

    private func startHold() {
        hold = Task {
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            model.openPicker(metrics)
        }
    }
}

private extension View {
    func greyedOut(_ off: Bool) -> some View { disabled(off).opacity(off ? 0.35 : 1) }

    /// Icons turn upright in landscape; nothing moves (layout › Rotation).
    func rotated(_ degrees: Double) -> some View {
        rotationEffect(.degrees(degrees)).animation(ease, value: degrees)
    }
}

#if DEBUG
/// The camera screen on the fake camera, for Xcode's canvas.
private struct CanvasScreen: View {
    @State private var model: CameraScreenModel

    init(fixture: String) {
        let table = (try? CameraCapabilities.fixture(named: fixture))
            ?? CameraCapabilities(model: "empty", systemVersion: "", lenses: [])
        _model = State(initialValue: CameraScreenModel(service: FakeCaptureService(capabilities: table), needsPermission: false))
    }

    var body: some View {
        CameraScreen(model: model).task { await model.activate() }
    }
}

#Preview("iPhone 18 Pro") { CanvasScreen(fixture: "iPhone19,2") }
#Preview("iPhone SE") { CanvasScreen(fixture: "synthetic-single-lens") }
#endif
