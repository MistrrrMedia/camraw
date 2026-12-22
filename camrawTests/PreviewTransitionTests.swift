import AVFoundation
import Testing
import XCTest
@testable import camraw

@Suite("Lens and aspect transitions")
struct PreviewTransitionTests {
    private func transition(_ start: Double, _ end: Double, arrived: Double? = nil, style: TransitionStyle = .zoom) -> PreviewTransition {
        PreviewTransition(style: style, target: PreviewLook(lensID: "b"), start: start, end: end, began: 0, arrived: arrived)
    }

    private static let changes = [(1.0, 4.0), (4.0, 1.0), (1.0, 0.55), (6.0, 0.8), (0.8, 6.0)]

    @Test("The zoom is fastest at the tap, never stops or speeds up, and lands with the fade", arguments: changes, [0.02, 0.3, 0.6])
    func zoom(_ ends: (Double, Double), arrived: Double) {
        let t = transition(ends.0, ends.1, arrived: arrived)
        let done = max(arrived, PreviewTransition.lensWait) + PreviewTransition.fade
        let zoom = stride(from: 0.0, to: done, by: 0.01).map { abs(log(t.scale(of: ends.0, at: $0))) }
        let speed = zip(zoom, zoom.dropFirst()).map { $1 - $0 }
        #expect(zoom[0] < 1e-9 && speed.allSatisfy { $0 > 0 })
        #expect(zip(speed, speed.dropFirst()).allSatisfy { $1 <= $0 + 1e-6 })
        #expect(abs(t.scale(of: ends.1, at: done) - 1) < 1e-9)
        #expect(!t.isDone(at: done - 0.01) && t.isDone(at: done + 0.001))
        #expect(t.fade(at: arrived) == 0 && t.fade(at: arrived + PreviewTransition.fade + 1e-9) == 1)
    }

    @Test("The zoom is still clearly moving when the frame arrives on time")
    func stillMoving() {
        let t = transition(1, 4)
        let gone = log(t.magnification(at: PreviewTransition.lensWait)) / log(4)
        #expect(gone > 0.8 && gone < 0.93)
    }

    @Test("Long jumps look like 2×", arguments: [(6.0, 0.8, 0.5), (4.0, 1.0, 0.5), (0.8, 6.0, 2.0), (1.0, 4.0, 4.0), (1.0, 0.55, 0.55)])
    func longJumps(_ c: (Double, Double, Double)) {
        #expect(abs(transition(c.0, c.1, arrived: 0.3).scale(of: c.0, at: 1) - c.2) < 1e-9)
    }

    @Test("The bend depends on both lenses, carries on from the one on screen, and is gone at the end")
    func bend() {
        #expect(PreviewTransition.bend(from: 6, to: 0.8) > PreviewTransition.bend(from: 1.4, to: 0.8))
        #expect(PreviewTransition.bend(from: 1.4, to: 0.8) > 0 && PreviewTransition.bend(from: 1.4, to: 6) < 0)
        var t = transition(6, 0.8, arrived: 0.3)
        t.bendStart = 0.05
        t.bendPeak = 0.3
        #expect(abs(t.bend(at: 0) - 0.05) < 1e-9)
        #expect(t.bend(at: 0.3) > 0.25 && t.bend(at: 0.34) < t.bend(at: 0.3))
        #expect(t.bend(at: 0.3 + PreviewTransition.fade + 1e-9) == 0)
    }

    @Test("Reduce Motion only fades; the front camera reveal waits for its frame; a frame that never comes ends it")
    func fadeAndReveal() {
        let f = transition(1, 1, arrived: 0.2, style: .fade)
        #expect(f.scale(of: 3, at: 0.21) == 1 && f.fade(at: 0.2) == 0)
        #expect(f.isDone(at: 0.2 + PreviewTransition.fade + 0.001))
        #expect(transition(2, 2, style: .reveal).fade(at: 1) == 0)
        let r = transition(2, 2, arrived: 0.3, style: .reveal)
        #expect(r.fade(at: 0.36) > 0.5 && !r.isDone(at: 0.4) && r.isDone(at: 0.3 + PreviewTransition.reveal + 0.001))
        #expect(transition(1, 4).isDone(at: PreviewTransition.patience + 0.1))
    }
}

/// How long each lens and aspect change takes until its first frame, on a phone. Saves nothing.
final class LensSwitchTimingTests: XCTestCase {
    private final class Arrivals: FrameSink, @unchecked Sendable {
        private let lock = NSLock()
        private var look: PreviewLook?
        private var since = ContinuousClock.now
        private var log: [(String?, ContinuousClock.Instant)] = []
        /// The lens and arrival time of every frame since the last call.
        func drain() -> [(String?, ContinuousClock.Instant)] { lock.withLock { defer { log = [] }; return log } }
        func consume(_ pixelBuffer: CVPixelBuffer, mirrored: Bool, lensID: String?) {
            let next = PreviewLook(lensID: lensID, wide: CVPixelBufferGetWidth(pixelBuffer) > CVPixelBufferGetHeight(pixelBuffer))
            lock.withLock { log.append((lensID, .now)); if next != look { look = next; since = .now } }
        }
        var latest: (PreviewLook?, ContinuousClock.Instant) { lock.withLock { (look, since) } }
    }

    func testFirstFrameAfterEachChange() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw XCTSkip("Needs camera access.") }
        let service = CaptureService(), sink = Arrivals()
        await service.setFrameSink(sink)
        let table = await service.start()
        try await Task.sleep(for: .seconds(1))
        func time(_ name: String, _ id: String, wide: Bool?, _ change: () async throws -> Void) async throws {
            let isSwitch = sink.latest.0?.lensID != id
            _ = sink.drain()
            let began = ContinuousClock.now
            try await change()
            let returned = ContinuousClock.now - began
            var first: Duration?
            for _ in 0..<300 where first == nil {
                let (look, at) = sink.latest
                if look?.lensID == id, wide == nil || look?.wide == wide { first = at - began }
                try await Task.sleep(for: .milliseconds(5))
            }
            print("SWITCH \(name): call \(Int(returned.milliseconds)) ms, first frame \(first.map { "\(Int($0.milliseconds)) ms" } ?? "never")")
            XCTAssertNotNil(first, name)
            try await Task.sleep(for: .milliseconds(500))
            // The label has to change exactly where the stream stops for the switch: at its longest gap.
            guard isSwitch else { return }
            let frames = sink.drain()
            let gaps = zip(frames, frames.dropFirst()).map { (relabelled: $0.0 != $1.0, ms: ($1.1 - $0.1).milliseconds) }
            print("SWITCH   gaps", gaps.prefix(12).map { "\(Int($0.ms))\($0.relabelled ? "*" : "")" }.joined(separator: " "))
            if let longest = gaps.max(by: { $0.ms < $1.ms }), gaps.contains(where: \.relabelled) {
                XCTAssertTrue(longest.relabelled, "\(name): an old frame carries the new lens's name")
            }
        }
        let back = table.backLenses, order = back + back.reversed() + [table.frontLens].compactMap { $0 }
        for lens in order {
            try await time("\(table.label(for: lens) ?? lens.name)", lens.id, wide: nil) { try await service.select(lensID: lens.id) }
        }
        if let front = table.frontLens, front.hasSquareSensor {
            // Which way round a buffer is depends on the phone, so only a change of shape counts.
            for wide in [true, false] {
                let was = sink.latest.0?.wide ?? false
                try await time("front wide \(wide)", front.id, wide: !was) { try await service.setFrontWide(wide) }
            }
        }
        await service.stop()
        #endif
    }
}
