import AVFoundation
import Testing
import XCTest
@testable import someCamera

@Suite("Lens and aspect transitions")
struct PreviewTransitionTests {
    private func transition(_ start: Double, _ end: Double, arrived: Double? = nil, style: TransitionStyle = .zoom) -> PreviewTransition {
        PreviewTransition(style: style, target: PreviewLook(lensID: "b"), start: start, end: end, began: 0, arrived: arrived)
    }

    @Test("The zoom starts at the tap, never stands still while waiting, and ends exactly on the new lens",
          arguments: [(1.0, 4.0), (4.0, 0.5)], [0.02, 0.28, 0.6])
    func zoom(_ ends: (Double, Double), arrived: Double) {
        let t = transition(ends.0, ends.1, arrived: arrived)
        #expect(t.magnification(at: 0) == ends.0)
        // Every 60 Hz frame moves the same way, until just before the end.
        let steps = stride(from: 0.0, to: arrived + PreviewTransition.motion - 0.02, by: 1.0 / 60).map { t.magnification(at: $0) }
        #expect(zip(steps, steps.dropFirst()).allSatisfy { ends.1 > ends.0 ? $1 > $0 : $1 < $0 })
        #expect(abs(t.magnification(at: arrived + PreviewTransition.motion) - ends.1) < 1e-9)
        #expect(t.fade(at: arrived) == 0 && abs(t.fade(at: arrived + 0.08) - 0.5) < 1e-9)
        #expect(!t.isDone(at: arrived + 0.1) && t.isDone(at: arrived + PreviewTransition.motion + 0.001))
    }

    @Test("The zoom is fastest at the tap and never speeds up, whenever the new frame arrives",
          arguments: [(1.0, 4.0), (1.0, 0.55), (0.55, 1.0)], [0.02, 0.28, 0.6])
    func onlySlowsDown(_ ends: (Double, Double), arrived: Double) {
        let t = transition(ends.0, ends.1, arrived: arrived)
        let zoom = stride(from: 0.0, to: arrived + PreviewTransition.motion, by: 0.01).map { abs(log(t.magnification(at: $0) / ends.0)) }
        let speed = zip(zoom, zoom.dropFirst()).map { $1 - $0 }
        #expect(zip(speed, speed.dropFirst()).allSatisfy { $1 <= $0 + 1e-6 })
    }

    @Test("A long zoom out stops at half size until the wider frame is in")
    func held() {
        #expect(abs(transition(4, 0.5).magnification(at: 1.9) - 2) < 0.01)
    }

    @Test("Without a zoom only the fade runs; a frame that never comes ends it")
    func fadeOnly() {
        let t = transition(1, 1, arrived: 0.2, style: .fade)
        #expect(t.magnification(at: 0.21) == 1)
        #expect(t.fade(at: 0.2) == 0 && t.fade(at: 0.3) == 1)
        #expect(t.isDone(at: 0.2 + PreviewTransition.fade + 0.001))
        #expect(transition(1, 4).isDone(at: PreviewTransition.patience + 0.1))
    }

    @Test("A front camera reveal starts at its first frame and takes the full motion time")
    func reveal() {
        #expect(transition(2, 2, style: .reveal).fade(at: 1) == 0)
        let t = transition(2, 2, arrived: 0.3, style: .reveal)
        #expect(t.fade(at: 0.3) == 0 && t.fade(at: 0.38) > 0.5 && t.fade(at: 0.38) < 1)
        #expect(!t.isDone(at: 0.4))
        #expect(t.isDone(at: 0.3 + PreviewTransition.motion + 0.001))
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
