import SwiftUI

@main
struct CamrawApp: App {
    @State private var screen: CameraScreenModel? = Self.isTesting ? nil : Self.makeScreenModel()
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
            } else {
                Color.black
            }
        }
    }

    /// Unit tests run inside the app; they make their own capture services.
    private static var isTesting: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    private static func makeScreenModel() -> CameraScreenModel {
        let store = JobStore()
        let (service, real) = makeService(store)
        let ask = real || ProcessInfo.processInfo.environment["CAMRAW_ASK_PERMISSION"] == "1"
        return CameraScreenModel(service: service, writer: ask ? Writer(store: store) : nil, lastPhoto: ask ? LastPhoto() : nil,
                                 settings: .standard, needsPermission: ask)
    }

    /// The simulator has no camera, so it runs on the fake. `CAMRAW_FAKE=1` forces the fake on a phone;
    /// `CAMRAW_FIXTURE` picks its capability fixture and `CAMRAW_FEED` a clip to play.
    private static func makeService(_ store: JobStore) -> (service: CaptureServicing, real: Bool) {
        let env = ProcessInfo.processInfo.environment
        #if !targetEnvironment(simulator)
        guard env["CAMRAW_FAKE"] == "1" else { return (CaptureService(store: store), true) }
        #endif

        let fixture = env["CAMRAW_FIXTURE"] ?? "synthetic-three-lens"
        let table = (try? CameraCapabilities.fixture(named: fixture))
            ?? CameraCapabilities(model: "empty", systemVersion: "", lenses: [])
        let clip = env["CAMRAW_FEED"].map(URL.init(fileURLWithPath:))
        // CAMRAW_ASK_PERMISSION=1 runs the real camera and Photos permission checks with the fake feed, to test the
        // prompts, deny and allow paths in the simulator.
        return (FakeCaptureService(capabilities: table, clip: clip, switchTime: .milliseconds(280)), false)
    }
}
