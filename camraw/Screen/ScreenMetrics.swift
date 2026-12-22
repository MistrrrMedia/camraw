import CoreGraphics

/// Every size on the camera screen, from the screen size and safe area, as the design canvas computes them
/// (Camera.dc.html). Compact is the small-phone variant: less than 170 pt left below the viewfinder.
struct ScreenMetrics: Equatable {
    var width: CGFloat
    var height: CGFloat
    var safeTop: CGFloat
    var safeBottom: CGFloat

    static let topBarHeight: CGFloat = 40
    static let edgePadding: CGFloat = 12
    static let gap: CGFloat = 4

    var viewfinderTop: CGFloat { safeTop + Self.topBarHeight }
    /// The viewfinder is always the full 3:4 frame, full width (layout › Full frame visible).
    var viewfinderHeight: CGFloat { (width * 4 / 3).rounded() }
    var controlsTop: CGFloat { viewfinderTop + viewfinderHeight }
    var controlsHeight: CGFloat { height - controlsTop - safeBottom }
    var compact: Bool { controlsHeight < 170 }

    var tabRowHeight: CGFloat { compact ? 36 : 46 }
    var rulerHeight: CGFloat { compact ? 34 : 56 }
    var shutterRowHeight: CGFloat { compact ? 54 : 84 }
    var shutterSize: CGFloat { compact ? 42 : 68 }
    /// Thumbnail, controls switch, lens and settings buttons (layout › Shutter row arrangement).
    var sideButton: CGFloat { compact ? 34 : 44 }
    /// One side of the controls switch; narrower where the shutter row is short of room.
    var switchSegment: CGFloat { compact || small ? 36 : 40 }
    /// The shutter row inside the edge padding, and the centre of its lens button, 8 pt left of settings.
    var rowWidth: CGFloat { width - 2 * Self.edgePadding }
    var pickerButtonX: CGFloat { rowWidth - sideButton * 1.5 - 8 }
    /// SE and mini: unselected modes drop RAW and the timer badge sits further in.
    var small: Bool { width < 380 }
    var modeWidth: CGFloat { width < 400 ? 64 : (width < 430 ? 68 : 72) }

    /// Toggles and tabs share one width, set by the screen alone: the largest at which the three toggles plus ISO and
    /// SHUTTER fit without scrolling, the last tab ending 16.75 pt before the panel's end. APERTURE makes the row
    /// scroll rather than narrow it (layout › Control tabs read as tabs).
    var toggleWidth: CGFloat {
        let n: CGFloat = 5
        return ((width - 2 * Self.edgePadding - ControlRowGeometry.tabInset - Self.gap * (n - 1)) / n).rounded(.down)
    }
    var toggleHeight: CGFloat { tabRowHeight - 8 }
    /// Gap between a toggle's name and its AUTO/MANUAL line; tighter in the compact toggle so it has room above and below.
    var toggleLineGap: CGFloat { compact ? 0 : 1 }
    var labelSize: CGFloat { compact ? 8 : 9 }
    var toggleValueSize: CGFloat { compact ? 9 : 10 }
    var valueSize: CGFloat { compact ? 10.5 : 12.5 }
}
