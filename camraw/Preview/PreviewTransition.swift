import Foundation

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
    /// How long the new image takes to fade in over the end of a zoom.
    static let fade = 0.08
    static let reveal = 0.12
    /// Waits for the first frame until one has been timed: a new lens, and a new shape of the same lens.
    static let lensWait = 0.3
    static let shapeWait = 0.05
    /// Gives up waiting for the new lens's first frame.
    static let patience = 2.0
    /// Longer jumps than these don't match the subject's size: the zoom looks like `shortened`.
    static let farIn = 5.0
    static let farOut = 2.0
    static let shortened = 2.0
    /// The shape of the zoom: 1 is steady, higher slows more.
    private static let ease = 1.5

    let style: TransitionStyle
    let target: PreviewLook
    let start: Double
    let end: Double
    let began: Double
    /// When the first frame with the target look came in.
    var arrived: Double?
    /// The bend on screen at the start, and the one to build up to: above 0 bulges, below 0 pinches.
    var bendStart = 0.0
    var bendPeak = 0.0
    /// How long the new look is expected to take to its first frame.
    var wait = lensWait

    var zoomsIn: Bool { end >= start }

    /// How much of the way is left, 1 to 0: fastest at the tap, only slowing, and landing as the new image finishes
    /// fading in. Later than expected, it creeps on; earlier, it carries on as planned.
    private func left(at t: Double) -> Double {
        guard let arrived, t > arrived else { return waiting(at: t) }
        return waiting(at: arrived) * pow(1 - min(1, (t - arrived) / landing), Self.ease)
    }

    private func waiting(at t: Double) -> Double {
        let u = max(0, t - began), whole = wait + Self.fade
        if u <= wait { return pow(1 - u / whole, Self.ease) }
        return pow(Self.fade / whole, Self.ease) * exp(-(u - wait) * Self.ease / Self.fade)
    }

    /// From the first new frame to the end of the zoom.
    private var landing: Double { max(Self.fade, began + wait + Self.fade - (arrived ?? .infinity)) }

    func magnification(at t: Double) -> Double {
        style == .zoom ? end * pow(start / end, left(at: t)) : end
    }

    /// How much of the true change in size shows: all of it, unless the lenses are far apart.
    private var share: Double {
        let ratio = abs(log(end / start))
        return ratio > log(zoomsIn ? Self.farIn : Self.farOut) ? log(Self.shortened) / ratio : 1
    }

    /// The size to draw a frame that magnifies the scene by `own`; 1 fills the view.
    func scale(of own: Double, at t: Double) -> Double {
        style == .zoom ? pow(magnification(at: t) / own, share) : 1
    }

    /// How far to bend the picture for a change of lens, like its distortion: bulging towards a wider lens, pinching
    /// towards a longer one, more the further apart they are.
    static func bend(from: Double, to: Double) -> Double {
        min(0.3, max(-0.3, 0.12 * log2(from / to)))
    }

    /// The bend builds up with the zoom, then straightens as the new image fades in, like a lens correction.
    func bend(at t: Double) -> Double {
        let built = bendPeak + (bendStart - bendPeak) * waiting(at: min(t, arrived ?? t))
        guard let arrived, t > arrived else { return built }
        return built * pow(1 - min(1, (t - arrived) / landing), 2)
    }

    /// How much of the new image shows, 0 to 1.
    func fade(at t: Double) -> Double {
        guard let arrived else { return 0 }
        let p = min(1, max(0, (t - arrived) / (style == .reveal ? Self.reveal : Self.fade)))
        return style == .reveal ? 1 - (1 - p) * (1 - p) : p
    }

    func isDone(at t: Double) -> Bool {
        guard let arrived else { return t - began > Self.patience }
        return t >= arrived + (style == .zoom ? landing : style == .reveal ? Self.reveal : Self.fade)
    }
}
