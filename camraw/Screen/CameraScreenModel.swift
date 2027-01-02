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

/// The control row's state, shared by every capture mode (exposure › Auto and manual toggles).
struct ManualControls: Equatable {
    var exp = false, wb = false, focus = false
    /// The value chosen on each tab; 0 is AUTO. The strip shows the lens's nearest real step, so a lens switch never
    /// leaves a value the lens can't set (layout › Value strip shows only real steps).
    var chosen: [ControlTab: Double] = [:]
    /// Focus while MANUAL, by lens, as a lens position from 0 to 1 (focus › Focus modes).
    var focusAt: [String: Double] = [:]
    /// Exposure compensation in ⅓ stops.
    var ev = 0
}

/// What touch-and-hold locked on a lens (layout › Tap to focus, exposure and lock).
struct PointLock: Equatable {
    var point: FocusPoint
    var meter, focus: Bool
    var label: String { meter && focus ? "AE/AF LOCK" : meter ? "AE LOCK" : "AF LOCK" }
}

/// The tapped focus and metering point, as a fraction of the viewfinder.
struct FocusPoint: Equatable {
    var at: CGPoint
    /// Tells one tap from the next, so an old one's timer can't hide a new one.
    var id: Int
}

/// UI state for the camera screen. Main actor only; all camera work is in the capture service.
@Observable @MainActor
final class CameraScreenModel {
    var capabilities: CameraCapabilities?
    var lens: LensCapabilities?
    var running = false
    var ready = false
    var notice: String?
    /// Camera or Photos access the user turned off; the no-access screen shows while there is any.
    private(set) var noAccess: NoAccess = []

    /// The mode in use. Set through `choose`, so a lens without it can fall back and later return to it.
    private(set) var mode = CaptureMode.proRAW
    private(set) var chosenMode = CaptureMode.proRAW
    /// The film side of the controls switch is selected (layout › Controls switch).
    var filmControls = false
    /// Basic's largest size, 24 MP. ProRAW has no limit: it uses the lens's largest (raw-pipeline › ProRAW settings).
    private static let basicSize = PhotoDimensions(width: 5712, height: 4284)
    private static func sizeLimit(_ kind: CaptureKind) -> PhotoDimensions? { kind == .processed ? basicSize : nil }
    @ObservationIgnored private var preparedKind: CaptureKind?
    /// Photos taken; the viewfinder dips to black at each (layout › Shutter feedback).
    private(set) var shots = 0
    /// Kept across launches, and on a lens without a flash (capture-options › Flash).
    var flashOn = false {
        didSet {
            guard flashOn != oldValue else { return }
            settings?.set(flashOn, forKey: Self.flashKey)
            flashChanged()
        }
    }
    private static let flashKey = "flash"
    var showsFlash: Bool { lens?.hasFlash ?? true }
    /// The library's newest photo; nil before it is read, or with an empty library.
    private(set) var lastPhoto: UIImage?
    var hdrOn = true
    var timer = SelfTimer.off
    private var controls = ManualControls()
    /// The MANUAL values are kept while flash is on, and back once it is off.
    var expManual: Bool { controls.exp && !flashSetsExposure }
    /// iOS sets the exposure of a flash photo itself, so EXP is greyed out (capture-options › Flash).
    var flashSetsExposure: Bool { flashOn && showsFlash }
    var wbManual: Bool { controls.wb && !flashSetsWB }
    /// In ProRAW it writes its own white balance into a flash photo too, so WB is greyed out as well.
    var flashSetsWB: Bool { flashSetsExposure && mode == .proRAW }
    var focusManual: Bool { controls.focus }
    /// Exposure compensation in ⅓ stops; none while EXP is MANUAL.
    var ev: Int { expManual ? 0 : controls.ev }
    static let evRange = -9...9
    /// Points of sliding per ⅓ stop (exposure › Exposure compensation gesture).
    static let evPitch: CGFloat = 12
    private(set) var focusPoint: FocusPoint?
    @ObservationIgnored private var touch: (id: Int, moved: Bool, from: Int)?
    @ObservationIgnored private var touches = 0
    @ObservationIgnored private var hidePoint: Task<Void, Never>?
    /// How long the focus point stays after a touch. Tests set it longer.
    @ObservationIgnored var pointStays: Duration = .seconds(3)
    /// The lock on each lens; each keeps its own while another is in use.
    private var locks: [String: PointLock] = [:]
    var lock: PointLock? { lens.flatMap { locks[$0.id] } }
    /// How long a still finger takes to lock.
    @ObservationIgnored var holdTime: Duration = .milliseconds(500)
    @ObservationIgnored private var holding: Task<Void, Never>?
    @ObservationIgnored private var pointing: Task<Void, Never>?
    /// The last focus position shown, for a lens that is still finding its own.
    @ObservationIgnored private var shownFocus = 0.5
    @ObservationIgnored private var sent = CameraControls()
    @ObservationIgnored private var sending: Task<Void, Never>?
    /// The tab the user picked; the row shows the nearest fully visible tab if this one is cut off.
    var pickedTab: ControlTab?
    /// The screen's sizes, set by the control area, for scrolling the row when the lens changes its tabs.
    @ObservationIgnored var metrics: ScreenMetrics?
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
    @ObservationIgnored private let cameraAccess: CameraAccess
    /// Saves photos to the library; none with the fake camera, unless it asks for access.
    @ObservationIgnored private let writer: Writer?
    @ObservationIgnored private let library: LastPhoto?
    /// Where choices are kept between launches; tests don't keep them.
    @ObservationIgnored private let settings: UserDefaults?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var showing: Task<Void, Never>?
    @ObservationIgnored private var lastBackLensID: String?
    @ObservationIgnored private var orientationObserver: NSObjectProtocol?
    @ObservationIgnored private var pullReset: Task<Void, Never>?

    init(service: CaptureServicing, writer: Writer? = nil, lastPhoto: LastPhoto? = nil, settings: UserDefaults? = nil,
         needsPermission: Bool, cameraAccess: CameraAccess = .system) {
        self.service = service
        self.needsPermission = needsPermission
        self.cameraAccess = cameraAccess
        self.writer = writer
        self.library = lastPhoto
        self.settings = settings
        flashOn = settings?.bool(forKey: Self.flashKey) ?? false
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

    /// Only what the lens can do. Basic stands in for ProRAW on a lens without it, and for both RAW modes on a lens
    /// without RAW (raw-pipeline › Capture modes, Lens without RAW).
    var modes: [CaptureMode] {
        guard let lens else { return [.proRAW, .veryRAW, .filmRAW] }
        guard lens.supportsRAW else { return [.basic, .filmRAW] }
        return CaptureMode.allCases.filter {
            switch $0 {
            case .proRAW: lens.supportsProRAW
            case .basic: !lens.supportsProRAW
            case .veryRAW: lens.supportsBayerRAW
            case .filmRAW: true
            }
        }
    }
    func choose(_ next: CaptureMode) {
        chosenMode = next
        settleMode()
    }
    /// The chosen mode where the lens has it, else the first: Basic and ProRAW stand in for each other, and Basic for VeryRAW.
    private func settleMode() {
        let next = modes.contains(chosenMode) ? chosenMode : modes[0]
        let shown = tabs
        if mode != next { mode = next }
        if tabs != shown { keepTab() }
        sendControls()
        let kind = next.kind(on: lens)
        guard lens != nil, kind != preparedKind else { return }
        preparedKind = kind
        Task { do { try await service.prepare(kind, maxDimensions: Self.sizeLimit(kind)) } catch { notice = "\(error)" } }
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

    /// A lens can add or remove APERTURE; the row scrolls so the tab in use stays selected and on screen.
    private func keepTab() {
        guard let metrics, !tabs.isEmpty else { return }
        stopCoast()
        let g = rowGeometry(metrics)
        rowX = g.reveal(pickedTab.flatMap { tabs.firstIndex(of: $0) } ?? 0, from: g.clamp(rowX))
    }

    /// The toggle whose switch to AUTO is waiting for the tabs and strip to fade out, as it was the last MANUAL one.
    var closingToggle: String?
    /// How many of EXP, WB and FOCUS are MANUAL.
    var manualCount: Int { [expManual, wbManual, focusManual].filter { $0 }.count }

    func toggleExp(_ m: ScreenMetrics) {
        guard !flashSetsExposure else { return }
        setManual(exp: !expManual, wb: wbManual, focus: focusManual, reveal: .iso, m)
    }
    func toggleWB(_ m: ScreenMetrics) {
        guard !flashSetsWB else { return }
        setManual(exp: expManual, wb: !wbManual, focus: focusManual, reveal: .wb, m)
    }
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
        let expOn = exp && !expManual, wbOn = wb && !wbManual, focusOn = focus && !focusManual
        let backToAuto = (expManual && !exp) || (focusManual && !focus)
        // Compensation belongs to one stretch of AUTO; it never comes back after MANUAL.
        if exp != expManual { controls.ev = 0 }
        if !flashSetsExposure { controls.exp = exp }
        if !flashSetsWB { controls.wb = wb }
        controls.focus = focus
        if !focus { controls.focusAt = [:] }
        // A control set by hand is no longer locked; one back on AUTO leaves nothing behind.
        locks = backToAuto ? [:] : locks.compactMapValues { l in
            var l = l
            l.meter = l.meter && !exp; l.focus = l.focus && !focus
            return l.meter || l.focus ? l : nil
        }
        hideFocusPoint()
        if backToAuto { return handBack() }
        guard expOn || wbOn || focusOn else { return sendControls() }
        // MANUAL starts from what AUTO was using, so nothing jumps.
        let chosen = controls.chosen
        sending = Task { [before = sending] in
            await before?.value
            if focusOn { await holdFocus(settled: false) }
            let now = await service.reading()
            if let now { start(from: now, exp: expOn, wb: wbOn, unless: chosen) }
            await send()
        }
    }

    /// The camera takes over from the whole scene, not from an earlier tap.
    private func handBack() {
        sending = Task { [before = sending] in
            await before?.value
            await send()
            await service.setPoint(nil, meter: !expManual, focus: !focusManual)
        }
    }

    /// Flash takes EXP, and WB in ProRAW, from MANUAL to AUTO, and back to the same values once it is off.
    private func flashChanged() {
        guard showsFlash else { return }
        keepTab()
        guard controls.exp else { return sendControls() }
        controls.ev = 0
        locks = flashOn ? [:] : locks.compactMapValues { l in
            var l = l
            l.meter = false
            return l.focus ? l : nil
        }
        hideFocusPoint()
        if flashOn { handBack() } else { sendControls() }
    }

    /// Sets the values a control starts MANUAL with (exposure › AUTO mode, White balance). A control the user has
    /// already moved since `before` keeps its values.
    private func start(from now: ExposureReading, exp: Bool, wb: Bool, unless before: [ControlTab: Double]) {
        guard let lens else { return }
        var c = controls
        func untouched(_ tabs: ControlTab...) -> Bool { tabs.allSatisfy { c.chosen[$0] == before[$0] } }
        if exp, untouched(.iso, .shutter, .aperture),
           let set = ExposureProgram.settings(iso: now.iso, seconds: now.seconds, on: lens) {
            c.chosen[.iso] = set.iso
            c.chosen[.shutter] = set.seconds
            c.chosen[.aperture] = now.aperture
        }
        if wb, untouched(.wb) { c.chosen[.wb] = now.kelvin }
        controls = c
    }

    /// Takes over the lens's focus where it is, unless the strip has moved already.
    private func holdFocus(settled: Bool) async {
        guard let id = lens?.id else { return }
        let position = await service.holdPosition(settled: settled)
        guard let position, focusManual, lens?.id == id, controls.focusAt[id] == nil else { return }
        controls.focusAt[id] = position
        shownFocus = position
    }

    /// What the camera should be set to, on the running lens's own scales.
    private var wanted: CameraControls {
        var c = CameraControls(exposure: .auto(thirds: ev), kelvin: wbManual ? value(.wb) : nil,
                               focus: focusManual ? controls.focusAt : nil)
        if expManual, let iso = value(.iso), let seconds = value(.shutter) {
            c.exposure = .manual(iso: iso, seconds: seconds, aperture: value(.aperture))
        }
        return c
    }
    /// A tab's value; nil for a control the lens doesn't have.
    private func value(_ tab: ControlTab) -> Double? {
        if let range = range(tab) { return ControlScales.value(tab, at: place(tab), in: range) }
        let v = values(tab)
        return v.isEmpty ? nil : v[index(tab)].value
    }

    /// Hands the camera the latest settings, one change at a time; a fast scroll skips the values in between.
    private func sendControls() {
        guard lens != nil, wanted != sent else { return }
        sending = Task { [before = sending] in
            await before?.value
            await send()
        }
    }
    private func send() async {
        let next = wanted
        guard next != sent else { return }
        sent = next
        await service.apply(next)
    }

    // MARK: tap and sun slider

    /// The label on the EXP toggle: the compensation while there is any.
    var expLabel: String { ev == 0 ? "EXP" : "EXP " + ExposureProgram.label(thirds: ev) }
    /// The sun shows only while exposure is AUTO (exposure › Exposure compensation gesture).
    var showsSun: Bool { !expManual }
    /// A tap meters only: a circle instead of the focus square.
    var metersOnly: Bool { !expManual && focusManual }

    /// A finger on the viewfinder. The first touch places the point at once; with a point showing, a slide adjusts it
    /// and only a tap moves it. Up is up as the phone is held.
    func touchViewfinder(at p: CGPoint, moved: CGSize) {
        guard !(expManual && focusManual) else { return }
        if touch == nil {
            touches += 1
            touch = (touches, false, ev)
            hidePoint?.cancel()
            if focusPoint == nil { place(p) }
            let id = touches
            holding?.cancel()
            holding = Task { [weak self, holdTime] in
                try? await Task.sleep(for: holdTime)
                guard !Task.isCancelled else { return }
                self?.lockPoint(at: p, touch: id)
            }
        }
        // A finger that slides isn't holding still, sun or no sun.
        if hypot(moved.width, moved.height) > 8 { touch?.moved = true; holding?.cancel() }
        guard let t = touch, showsSun else { return }
        let up = switch iconRotation {
        case 90: moved.width
        case -90: -moved.width
        default: -moved.height
        }
        let steps = Int((up / Self.evPitch).rounded())
        guard t.moved else { return }
        let next = min(max(t.from + steps, Self.evRange.lowerBound), Self.evRange.upperBound)
        if next != controls.ev { controls.ev = next; sendControls() }
    }

    /// VoiceOver's way to the sun slider.
    func stepEV(_ d: Int) {
        guard !expManual else { return }
        controls.ev = min(max(controls.ev + d, Self.evRange.lowerBound), Self.evRange.upperBound)
        sendControls()
    }

    func endTouch(at p: CGPoint) {
        guard let t = touch else { return }
        touch = nil
        holding?.cancel()
        if !t.moved, focusPoint?.id != t.id { place(p) }
        guard lock == nil else { return }
        hidePoint = Task { [weak self, pointStays] in
            try? await Task.sleep(for: pointStays)
            guard !Task.isCancelled else { return }
            self?.focusPoint = nil
        }
    }

    private func place(_ p: CGPoint) {
        guard let q = picturePoint(p) else { return }
        focusPoint = FocusPoint(at: p, id: touches)
        if let lens { locks[lens.id] = nil }
        let meter = !expManual, focus = !focusManual
        pointing = Task { [before = pointing] in
            await before?.value
            await service.setPoint(q, meter: meter, focus: focus)
        }
    }

    /// The finger has held still: lock what the tap controls, where it is.
    private func lockPoint(at p: CGPoint, touch id: Int) {
        guard let t = touch, t.id == id, !t.moved, let lens else { return }
        if focusPoint?.id != id { place(p) }
        guard let point = focusPoint, point.id == id else { return }
        let next = PointLock(point: point, meter: !expManual, focus: !focusManual)
        locks[lens.id] = next
        pointing = Task { [before = pointing] in
            await before?.value
            if await !service.lock(meter: next.meter, focus: next.focus), locks[lens.id] == next {
                locks[lens.id] = nil
                hideFocusPoint()
            }
        }
    }
    /// A viewfinder point in the picture itself, which the front camera's wide shape shows between bars.
    private func picturePoint(_ p: CGPoint) -> CGPoint? {
        guard shownAspect == .wide else { return p }
        // 4:3 in a 3:4 view: the picture is 9/16 of the height.
        let y = (p.y - 0.5) * 16 / 9 + 0.5
        return (0...1).contains(y) ? CGPoint(x: p.x, y: y) : nil
    }
    private func hideFocusPoint() {
        hidePoint?.cancel()
        holding?.cancel()
        // A lock keeps its point on screen.
        focusPoint = lock?.point
        touch = nil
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
        guard let want = controls.chosen[tab], !v.isEmpty else { return ControlScales.defaultIndex(tab, in: v) }
        return v.indices.min { abs(log(v[$0].value / want)) < abs(log(v[$1].value / want)) } ?? 0
    }
    func set(_ tab: ControlTab, index i: Int) {
        let v = values(tab)
        guard v.indices.contains(i) else { return }
        controls.chosen[tab] = v[i].value
        sendControls()
    }
    func step(_ tab: ControlTab, by d: Int) {
        let v = values(tab)
        guard !v.isEmpty else { return }
        set(tab, index: min(max(0, index(tab) + d), v.count - 1))
    }
    func range(_ tab: ControlTab) -> ClosedRange<Double>? { ControlScales.range(tab, for: lens) }
    /// Where the marker is along WB's or FOCUS's ruler, 0 to 1.
    func place(_ tab: ControlTab) -> Double {
        guard let range = range(tab) else { return 0 }
        let value = tab == .focus ? lens.flatMap { controls.focusAt[$0.id] } ?? shownFocus : controls.chosen[tab] ?? 5500
        return ControlScales.place(tab, of: value, in: range)
    }
    func set(_ tab: ControlTab, place: Double) {
        guard let lens, let range = range(tab) else { return }
        let value = ControlScales.value(tab, at: place, in: range)
        if tab == .focus {
            controls.focusAt[lens.id] = value
            shownFocus = value
        } else {
            controls.chosen[tab] = value
        }
        sendControls()
    }
    func valueLabel(_ tab: ControlTab) -> String {
        if ControlScales.isRuler(tab) {
            guard let value = value(tab) else { return "–" }
            return tab == .wb ? "\(Int((value / 10).rounded()) * 10)K" : String(Int((value * 100).rounded()))
        }
        let v = values(tab)
        return v.isEmpty ? "–" : v[index(tab)].label
    }

    // MARK: lifecycle

    func activate() async {
        if needsPermission { await cameraAccess.ask() }
        // Photos is asked for even without the camera, so the screen can name both.
        if cameraOff { await writer?.askForAccess() }
        guard await checkAccess() else { return }
        // The prompts closing activate the app again, so another call may have got here first.
        if started {
            await service.resume()
            savePhotos()
            showLastPhoto()
            return
        }
        started = true
        listen()
        followDeviceOrientation()
        await service.setFrameSink(renderer)
        await service.setOrientationLayer(OrientationLayer(layer: renderer.orientationLayer))
        let kind = mode.kind(on: nil)
        try? await service.prepare(kind, maxDimensions: Self.sizeLimit(kind))
        capabilities = await service.start()
        settleMode()
        sendControls()
        renderer.setLenses(capabilities?.lenses ?? [])
        await askForPhotos()
    }

    /// Photos access comes right after the camera's (camera-device › Permission handling). Then shots left from last time
    /// are saved.
    private func askForPhotos() async {
        await writer?.askForAccess()
        guard await checkAccess() else { return }
        savePhotos()
        showLastPhoto()
    }

    private func showLastPhoto() {
        guard let library, showing == nil else { return }
        library.start()
        showing = Task { [weak self] in
            for await picture in library.pictures { self?.lastPhoto = picture }
        }
    }

    private var cameraOff: Bool { needsPermission && cameraAccess.isOff() }

    /// Shows or hides the no-access screen. The camera doesn't run behind it. False while something is off.
    private func checkAccess() async -> Bool {
        var off: NoAccess = []
        if cameraOff { off.insert(.camera) }
        if writer?.accessIsOff == true { off.insert(.photos) }
        noAccess = off
        if !off.isEmpty, started { await service.stop() }
        return off.isEmpty
    }

    private func savePhotos() {
        guard let writer else { return }
        Task { await writer.saveAll() }
    }

    /// Asks iOS for time to finish the shots already taken (performance › Develop and save in the background). Whatever it
    /// cuts off is on disk for next time.
    func deactivate() async {
        guard started else { return }
        var id = UIBackgroundTaskIdentifier.invalid
        func end() {
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
        id = UIApplication.shared.beginBackgroundTask(withName: "Saving photos") { end() }
        await service.stop()
        await writer?.saveAll()
        if id != .invalid { end() }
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
                    let changed = next.id != lens?.id
                    lens = next
                    if changed {
                        hideFocusPoint()
                        keepTab()
                        // The first time on this lens it focuses by itself once, then holds.
                        if focusManual, controls.focusAt[next.id] == nil {
                            Task { [weak self] in
                                await self?.holdFocus(settled: true)
                                self?.sendControls()
                            }
                        }
                    }
                    withAnimation(.smooth(duration: 0.3)) { self.settleMode() }
                    settleLens()
                    if next.position == .back { lastBackLensID = next.id }
                case .readiness(let r): ready = r
                case .pointReset: hideFocusPoint()
                case .captured: shots += 1
                case .stored: savePhotos()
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
        let kind = mode.kind(on: lens), flash = flashOn && showsFlash
        // A value changed just before the press counts for it.
        Task { [sending] in
            await sending?.value
            do { try await service.press(kind, flash: flash, pressedAt: pressedAt) } catch { notice = "\(error)" }
        }
    }

    /// Stands in for the photo viewer until it is built. Apple doesn't document the address, so only debug builds use it.
    func openLastPhoto() {
        #if DEBUG
        if let photos = URL(string: "photos-redirect://") { UIApplication.shared.open(photos) }
        #endif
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
