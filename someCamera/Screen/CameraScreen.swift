import SwiftUI

/// Colours from the design canvas (Camera.dc.html).
enum Palette {
    static let background = Color(hex: 0x0B0B0C)
    static let text = Color(hex: 0xEDEDED)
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
                Palette.background
                TopBar(model: model, metrics: m)
                    .frame(width: m.width, height: ScreenMetrics.topBarHeight)
                    .offset(y: m.safeTop)
                PreviewView(renderer: model.renderer)
                    .background(Palette.viewfinder)
                    .frame(width: m.width, height: m.viewfinderHeight)
                    .clipped()
                    .offset(y: m.viewfinderTop)
                ControlArea(model: model, metrics: m)
                    .frame(width: m.width, height: m.controlsHeight)
                    .offset(y: m.controlsTop)
            }
            .frame(width: m.width, height: m.height, alignment: .topLeading)
            .ignoresSafeArea()
            .statusBarHidden(homeButton)
        }
        .foregroundStyle(Palette.text)
        .preferredColorScheme(.dark)
    }
}

// MARK: top bar

private struct TopBar: View {
    @Bindable var model: CameraScreenModel
    let metrics: ScreenMetrics

    var body: some View {
        ZStack {
            HStack(spacing: 4) {
                Button { model.flashOn.toggle() } label: {
                    Image(systemName: model.flashOn ? "bolt.fill" : "bolt.slash")
                        .font(.system(size: 18, weight: .medium, design: .monospaced))
                        .foregroundStyle(model.flashOn ? Palette.accent : Palette.text)
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel(model.flashOn ? "Flash on" : "Flash off")
                .rotated(model.iconRotation)
                Button { model.timer = model.timer.next } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "timer").font(.system(size: 18, weight: .medium, design: .monospaced))
                        if model.timer != .off {
                            Text("\(model.timer.rawValue)s").font(.system(size: 12, weight: .semibold, design: .monospaced))
                        }
                    }
                    .foregroundStyle(model.timer == .off ? Palette.text : Palette.accent)
                    .frame(minWidth: 36, minHeight: 36)
                }
                .accessibilityLabel(model.timer == .off ? "Self-timer off" : "Self-timer \(model.timer.rawValue) seconds")
                .rotated(model.iconRotation)
                Spacer(minLength: 0)
                Button { model.hdrOn.toggle() } label: {
                    Text("HDR")
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundStyle(model.hdrOn ? Palette.accent : Palette.text)
                        .overlay(alignment: .leading) {
                            Rectangle().frame(height: 2).padding(.horizontal, -2)
                                .scaleEffect(x: model.hdrOn ? 0 : 1, anchor: .leading)
                                .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.18), value: model.hdrOn)
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 36)
                }
                .accessibilityLabel("HDR")
                .accessibilityValue(model.hdrOn ? "On" : "Off")
                .rotated(model.iconRotation)
                Button { model.flipCamera() } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera")
                        .font(.system(size: 18, weight: .medium, design: .monospaced))
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("Switch to \(model.onFront ? "back" : "front") camera")
                .rotated(model.iconRotation)
            }
            .padding(.horizontal, 10)
            ModeControl(model: model, metrics: metrics)
        }
    }
}

/// A hollow pill with the selected mode filled in the accent (layout › Capture-mode control style).
private struct ModeControl: View {
    @Bindable var model: CameraScreenModel
    let metrics: ScreenMetrics

    var body: some View {
        HStack(spacing: 2) {
            ForEach(CaptureMode.allCases) { mode in
                let on = model.mode == mode
                Button { model.mode = mode } label: {
                    Text(mode.rawValue)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                        .foregroundStyle(on ? Palette.background : Palette.text)
                        .frame(width: metrics.modeWidth, height: 29)
                        .background(on ? Palette.accent : .clear, in: Capsule())
                }
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .frame(height: 36)
        .overlay(Capsule().strokeBorder(Palette.outline, lineWidth: 1.5))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Capture mode")
    }
}

// MARK: controls

private struct ControlArea: View {
    @Bindable var model: CameraScreenModel
    let metrics: ScreenMetrics

    var body: some View {
        let g = model.rowGeometry(metrics)
        let sel = model.selectedTab(g)
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            // Unselected tabs stand on the panel's top edge; the selected tab reaches 2 pt down to join it.
            VStack(spacing: 0) {
                ControlRow(model: model, metrics: metrics, geometry: g, selected: sel)
                if let sel, let i = model.tabs.firstIndex(of: sel), g.fullyVisible(i, at: model.offset(g)) {
                    Ruler(model: model, metrics: metrics, tab: sel)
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
    @State private var dragStart: CGFloat?

    var body: some View {
        let g = geometry, w = g.itemWidth
        let tabs = model.tabs
        let selIndex = selected.flatMap { tabs.firstIndex(of: $0) } ?? -1
        HStack(alignment: .bottom, spacing: ControlRowGeometry.gap) {
            Group {
                toggle("EXP", manual: model.expManual, width: w) { model.toggleExp(metrics) }
                toggle("WB", manual: model.wbManual, width: w) { model.toggleWB(metrics) }
                toggle("FOCUS", manual: model.focusManual, width: w) { model.toggleFocus(metrics) }
            }
            .opacity(g.locked ? 0 : 1)
            .allowsHitTesting(!g.locked)
            .accessibilityHidden(g.locked)
            .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.2), value: g.locked)
            ForEach(Array(tabs.enumerated()), id: \.element) { i, tab in
                let on = i == selIndex
                Button { withAnimation(ease) { model.pick(tab, g) } } label: {
                    TabLabel(label: tab.label, value: model.valueLabel(tab), on: on, metrics: metrics)
                        .frame(width: w, height: on ? metrics.tabRowHeight : metrics.tabRowHeight - 2)
                        .background(on ? Palette.panel : Palette.inactiveTab, in: TabShape())
                        .overlay(TabShape().stroke(on ? Palette.text : Palette.outline, lineWidth: 1.5))
                        .overlay(alignment: .bottom) { TabFeet(on: on) }
                }
                .buttonStyle(.plain)
                .padding(.bottom, on ? -2 : 0)
                // Where neighbouring curves meet, the tab nearer the selected one is on top.
                .zIndex(on ? Double(tabs.count + 2) : Double(i < selIndex ? i + 1 : tabs.count - i))
                .accessibilityLabel(tab.label)
                .accessibilityValue(model.valueLabel(tab))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            if g.scrolls { LockSlot(model: model, geometry: g, height: metrics.toggleHeight).padding(.bottom, 6) }
        }
        .frame(width: g.contentWidth, height: metrics.tabRowHeight, alignment: .bottomLeading)
        .offset(x: -(model.offset(g) + model.overscroll / 3))
        .animation(model.dragging ? nil : ease, value: model.offset(g))
        .frame(width: g.visibleWidth, alignment: .leading)
        // Clip sideways only, so the selected tab can reach down into the panel.
        .mask { Rectangle().padding(.vertical, -12) }
        .contentShape(Rectangle())
        // High priority so a drag that starts on a tab or toggle scrolls instead of pressing it.
        .highPriorityGesture(
            DragGesture(minimumDistance: 6)
                .onChanged { v in
                    let start = dragStart ?? model.offset(g)
                    if dragStart == nil { dragStart = start }
                    model.dragChanged(by: v.translation.width, from: start, g)
                }
                .onEnded { _ in dragStart = nil; withAnimation(ease) { model.dragEnded(g) } }
        )
        .zIndex(1)
    }

    private func toggle(_ name: String, manual on: Bool, width: CGFloat, action: @escaping () -> Void) -> some View {
        Button { withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.2), action) } label: {
            VStack(spacing: metrics.toggleLineGap) {
                Text(name).font(.system(size: metrics.labelSize, weight: .semibold, design: .monospaced))
                    .foregroundStyle(on ? Palette.background.opacity(0.75) : Color(hex: 0x8E8E93))
                Text(on ? "MANUAL" : "AUTO").font(.system(size: metrics.toggleValueSize, weight: .semibold, design: .monospaced))
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .foregroundStyle(on ? Palette.background : Palette.text)
            }
            .frame(width: width, height: metrics.toggleHeight)
            .background(on ? Palette.accent : .clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(on ? Palette.accent : Palette.outline, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .padding(.bottom, 6)
        .accessibilityLabel("\(name): \(on ? "manual" : "auto")")
    }
}

/// A tab's label and value. The selected tab doesn't repeat the ruler's value: it fades out downward and the label
/// turns bold and centres (layout › MANUAL controls only).
private struct TabLabel: View {
    let label: String, value: String, on: Bool
    let metrics: ScreenMetrics

    var body: some View {
        VStack(spacing: metrics.toggleLineGap) {
            Text(label)
                .font(.system(size: metrics.labelSize, weight: on ? .bold : .semibold, design: .monospaced))
                .foregroundStyle(on ? Palette.text : Color(hex: 0x8E8E93))
            if !on {
                Text(value)
                    .font(.system(size: metrics.toggleValueSize, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Palette.text)
                    .transition(.opacity.combined(with: .offset(y: 12)))
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .padding(.horizontal, 2)
        .padding(.bottom, on ? 0 : 2)
    }
}

/// Chevrons at the end of a scrolling row; two pulls past the end swap them for the lock (layout › Pull to lock).
private struct LockSlot: View {
    @Bindable var model: CameraScreenModel
    let geometry: ControlRowGeometry
    let height: CGFloat

    var body: some View {
        let locked = geometry.locked
        let armed = model.pulls > 0 || model.overscroll >= ControlRowGeometry.pullDistance
        ZStack {
            Image(systemName: "chevron.left.2")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(armed ? Palette.text : Color(hex: 0x6E6E74))
                .scaleEffect(locked ? 1.3 : (model.pulls > 0 ? 1.3 : 1) + min(0.4, model.overscroll / 60))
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
        .frame(width: geometry.slotWidth, height: height)
    }
}

/// Rounded top corners only, open at the bottom where it joins the ruler (layout › Control tabs read as tabs).
private struct TabShape: Shape {
    func path(in r: CGRect) -> Path {
        let c: CGFloat = 8
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + c))
        p.addArc(center: CGPoint(x: r.minX + c, y: r.minY + c), radius: c, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.addLine(to: CGPoint(x: r.maxX - c, y: r.minY))
        p.addArc(center: CGPoint(x: r.maxX - c, y: r.minY + c), radius: c, startAngle: .degrees(270), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        return p
    }
}

/// The outward curve at each bottom corner of every tab, so tabs flare into the panel's top edge.
private struct TabFeet: View {
    let on: Bool

    var body: some View {
        let fill = on ? Palette.panel : Palette.inactiveTab, line = on ? Palette.text : Palette.outline
        HStack(spacing: 0) {
            Foot(mirrored: false, fill: fill, line: line, lift: on ? 2 : 1.5).offset(x: -6)
            Spacer(minLength: 0)
            Foot(mirrored: true, fill: fill, line: line, lift: on ? 2 : 1.5).offset(x: 6)
        }
        .allowsHitTesting(false)
    }

    private struct Foot: View {
        let mirrored: Bool, fill: Color, line: Color, lift: CGFloat
        var body: some View {
            ZStack {
                FootShape(lift: lift, closed: true).fill(fill)
                FootShape(lift: lift, closed: false).stroke(line, lineWidth: 1.5)
            }
            .frame(width: 6, height: 6)
            .scaleEffect(x: mirrored ? -1 : 1)
        }
    }

    /// A quarter circle of radius 6.75 from the tab's foot up to just inside its side, as the canvas draws it.
    private struct FootShape: Shape {
        let lift: CGFloat, closed: Bool
        func path(in r: CGRect) -> Path {
            let rad: CGFloat = 6.75, k = 0.5523 * rad, cy = -lift
            var p = Path()
            p.move(to: CGPoint(x: 0, y: cy + rad))
            p.addCurve(to: CGPoint(x: rad, y: cy), control1: CGPoint(x: k, y: cy + rad), control2: CGPoint(x: rad, y: cy + k))
            if closed {
                p.addLine(to: CGPoint(x: 7.5, y: cy))
                p.addLine(to: CGPoint(x: 7.5, y: 6))
                p.addLine(to: CGPoint(x: 0, y: 6))
                p.closeSubpath()
            }
            return p
        }
    }
}

/// The value strip: only the steps the lens can set, no ticks between them; the current value larger in a white cell
/// (layout › Value strip shows only real steps).
private struct Ruler: View {
    @Bindable var model: CameraScreenModel
    let metrics: ScreenMetrics
    let tab: ControlTab

    var body: some View {
        let values = model.values(tab)
        let cur = model.index(tab)
        let n = min(values.count, metrics.width >= 430 ? 7 : 5)
        let first = max(0, min(values.count - n, cur - n / 2))
        HStack(spacing: 4) {
            step("‹", stepLabel(down: true), -1)
            GeometryReader { geo in
            // The current cell is 1.5 times as wide as the others.
            let unit = (geo.size.width - 2 * CGFloat(max(0, n - 1))) / (CGFloat(n) + 0.5)
            HStack(spacing: 2) {
                ForEach(first..<(first + n), id: \.self) { j in
                    let on = j == cur
                    Button { model.set(tab, index: j) } label: {
                        Text(values[j].label)
                            .font(.system(size: on ? (metrics.compact ? 15 : 18) : (metrics.compact ? 10.5 : 12),
                                          weight: on ? .semibold : .medium, design: .monospaced))
                            .lineLimit(1).minimumScaleFactor(0.6)
                            .foregroundStyle(on ? Palette.background : Color(hex: 0xA8A8AE))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(on ? Palette.text : .clear, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .frame(width: on ? unit * 1.5 : unit)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            }
            step("›", stepLabel(down: false), 1)
        }
        .padding(4)
        .frame(height: metrics.rulerHeight)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.text, lineWidth: 1.5))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(tab.label)
        .accessibilityValue(model.valueLabel(tab))
        .accessibilityAdjustableAction { d in model.step(tab, by: d == .increment ? 1 : -1) }
    }

    private func stepLabel(down: Bool) -> String {
        switch tab {
        case .iso, .shutter, .aperture: down ? "Step down one third stop" : "Step up one third stop"
        case .wb: down ? "100 K cooler" : "100 K warmer"
        case .focus: down ? "Nearer" : "Farther"
        }
    }

    private func step(_ glyph: String, _ label: String, _ d: Int) -> some View {
        Button { model.step(tab, by: d) } label: {
            Text(glyph).font(.system(size: 18, weight: .semibold, design: .monospaced))
                .frame(width: 30).frame(maxHeight: .infinity)
                .background(Palette.stepButton, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Thumbnail | shutter, centred | lens and settings (layout › Shutter row arrangement).
private struct ShutterRow: View {
    @Bindable var model: CameraScreenModel
    let metrics: ScreenMetrics

    var body: some View {
        let side = metrics.sideButton
        ZStack {
            HStack(spacing: 8) {
                Button {} label: {
                    RoundedRectangle(cornerRadius: 8).fill(Palette.thumbnail)
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.outline, lineWidth: 1))
                        .frame(width: side, height: side)
                }
                .accessibilityLabel("Last photo: open Photos")
                Spacer(minLength: 0)
                if model.showsLensButton {
                    Button { model.nextLens() } label: {
                        Text(model.lensLabel)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .frame(width: side, height: side)
                            .background(Palette.lensButton, in: Circle())
                            .overlay(Circle().strokeBorder(Palette.outline, lineWidth: 1.5))
                    }
                    .accessibilityLabel("Switch lens: tap to cycle, hold or drag to choose")
                    .accessibilityValue(model.lensLabel)
                    .rotated(model.iconRotation)
                }
                Button {} label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 18, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(width: side, height: side)
                        .background(Palette.settings, in: Circle())
                }
                .accessibilityLabel("Settings")
                .rotated(model.iconRotation)
            }
            Button(action: model.shutter) {
                Circle().fill(Palette.shutter)
                    .padding(4)
                    .frame(width: metrics.shutterSize, height: metrics.shutterSize)
                    .overlay(Circle().stroke(Palette.shutter, lineWidth: 3).padding(-1.5))
            }
            .accessibilityLabel("Take photo")
        }
        .frame(height: metrics.shutterRowHeight)
    }
}

private extension View {
    /// Icons turn upright in landscape; nothing moves (layout › Rotation).
    func rotated(_ degrees: Double) -> some View {
        rotationEffect(.degrees(degrees)).animation(ease, value: degrees)
    }
}
