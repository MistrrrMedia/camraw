import UIKit
import XCTest

/// Everything the tests print also goes to a log over the app, so whoever holds the phone sees what is running.
func print(_ items: Any..., separator: String = " ", terminator: String = "\n") {
    let text = items.map { "\($0)" }.joined(separator: separator)
    Swift.print(text, terminator: terminator)
    TestLog.show(text)
}

/// The log window. The test bundle's principal class, so XCTest creates it before the first test.
@objc(TestLog)
final class TestLog: NSObject, XCTestObservation {
    private static let screen = MainActor.assumeIsolated { TestLogScreen() }

    override init() {
        super.init()
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    /// On screen only, for steps too small to keep in the test output.
    static func show(_ line: String) {
        let time = Date.now
        DispatchQueue.main.async { MainActor.assumeIsolated { screen.add(line, at: time) } }
    }

    private static func update(_ change: @escaping @MainActor (TestLogScreen) -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { change(screen) } }
    }

    /// "-[LensTests testZoom]" as "testZoom".
    private static func short(_ test: XCTestCase) -> String {
        test.name.split(separator: " ").last.map { $0.replacingOccurrences(of: "]", with: "") } ?? test.name
    }

    func testCaseWillStart(_ test: XCTestCase) {
        let name = Self.short(test)
        Self.update { $0.start(name) }
    }

    func testCase(_ test: XCTestCase, didRecord issue: XCTIssue) {
        Self.show("✗ \(issue.compactDescription)")
    }

    func testCaseDidFinish(_ test: XCTestCase) {
        guard let run = test.testRun else { return }
        let result = run.hasBeenSkipped ? "skipped" : run.hasSucceeded ? "passed" : "FAILED"
        let line = String(format: "%@ %@, %.0f s", result, Self.short(test), run.totalDuration)
        Self.update { $0.finish(line, failed: !run.hasSucceeded, skipped: run.hasBeenSkipped) }
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        Self.update { $0.done() }
    }
}

@MainActor
private final class TestLogScreen {
    private let title = UILabel(), body = UITextView()
    private var window: UIWindow?
    private var lines: [String] = []
    private var current = "", began = Date.now
    private var passed = 0, failed = 0, skipped = 0
    private let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    func start(_ name: String) {
        open()
        current = name
        began = .now
        add("▶ \(name)", at: .now)
    }

    func finish(_ line: String, failed bad: Bool, skipped missed: Bool) {
        if missed { skipped += 1 } else if bad { failed += 1 } else { passed += 1 }
        current = ""
        add(line, at: .now)
    }

    func done() {
        current = "All tests finished"
        refreshTitle()
    }

    func add(_ line: String, at time: Date) {
        open()
        lines.append("\(clock.string(from: time)) \(line)")
        if lines.count > 300 { lines.removeFirst(lines.count - 300) }
        body.text = lines.joined(separator: "\n")
        body.scrollRangeToVisible(NSRange(location: (body.text as NSString).length, length: 0))
        refreshTitle()
    }

    private func refreshTitle() {
        let running = current.isEmpty || current.hasPrefix("All") ? "" : "  \(Int(Date.now.timeIntervalSince(began))) s"
        title.text = "\(current)\(running)\n\(passed) passed, \(failed) failed, \(skipped) skipped"
        title.textColor = failed > 0 ? .systemRed : .white
    }

    /// Over the app's own window, once there is a scene to put it in.
    private func open() {
        guard window == nil, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        title.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
        title.numberOfLines = 0
        body.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        body.textColor = .white
        body.backgroundColor = .black
        body.isEditable = false
        let stack = UIStackView(arrangedSubviews: [title, body])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let root = UIViewController()
        root.view.backgroundColor = .black
        root.overrideUserInterfaceStyle = .dark
        root.view.addSubview(stack)
        let safe = root.view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -12),
        ])
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert
        w.rootViewController = root
        w.isHidden = false
        window = w
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTitle() }
        }
    }
}
