import AVFoundation
import Observation
import SwiftUI
import UIKit

enum CaptureMode: String, CaseIterable, Identifiable, Sendable {
    case proRAW = "ProRAW", basic = "Basic", veryRAW = "VeryRAW", filmRAW = "FilmRAW"
    var id: String { rawValue }
    /// The name without RAW, for unselected modes on small screens (layout › Capture-mode control style).
    var shortName: String { rawValue.hasSuffix("RAW") ? String(rawValue.dropLast(3)) : rawValue }
    /// What the camera captures for this mode. FilmRAW develops Apple's photo on a lens without Bayer RAW
    /// (raw-pipeline › Lens without RAW).
    func kind(on lens: LensCapabilities?) -> CaptureKind {
        switch self {
        case .proRAW: .proRAW
        case .basic: .processed
        case .veryRAW: .bayer
        case .filmRAW: lens?.supportsBayerRAW ?? true ? .bayer : .processed
        }
    }
}

enum SelfTimer: Int, CaseIterable, Sendable {
    case off = 0, three = 3, ten = 10
    var next: SelfTimer { Self.allCases[(Self.allCases.firstIndex(of: self)! + 1) % Self.allCases.count] }
}

/// UI state for the camera screen. Main actor only; all camera work is in the capture service.
@Observable @MainActor
final class CameraScreenModel {
    var capabilities: CameraCapabilities?
    var lens: LensCapabilities?
    var running = false
    var ready = false
    var notice: String?

    /// The mode in use. Set through `choose`, so a lens without it can fall back and later return to it.
    private(set) var mode = CaptureMode.proRAW
    private(set) var chosenMode = CaptureMode.proRAW
    /// The film side of the controls switch is selected (layout › Controls switch).
    var filmControls = false
    /// ProRAW's default size: the lens's largest up to 24 MP (raw-pipeline › ProRAW settings).
    private static let photoSize = PhotoDimensions(width: 5712, height: 4284)
    @ObservationIgnored private var preparedKind: CaptureKind?
    var flashOn = false
    var hdrOn = true
    var timer = SelfTimer.off
    private(set) var expManual = false
    private(set) var wbManual = false
    private(set) var focusManual = false
    /// The tab the user picked; the row shows the nearest fully visible tab if this one is cut off.
    var pickedTab: ControlTab?
    /// Control row scroll position, how far a drag has pulled past the end, and the pull-to-lock state.
    private(set) var rowX: CGFloat = 0
    private(set) var overscroll: CGFloat = 0
    private(set) var dragging = false
    /// True while the row coasts after a flick; the row then moves frame by frame, not by animation.
    private(set) var coasting = false
    /// How far a coast that reaches an end carries past it before settling back; drawn on top of the row offset.
    private(set) var bounce: CGFloat = 0
    /// How far a drag past the start end stretches the row (negative), with rubber-band resistance.
    private(set) var stretch: CGFloat = 0
    @ObservationIgnored private var coaster: FrameTicker?
    private(set) var pulls = 0
    private(set) var lockRequested = false
    /// The value chosen on each tab. The strip shows the lens's nearest real step, so a lens switch never
    /// leaves a value the lens can't set (layout › Value strip shows only real steps).
    private(set) var chosen: [ControlTab: Double] = [:]
    /// Icon rotation for how the phone is held; the layout itself stays portrait (layout › Rotation).
    var iconRotation: Double = 0

    /// The front framing; the picker's live choice is in `picker`.
    private(set) var frontAspect = FrontAspect.tall
    /// The open lens or front aspect picker; nil while closed.
    private(set) var picker: PickerDrag?
    /// A lens asked for but not running yet. The button shows it at once, and quick taps count from it.
    private var wantedLens: LensCapabilities?
    @ObservationIgnored private var selecting = false
    @ObservationIgnored private var frontWide = false
    @ObservationIgnored private var shaping = false

    @ObservationIgnored let service: CaptureServicing
    @ObservationIgnored let renderer = PreviewRenderer()
    @ObservationIgnored private let needsPermission: Bool
    @ObservationIgnored private var started = false
    @ObservationIgnored private var lastBackLensID: String?
    @ObservationIgnored private var orientationObserver: NSObjectProtocol?
    @ObservationIgnored private var pullReset: Task<Void, Never>?

    init(service: CaptureServicing, needsPermission: Bool) {
        self.service = service
        self.needsPermission = needsPermission
    }

    /// Back lenses in zoom order: what the lens button cycles through (layout › Lens switcher).
    var backLenses: [LensCapabilities] {
        (capabilities?.backLenses ?? []).sorted { ($0.zoomFactor ?? 1) < ($1.zoomFactor ?? 1) }
    }
    private var shownLens: LensCapabilities? { wantedLens ?? lens }
    var onFront: Bool { shownLens?.position == .front }
    var showsLensButton: Bool { shownLens != nil && !onFront && backLenses.count > 1 }
    var showsAspectButton: Bool { onFront && shownLens?.hasSquareSensor == true }
    var landscape: Bool { iconRotation != 0 }

    /// What the button left of settings offers: the back lenses, or the front aspects in the same place.
    var pickerLabels: [String] {
        if showsAspectButton { return FrontAspect.allCases.map { $0.label(landscape: landscape) } }
        return showsLensButton ? backLenses.map { capabilities?.label(for: $0) ?? "" } : []
    }
    var pickerIndex: Int {
        showsAspectButton ? frontAspect.rawValue : backLenses.firstIndex { $0.id == shownLens?.id } ?? 0
    }
    var pickerLabel: String { pickerLabels.indices.contains(pickerIndex) ? pickerLabels[pickerIndex] : "" }
    /// The framing masked in the viewfinder: follows the finger while the aspect picker is open.
    var shownAspect: FrontAspect {
        guard showsAspectButton else { return .tall }
        return picker.flatMap { FrontAspect(rawValue: $0.hovered) } ?? frontAspect
    }

    /// Only what the lens can do. Basic stands in for ProRAW on a phone without it, and for both RAW modes on a lens
    /// without RAW (raw-pipeline › Capture modes, Lens without RAW).
    var modes: [CaptureMode] {
        guard let lens else { return [.proRAW, .veryRAW, .filmRAW] }
        guard lens.supportsRAW else { return [.basic, .filmRAW] }
        let phoneHasProRAW = capabilities?.lenses.contains(where: \.supportsProRAW) ?? true
        return CaptureMode.allCases.filter {
            switch $0 {
            case .proRAW: lens.supportsProRAW
            case .basic: !phoneHasProRAW
            case .veryRAW: lens.supportsBayerRAW
            case .filmRAW: true
            }
        }
    }
    func choose(_ next: CaptureMode) {
        chosenMode = next
        settleMode()
    }
    /// The chosen mode where the lens has it, else VeryRAW, else Basic. Readies the camera for it.
    private func settleMode() {
        let next = modes.contains(chosenMode) ? chosenMode : modes.contains(.veryRAW) ? .veryRAW : modes[0]
        if mode != next { mode = next }
        let kind = next.kind(on: lens)
        guard lens != nil, kind != preparedKind else { return }
        preparedKind = kind
        Task { do { try await service.prepare(kind, maxDimensions: Self.photoSize) } catch { notice = "\(error)" } }
    }
    /// Whether photos are saved as HDR or SDR; VeryRAW and Apple's own photo have no choice
    /// (capture-options › HDR default and availability).
    var showsHDR: Bool { mode == .proRAW || mode == .filmRAW }
    var showsControlsSwitch: Bool { mode == .filmRAW }
    var showsFilmControls: Bool { showsControlsSwitch && filmControls }
    var anyManual: Bool { expManual || wbManual || focusManual }
    /// The tabs shown, in their fixed order (layout › MANUAL controls only).
    var tabs: [ControlTab] { tabs(exp: expManual, wb: wbManual, focus: focusManual) }
    private func tabs(exp: Bool, wb: Bool, focus: Bool) -> [ControlTab] {
        var t: [ControlTab] = []
        if exp { t += [.iso, .shutter]; if hasAperture { t.append(.aperture) } }
        if wb { t.append(.wb) }
        if focus { t.append(.focus) }
        return t
    }
    /// APERTURE shows only on a lens whose f-number can be set (camera-device › Capability table).
    var hasAperture: Bool { lens?.hasVariableAperture ?? false }

    // MARK: control row

    func rowGeometry(_ m: ScreenMetrics, tabCount: Int? = nil) -> ControlRowGeometry {
        ControlRowGeometry(visibleWidth: m.width - 2 * ScreenMetrics.edgePadding, itemWidth: m.toggleWidth,
                           tabCount: tabCount ?? tabs.count, lockRequested: lockRequested)
    }
    func offset(_ g: ControlRowGeometry) -> CGFloat { g.clamp(rowX) }

    /// The selected tab: the picked one, or the nearest fully visible one when it is cut off.
    func selectedTab(_ g: ControlRowGeometry) -> ControlTab? {
        let t = tabs
        guard !t.isEmpty else { return nil }
        let picked = pickedTab.flatMap { t.firstIndex(of: $0) } ?? 0
        return t[g.follow(picked, at: g.clamp(rowX))]
    }

    func pick(_ tab: ControlTab, _ g: ControlRowGeometry) {
        guard let i = tabs.firstIndex(of: tab) else { return }
        pickedTab = tab
        rowX = g.reveal(i, from: g.clamp(rowX))
    }

    /// The toggle whose switch to AUTO is waiting for the tabs and strip to fade out, as it was the last MANUAL one.
    var closingToggle: String?
    /// How many of EXP, WB and FOCUS are MANUAL.
    var manualCount: Int { [expManual, wbManual, focusManual].filter { $0 }.count }

    func toggleExp(_ m: ScreenMetrics) { setManual(exp: !expManual, wb: wbManual, focus: focusManual, reveal: .iso, m) }
    func toggleWB(_ m: ScreenMetrics) { setManual(exp: expManual, wb: !wbManual, focus: focusManual, reveal: .wb, m) }
    func toggleFocus(_ m: ScreenMetrics) { setManual(exp: expManual, wb: wbManual, focus: !focusManual, reveal: .focus, m) }

    /// Turning a toggle to MANUAL selects its tab and scrolls just enough to show it (layout › New tabs come into view).
    private func setManual(exp: Bool, wb: Bool, focus: Bool, reveal tab: ControlTab, _ m: ScreenMetrics) {
        let turningOn = !tabs.contains(tab)
        let next = tabs(exp: exp, wb: wb, focus: focus)
        let g = rowGeometry(m, tabCount: next.count)
        if turningOn, let i = next.firstIndex(of: tab) {
            pickedTab = tab
            rowX = g.reveal(i, from: g.clamp(rowX))
        } else {
            rowX = g.clamp(rowX)
        }
        expManual = exp; wbManual = wb; focusManual = focus
    }

    func dragChanged(by dx: CGFloat, from start: CGFloat, _ g: ControlRowGeometry) {
        guard g.scrolls, !g.locked else { return }
        stopCoast()
        let raw = start - dx
        // Scrolling back away from the end cancels a pull in progress.
        if pulls > 0 && raw < g.maxOffset - 8 { resetPull() }
        dragging = true
        rowX = g.clamp(raw)
        overscroll = max(0, raw - g.maxOffset)
        // Rubber band: follows at about half speed at first, then slows until it stops at a 64 pt limit.
        let limit: CGFloat = 64
        stretch = raw < 0 ? -limit * tanh(-raw * 0.55 / limit) : 0
        if let sel = selectedTab(g) { pickedTab = sel }
    }

    /// A coast that meets an end runs a few points past it, slowing, then eases back: no spring, no wobble.
    private func bounceOff(speed v: CGFloat) {
        let past = (v < 0 ? -1 : 1) * min(14, max(4, abs(v) / 90))
        withAnimation(.easeOut(duration: 0.14)) { bounce = past } completion: {
            withAnimation(.smooth(duration: 0.45)) { self.bounce = 0 }
        }
    }

    /// Lets go of a stretch past the start end; call inside the spring that pulls the row back.
    func releaseStretch() { stretch = 0 }

    /// Stops a coast where it is, so a touch catches the row mid-glide.
    func stopCoast() {
        coaster?.stop()
        coaster = nil
        coasting = false
    }

    /// Momentum after a flick: the row keeps the release speed (points per second, positive to the right in the
    /// row) and slows as a scroll view does, one frame at a time, stopping at either end.
    func coast(velocity: CGFloat, _ g: ControlRowGeometry) {
        stopCoast()
        guard g.scrolls, !g.locked, abs(velocity) > 60 else { return }
        // Two thirds of the release speed, so the row glides calmly rather than flying.
        var v = velocity * 0.65
        if v < 0 { resetPull() }
        coasting = true
        coaster = FrameTicker { [weak self] dt in
            guard let self else { return false }
            let from = self.offset(g)
            let to = g.clamp(from + v * dt)
            self.rowX = to
            if let sel = self.selectedTab(g) { self.pickedTab = sel }
            // Speed falls by 0.25% per millisecond, a little faster than UIScrollView's normal 0.2%.
            v *= pow(0.9975, dt * 1000)
            let hitEnd = (v < 0 && to <= 0) || (v > 0 && to >= g.maxOffset)
            if hitEnd || abs(v) < 15 {
                self.coasting = false
                if hitEnd { self.bounceOff(speed: v) }
                // A flick into the lock end counts as the first pull.
                if hitEnd && v > 0 { self.armPull() }
                return false
            }
            return true
        }
    }

    /// A pull past the end counts once; a second within 2 s locks the row (layout › Pull to lock the control row).
    /// Otherwise a flick coasts on by `coast`, the distance the finger's speed would carry it.
    func dragEnded(_ g: ControlRowGeometry, coast: CGFloat = 0) {
        guard dragging else { return }
        let pulled = overscroll > 0
        let n = pulls + (overscroll >= ControlRowGeometry.pullDistance ? 1 : 0)
        dragging = false
        overscroll = 0
        pullReset?.cancel()
        if n >= 2 {
            pulls = 0
            lockRequested = true
            rowX = .greatestFiniteMagnitude
            return
        }
        pulls = n
        if !pulled {
            rowX = g.clamp(rowX + coast)
            if let sel = selectedTab(g) { pickedTab = sel }
        }
        if n == 1 { armPull() }
    }

    /// One pull counted; a second within 2 s locks the row.
    private func armPull() {
        pulls = 1
        pullReset?.cancel()
        pullReset = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.pulls = 0
        }
    }

    private func resetPull() {
        pullReset?.cancel()
        pulls = 0
    }

    func unlockRow() { lockRequested = false; pulls = 0 }

    func values(_ tab: ControlTab) -> [ScaleValue] { ControlScales.values(tab, for: lens) }
    /// The strip position: the lens's step nearest the chosen value.
    func index(_ tab: ControlTab) -> Int {
        let v = values(tab)
        guard let want = chosen[tab], !v.isEmpty else { return ControlScales.defaultIndex(tab, in: v) }
        if want.isInfinite { return v.lastIndex { $0.value.isInfinite } ?? v.count - 1 }
        return v.indices.min { abs(log(v[$0].value / want)) < abs(log(v[$1].value / want)) } ?? 0
    }
    func set(_ tab: ControlTab, index i: Int) {
        let v = values(tab)
        guard v.indices.contains(i) else { return }
        chosen[tab] = v[i].value
    }
    func step(_ tab: ControlTab, by d: Int) {
        let v = values(tab)
        guard !v.isEmpty else { return }
        set(tab, index: min(max(0, index(tab) + d), v.count - 1))
    }
    func valueLabel(_ tab: ControlTab) -> String {
        let v = values(tab)
        return v.isEmpty ? "–" : v[index(tab)].label
    }

    // MARK: lifecycle

    func activate() async {
        if started { await service.resume(); return }
        if needsPermission {
            let allowed = switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: true
            case .notDetermined: await AVCaptureDevice.requestAccess(for: .video)
            default: false
            }
            guard allowed else { notice = "Camera access is off."; return }
        }
        started = true
        listen()
        followDeviceOrientation()
        await service.setFrameSink(renderer)
        await service.setOrientationLayer(OrientationLayer(layer: renderer.orientationLayer))
        try? await service.prepare(mode.kind(on: nil), maxDimensions: Self.photoSize)
        capabilities = await service.start()
        settleMode()
        renderer.setLenses(capabilities?.lenses ?? [])
    }

    func deactivate() async {
        guard started else { return }
        await service.stop()
    }

    private func listen() {
        let events = service.events
        Task { [weak self] in
            for await event in events {
                guard let self else { return }
                switch event {
                case .running(let r): running = r
                case .interrupted(let reason): notice = reason
                case .lensChanged(let next):
                    lens = next
                    withAnimation(.smooth(duration: 0.3)) { settleMode() }
                    settleLens()
                    if next.position == .back { lastBackLensID = next.id }
                case .readiness(let r): ready = r
                case .shotReady, .photoReceived: break
                case .failed(let message): notice = message
                }
            }
        }
    }

    private func followDeviceOrientation() {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                switch UIDevice.current.orientation {
                case .portrait: self?.iconRotation = 0
                case .landscapeLeft: self?.iconRotation = 90
                case .landscapeRight: self?.iconRotation = -90
                default: break
                }
            }
        }
    }

    // MARK: actions

    func shutter() {
        let pressedAt = ContinuousClock.now
        let kind = mode.kind(on: lens)
        Task { do { try await service.press(kind, pressedAt: pressedAt) } catch { notice = "\(error)" } }
    }

    /// A tap selects the next lens or front aspect, wrapping round (layout › Lens switcher, Front aspect).
    func cyclePicker() {
        guard !pickerLabels.isEmpty else { return }
        pickOption((pickerIndex + 1) % pickerLabels.count)
    }

    func pickOption(_ i: Int) {
        if showsAspectButton {
            if let next = FrontAspect(rawValue: i) { frontAspect = next; shapeFront() }
        } else if backLenses.indices.contains(i) {
            select(backLenses[i])
        }
    }

    func openPicker(_ m: ScreenMetrics) {
        guard picker == nil, !pickerLabels.isEmpty else { return }
        picker = PickerDrag(count: pickerLabels.count, current: pickerIndex, buttonX: m.pickerButtonX, rowWidth: m.rowWidth)
    }
    func movePicker(_ dx: CGFloat) {
        picker?.move(dx)
        shapeFront()
    }
    /// Letting go keeps the option under the finger; a cancelled touch keeps the old one.
    func closePicker(keep: Bool) {
        guard let open = picker else { return }
        if keep { pickOption(open.hovered) }
        picker = nil
        shapeFront()
    }

    /// Sets the front sensor to the framing on screen, live while the picker is open; one change at a time, ending on
    /// the latest.
    private func shapeFront() {
        guard showsAspectButton else { return }
        let wide = shownAspect == .wide
        guard wide != frontWide else { return }
        frontWide = wide
        if let id = shownLens?.id { animatePreview(to: id) }
        guard !shaping else { return }
        shaping = true
        Task {
            var set = !wide
            while set != frontWide {
                let want = frontWide
                do { try await service.setFrontWide(want) } catch { notice = "\(error)" }
                set = want
            }
            shaping = false
        }
    }

    func flipCamera() {
        guard let capabilities else { return }
        let target = onFront ? (lastBackLensID.flatMap { capabilities[$0] } ?? capabilities.mainLens) : capabilities.frontLens
        if let target { select(target) }
    }

    private func select(_ next: LensCapabilities) {
        guard next.id != shownLens?.id else { return }
        wantedLens = next
        animatePreview(to: next.id)
        guard !selecting else { return }
        selecting = true
        // One switch at a time; quick taps in between go straight to the last lens asked for.
        Task {
            var running = lens?.id
            while let want = wantedLens, want.id != running {
                do {
                    try await service.select(lensID: want.id)
                    running = want.id
                } catch {
                    notice = "\(error)"
                    if wantedLens?.id == want.id {
                        wantedLens = nil
                        if let lens { animatePreview(to: lens.id) }
                    }
                }
            }
            selecting = false
            settleLens()
        }
    }

    /// Zooms or fades the viewfinder to a lens in the front shape in use (layout › Lens and aspect transitions).
    private func animatePreview(to lensID: String) {
        let wide = frontWide && capabilities?[lensID]?.hasSquareSensor == true
        renderer.transition(to: PreviewLook(lensID: lensID, wide: wide), reduceMotion: UIAccessibility.isReduceMotionEnabled)
    }

    /// Drops the wanted lens once it is the one running.
    private func settleLens() {
        if !selecting, wantedLens?.id == lens?.id { wantedLens = nil }
    }
}

/// Calls `tick` once per screen refresh with the seconds since the last one, until it returns false.
@MainActor final class FrameTicker: NSObject {
    private var link: CADisplayLink?
    private let tick: (CGFloat) -> Bool
    private var last: CFTimeInterval?

    init(_ tick: @escaping (CGFloat) -> Bool) {
        self.tick = tick
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func step(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        defer { last = now }
        guard let last else { return }
        if !tick(CGFloat(now - last)) { stop() }
    }

    func stop() {
        link?.invalidate()
        link = nil
    }
}
