import CoreGraphics
import Testing
@testable import someCamera

/// Control row geometry, scales and toggles (layout › Scrollable control row, Pull to lock the control row,
/// New tabs come into view, Value strip shows only real steps).
@Suite("Control row")
@MainActor
struct ControlRowTests {
    /// 6.3-inch Pro: 402 pt wide, 59 pt items.
    static let pro = ScreenMetrics(width: 402, height: 874, safeTop: 62, safeBottom: 34)
    static let se = ScreenMetrics(width: 375, height: 667, safeTop: 0, safeBottom: 0)

    func makeModel() throws -> CameraScreenModel {
        let fake = FakeCaptureService(capabilities: try CameraCapabilities.fixture(named: "synthetic-three-lens"))
        return CameraScreenModel(service: fake, needsPermission: false)
    }

    func geometry(_ m: ScreenMetrics, tabs: Int, locked: Bool = false) -> ControlRowGeometry {
        ControlRowGeometry(visibleWidth: m.width - 24, itemWidth: m.toggleWidth(aperture: false), tabCount: tabs, lockRequested: locked)
    }

    @Test("Toggle and tab widths match the spec on the 6.3-inch Pro, 6.9-inch Pro Max and SE")
    func widths() {
        let max = ScreenMetrics(width: 440, height: 956, safeTop: 62, safeBottom: 34)
        #expect([Self.pro, max, Self.se].map { $0.toggleWidth(aperture: false) } == [72, 80, 67])
        #expect([Self.pro, max, Self.se].map { $0.toggleWidth(aperture: true) } == [59, 66, 55])
    }

    @Test("The row scrolls only when wider than the screen", arguments: [0, 1, 2, 3, 4])
    func scrollsOnlyWhenWide(_ tabs: Int) {
        let g = geometry(Self.pro, tabs: tabs)
        #expect(g.scrolls == (tabs > 2))
        if !g.scrolls { #expect(g.maxOffset == 0) }
    }

    @Test("A lock set earlier doesn't apply while the row fits")
    func lockOnlyWhileScrolling() {
        #expect(!geometry(Self.pro, tabs: 2, locked: true).locked)
        #expect(geometry(Self.pro, tabs: 4, locked: true).locked)
    }

    @Test("Locked, the tabs sit exactly centred on every screen size", arguments: [pro, se])
    func lockedTabsCentred(_ m: ScreenMetrics) {
        let g = geometry(m, tabs: 4, locked: true)
        let x = g.clamp(0)
        let left = g.tabX(0) - x
        let right = g.visibleWidth - (g.tabX(3) + g.itemWidth - x)
        #expect(abs(left - right) < 0.5)
    }

    @Test("A cut-off selected tab hands selection to the nearest fully visible one")
    func selectionFollowsScroll() {
        let g = geometry(Self.pro, tabs: 4)
        // At 0, the last tab is cut off; selection moves left to the nearest fully visible tab.
        #expect(!g.fullyVisible(3, at: 0))
        let sel = g.follow(3, at: 0)
        #expect(sel < 3 && g.fullyVisible(sel, at: 0))
        // Scrolled to the end, it stays.
        #expect(g.follow(3, at: g.maxOffset) == 3)
    }

    @Test("Turning WB to MANUAL selects WB and scrolls it fully into view")
    func wbComesIntoView() throws {
        let model = try makeModel()
        model.toggleExp(Self.pro)
        model.toggleFocus(Self.pro)
        model.toggleWB(Self.pro)
        let g = model.rowGeometry(Self.pro)
        #expect(model.selectedTab(g) == .wb)
        #expect(g.fullyVisible(model.tabs.firstIndex(of: .wb)!, at: model.offset(g)))
    }

    @Test("Turning EXP to MANUAL inserts ISO and SHUTTER after the toggles and selects ISO")
    func expInsertsTabs() throws {
        let model = try makeModel()
        model.toggleExp(Self.pro)
        #expect(model.tabs == [.iso, .shutter])
        #expect(model.selectedTab(model.rowGeometry(Self.pro)) == .iso)
        #expect(model.offset(model.rowGeometry(Self.pro)) == 0)
    }

    @Test("Two pulls past the end lock the row; tapping the lock unlocks it")
    func pullToLock() throws {
        let model = try makeModel()
        model.toggleExp(Self.pro); model.toggleWB(Self.pro); model.toggleFocus(Self.pro)
        var g = model.rowGeometry(Self.pro)
        for _ in 0..<2 {
            model.dragChanged(by: -(g.maxOffset + 40), from: 0, g)
            model.dragEnded(g)
            g = model.rowGeometry(Self.pro)
        }
        #expect(g.locked)
        model.dragChanged(by: 100, from: model.offset(g), g)
        #expect(model.offset(g) == g.maxOffset, "a locked row doesn't scroll")
        model.unlockRow()
        #expect(!model.rowGeometry(Self.pro).locked)
    }

    @Test("A short pull doesn't count")
    func shortPull() throws {
        let model = try makeModel()
        model.toggleExp(Self.pro); model.toggleWB(Self.pro); model.toggleFocus(Self.pro)
        let g = model.rowGeometry(Self.pro)
        for _ in 0..<3 {
            model.dragChanged(by: -(g.maxOffset + 10), from: 0, g)
            model.dragEnded(g)
        }
        #expect(!model.rowGeometry(Self.pro).locked)
    }

    @Test("Strips show only standard steps inside the lens's range", arguments: CapabilityTests.fixtures)
    func stripsWithinLens(_ name: String) throws {
        for lens in try CameraCapabilities.fixture(named: name).lenses {
            let iso = ControlScales.values(.iso, for: lens).map(\.value)
            #expect(!iso.isEmpty)
            #expect(iso.allSatisfy { ControlScales.iso.contains($0) })
            #expect(iso.first! >= Double(lens.minISO) / 1.13 && iso.last! <= Double(lens.maxISO) * 1.13)
            let ss = ControlScales.values(.shutter, for: lens).map(\.value)
            #expect(!ss.isEmpty)
            #expect(ss.first! >= lens.minExposureSeconds / 1.13 && ss.last! <= lens.maxExposureSeconds * 1.13)
        }
    }

    @Test("A value carries over to the nearest real step on another lens")
    func valueClampsToLens() throws {
        let table = try CameraCapabilities.fixture(named: "iPhone19,2")
        let model = try makeModel()
        model.lens = table.lenses.max { $0.maxISO < $1.maxISO }
        let top = model.values(.iso).count - 1
        model.set(.iso, index: top)
        model.lens = table.lenses.min { $0.maxISO < $1.maxISO }
        let v = model.values(.iso)
        #expect(v.indices.contains(model.index(.iso)))
        #expect(v[model.index(.iso)].value <= Double(model.lens!.maxISO) * 1.13)
    }
}
