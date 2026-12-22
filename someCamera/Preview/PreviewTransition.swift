import CoreGraphics

/// What a preview frame shows: the lens it came from, and whether it is the square front sensor's wide shape.
struct PreviewLook: Equatable, Sendable {
    var lensID: String?
    var wide = false
}

/// How the new image takes over: zooming between fields of view, spreading from the centre (front and back cameras),
/// or only fading (Reduce Motion).
enum TransitionStyle: Sendable { case zoom, reveal, fade }

/// The motion between two looks (layout › Lens and aspect transitions). Pure timing and geometry; times in seconds.
/// Magnification is how large the scene appears, so a frame drawn at `magnification / its own` stays lined up with
/// frames from any other lens.
struct PreviewTransition: Sendable {
    static let motion = 0.16
    static let fade = 0.08
    /// The zoom covers 63% of what is left in this time, over and over. A new lens takes about 0.3 s to its first
    /// frame on the iPhone 18 Pro, when the last 8% is still gliding.
    static let glide = 0.12
    /// The smallest the old image gets before the wider one is there to show around it.
    static let smallest = 0.5
    /// Gives up waiting for the new lens's first frame.
    static let patience = 2.0

    let style: TransitionStyle
    let target: PreviewLook
    let start: Double
    let end: Double
    let began: Double
    /// When the first frame with the target look came in.
    var arrived: Double?

    var zoomsIn: Bool { end >= start }

    /// Fastest at the tap, then only slowing. Once the new lens's first frame is in, it finishes with the fade.
    func magnification(at t: Double) -> Double {
        guard style == .zoom, start != end else { return end }
        guard let arrived, t > arrived else { return waiting(at: t) }
        let from = waiting(at: arrived)
        let p = min(1, (t - arrived) / Self.motion)
        // This power carries on at the speed the glide had. A zoom out held at its smallest has further to go.
        let power = held ? 3 : Self.motion / Self.glide
        return from * pow(end / from, 1 - pow(1 - p, power))
    }

    private var held: Bool { end / start < Self.smallest }

    private func waiting(at t: Double) -> Double {
        start * pow(max(end / start, Self.smallest), 1 - exp(-max(0, t - began) / Self.glide))
    }

    /// How long the new image takes to show.
    private var arrival: Double { style == .fade ? Self.fade : Self.motion }

    /// How much of the new image shows, 0 to 1.
    func fade(at t: Double) -> Double {
        guard let arrived else { return 0 }
        let p = min(1, max(0, (t - arrived) / arrival))
        return style == .reveal ? 1 - (1 - p) * (1 - p) : p
    }

    func isDone(at t: Double) -> Bool {
        guard let arrived else { return t - began > Self.patience }
        return t >= arrived + arrival
    }
}
