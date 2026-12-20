import SwiftUI

@main
struct SomeCameraApp: App {
    @State private var model: CameraModel? = Self.isTesting ? nil : Self.makeModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            if let model {
                DebugCameraView(model: model)
                    .onChange(of: phase, initial: true) { _, now in
                        Task {
                            switch now {
                            case .active: await model.activate()
                            case .background: await model.deactivate()
                            default: break
                            }
                        }
                    }
            } else {
                Color.black
            }
        }
    }

    /// Unit tests run inside the app; they make their own capture services.
    private static var isTesting: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// The simulator has no camera, so it runs on the fake. `SOMECAMERA_FAKE=1` forces the fake on a phone;
    /// `SOMECAMERA_FIXTURE` picks its capability fixture and `SOMECAMERA_FEED` a clip to play.
    private static func makeModel() -> CameraModel {
        let env = ProcessInfo.processInfo.environment
        #if targetEnvironment(simulator)
        let useFake = true
        #else
        let useFake = env["SOMECAMERA_FAKE"] == "1"
        #endif
        guard useFake else { return CameraModel(service: CaptureService(), needsPermission: true) }

        let fixture = env["SOMECAMERA_FIXTURE"] ?? "synthetic-three-lens"
        let table = (try? CameraCapabilities.fixture(named: fixture))
            ?? CameraCapabilities(model: "empty", systemVersion: "", lenses: [])
        let clip = env["SOMECAMERA_FEED"].map(URL.init(fileURLWithPath:))
        // SOMECAMERA_ASK_PERMISSION=1 runs the real camera permission check with the fake feed, to test the prompt,
        // deny and allow paths in the simulator.
        return CameraModel(service: FakeCaptureService(capabilities: table, clip: clip),
                           needsPermission: env["SOMECAMERA_ASK_PERMISSION"] == "1")
    }
}
