import AVFoundation
import Observation
import UIKit

enum CaptureMode: String, CaseIterable, Identifiable, Sendable {
    case proRAW = "ProRAW", veryRAW = "VeryRAW", filmRAW = "FilmRAW"
    var id: String { rawValue }
    var rawKind: RawKind { self == .proRAW ? .proRAW : .bayer }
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

    var mode = CaptureMode.veryRAW {
        didSet {
            guard mode.rawKind != oldValue.rawKind else { return }
            let kind = mode.rawKind
            Task { do { try await service.prepare(kind, maxDimensions: nil) } catch { notice = "\(error)" } }
        }
    }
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
    private(set) var pulls = 0
    private(set) var lockRequested = false
    /// The value chosen on each tab. The strip shows the lens's nearest real step, so a lens switch never
    /// leaves a value the lens can't set (layout › Value strip shows only real steps).
    private(set) var chosen: [ControlTab: Double] = [:]
    /// Icon rotation for how the phone is held; the layout itself stays portrait (layout › Rotation).
    var iconRotation: Double = 0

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
    var onFront: Bool { lens?.position == .front }
    var showsLensButton: Bool { !onFront && backLenses.count > 1 }
    var lensLabel: String { lens.flatMap { capabilities?.label(for: $0) } ?? "" }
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
    /// No lens in the capability table reports a variable aperture yet.
    var hasAperture: Bool { false }

    // MARK: control row

    func rowGeometry(_ m: ScreenMetrics, tabCount: Int? = nil) -> ControlRowGeometry {
        ControlRowGeometry(visibleWidth: m.width - 2 * ScreenMetrics.edgePadding, itemWidth: m.toggleWidth(aperture: hasAperture),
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
        let raw = start - dx
        dragging = true
        rowX = g.clamp(raw)
        overscroll = max(0, raw - g.maxOffset)
        if let sel = selectedTab(g) { pickedTab = sel }
    }

    /// A pull past the end counts once; a second within 2 s locks the row (layout › Pull to lock the control row).
    func dragEnded(_ g: ControlRowGeometry) {
        guard dragging else { return }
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
        if n == 1 {
            pullReset = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                self?.pulls = 0
            }
        }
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
        capabilities = await service.start()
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
        let kind = mode.rawKind
        Task { do { try await service.press(kind, pressedAt: pressedAt) } catch { notice = "\(error)" } }
    }

    /// A tap selects the next lens, wrapping round (layout › Lens switcher).
    func nextLens() {
        let lenses = backLenses
        guard let lens, let i = lenses.firstIndex(of: lens), !lenses.isEmpty else { return }
        select(lenses[(i + 1) % lenses.count])
    }

    func flipCamera() {
        guard let capabilities else { return }
        let target = onFront ? (lastBackLensID.flatMap { capabilities[$0] } ?? capabilities.mainLens) : capabilities.frontLens
        if let target { select(target) }
    }

    private func select(_ next: LensCapabilities) {
        guard next.id != lens?.id else { return }
        Task { do { try await service.select(lensID: next.id) } catch { notice = "\(error)" } }
    }
}
