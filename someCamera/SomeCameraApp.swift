import SwiftUI

@main
struct SomeCameraApp: App {
    @State private var model: CameraModel? = Self.isTesting || Self.cameraScreen ? nil : Self.makeModel()
    @State private var screen: CameraScreenModel? = Self.isTesting || !Self.cameraScreen ? nil : Self.makeScreenModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            if let screen {
                CameraScreen(model: screen)
                    .onChange(of: phase, initial: true) { _, now in
                        Task {
                            switch now {
                            case .active: await screen.activate()
                            case .background: await screen.deactivate()
                            default: break
                            }
                        }
                    }
            } else if let model {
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

    /// `SOMECAMERA_UI=camera` opens the step-2 camera screen instead of the debug screen, until ticket 2.10 swaps them.
    private static var cameraScreen: Bool { ProcessInfo.processInfo.environment["SOMECAMERA_UI"] == "camera" }

    private static func makeScreenModel() -> CameraScreenModel {
        let (service, ask) = makeService()
        return CameraScreenModel(service: service, needsPermission: ask)
    }

    private static func makeModel() -> CameraModel {
        let (service, ask) = makeService()
        return CameraModel(service: service, needsPermission: ask)
    }

    /// The simulator has no camera, so it runs on the fake. `SOMECAMERA_FAKE=1` forces the fake on a phone;
    /// `SOMECAMERA_FIXTURE` picks its capability fixture and `SOMECAMERA_FEED` a clip to play.
    private static func makeService() -> (CaptureServicing, Bool) {
        let env = ProcessInfo.processInfo.environment
        #if !targetEnvironment(simulator)
        guard env["SOMECAMERA_FAKE"] == "1" else { return (CaptureService(), true) }
        #endif

        let fixture = env["SOMECAMERA_FIXTURE"] ?? "synthetic-three-lens"
        let table = (try? CameraCapabilities.fixture(named: fixture))
            ?? CameraCapabilities(model: "empty", systemVersion: "", lenses: [])
        let clip = env["SOMECAMERA_FEED"].map(URL.init(fileURLWithPath:))
        // SOMECAMERA_ASK_PERMISSION=1 runs the real camera permission check with the fake feed, to test the prompt,
        // deny and allow paths in the simulator.
        return (FakeCaptureService(capabilities: table, clip: clip, switchTime: .milliseconds(280)), env["SOMECAMERA_ASK_PERMISSION"] == "1")
    }
}
