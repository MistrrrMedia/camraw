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
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            VStack(spacing: -2) {
                ControlRow(model: model, metrics: metrics)
                if model.anyManual { Ruler(metrics: metrics) }
            }
            Spacer(minLength: 0)
            ShutterRow(model: model, metrics: metrics)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, ScreenMetrics.edgePadding)
    }
}

/// EXP, WB and FOCUS toggles, then a tab per MANUAL control (layout › AUTO/manual toggles, MANUAL controls only).
/// Scrolling, pull to lock and real values are ticket 2.5.
private struct ControlRow: View {
    @Bindable var model: CameraScreenModel
    let metrics: ScreenMetrics
    @State private var selected: String?

    var body: some View {
        let w = metrics.toggleWidth(aperture: model.hasAperture)
        HStack(alignment: .bottom, spacing: ScreenMetrics.gap) {
            toggle("EXP", manual: $model.expManual, width: w)
            toggle("WB", manual: $model.wbManual, width: w)
            toggle("FOCUS", manual: $model.focusManual, width: w)
            ForEach(model.tabs, id: \.self) { tab in
                let on = (selected.flatMap { model.tabs.contains($0) ? $0 : nil } ?? model.tabs.first) == tab
                Button { selected = tab } label: {
                    Text(tab)
                        .font(.system(size: metrics.labelSize, weight: on ? .bold : .semibold, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(on ? Palette.text : Color(hex: 0x8E8E93))
                        .frame(width: w, height: on ? metrics.tabRowHeight : metrics.tabRowHeight - 2)
                        .background(on ? Palette.panel : Palette.inactiveTab, in: TabShape())
                        .overlay(TabShape().stroke(on ? Palette.text : Palette.outline, lineWidth: 1.5))
                }
                .zIndex(on ? 1 : 0)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .frame(height: metrics.tabRowHeight, alignment: .bottom)
        .zIndex(1)
    }

    private func toggle(_ name: String, manual: Binding<Bool>, width: CGFloat) -> some View {
        let on = manual.wrappedValue
        return Button { withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.2)) { manual.wrappedValue.toggle() } } label: {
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
        .padding(.bottom, 6)
        .accessibilityLabel("\(name): \(on ? "manual" : "auto")")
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

/// The value strip's frame; its values are ticket 2.5 and 2.8.
private struct Ruler: View {
    let metrics: ScreenMetrics

    var body: some View {
        HStack(spacing: 4) {
            step("‹", "Step down one third stop")
            Spacer()
            step("›", "Step up one third stop")
        }
        .padding(4)
        .frame(height: metrics.rulerHeight)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.text, lineWidth: 1.5))
    }

    private func step(_ glyph: String, _ label: String) -> some View {
        Button {} label: {
            Text(glyph).font(.system(size: 18, weight: .semibold, design: .monospaced))
                .frame(width: 30).frame(maxHeight: .infinity)
                .background(Palette.stepButton, in: RoundedRectangle(cornerRadius: 6))
        }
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
