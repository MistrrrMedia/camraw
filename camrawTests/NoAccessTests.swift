import Foundation
import os
import Testing
@testable import camraw

/// Camera and Photos refused, at launch and later (camera-device › Permission handling).
@Suite("No access") @MainActor
struct NoAccessTests {
    /// Camera access: nil until asked, then `answer`.
    final class Camera: Sendable {
        let state: OSAllocatedUnfairLock<(access: Bool?, answer: Bool)>
        init(_ access: Bool?, answer: Bool = true) { state = .init(initialState: (access, answer)) }
        var access: CameraAccess {
            CameraAccess(isOff: { [state] in state.withLock { $0.access == false } },
                         ask: { [state] in state.withLock { $0.access = $0.access ?? $0.answer } })
        }
    }

    let folder = URL.temporaryDirectory.appending(path: "jobs-\(UUID().uuidString)")

    private func make(camera: Camera, photos: Bool?, answer: Bool = true) throws
        -> (model: CameraScreenModel, library: WriterTests.Library, store: JobStore) {
        let library = WriterTests.Library()
        library.state.withLockUnchecked { $0.access = photos; $0.answer = answer }
        let store = JobStore(folder: folder)
        let fake = FakeCaptureService(capabilities: try CameraCapabilities.fixture(named: "synthetic-three-lens"), plays: false)
        let model = CameraScreenModel(service: fake, writer: Writer(store: store, library: library),
                                      needsPermission: true, cameraAccess: camera.access)
        return (model, library, store)
    }

    @Test("Both allowed when asked: no screen, and the camera runs")
    func allowed() async throws {
        let (model, library, _) = try make(camera: Camera(nil), photos: nil)
        await model.activate()
        #expect(model.noAccess.isEmpty)
        #expect(library.state.withLockUnchecked { $0.asked } == 1)
        #expect(try await eventually { model.running })
    }

    @Test("Photos refused when asked: the screen shows and the camera stops")
    func photosRefused() async throws {
        let (model, _, _) = try make(camera: Camera(nil), photos: nil, answer: false)
        await model.activate()
        #expect(model.noAccess == .photos)
        #expect(model.noAccess.title == "No access to Photos")
        #expect(model.noAccess.action == "Allow it in Settings")
        #expect(try await eventually { model.lens != nil && !model.running })
    }

    @Test("Photos already off at launch: the camera never starts")
    func photosOffAtLaunch() async throws {
        let (model, _, _) = try make(camera: Camera(true), photos: false)
        await model.activate()
        #expect(model.noAccess == .photos)
        #expect(model.capabilities == nil)
    }

    @Test("Camera refused: Photos is still asked for, and the screen names what is off", arguments: [true, false])
    func cameraRefused(photos: Bool) async throws {
        let (model, library, _) = try make(camera: Camera(nil, answer: false), photos: nil, answer: photos)
        await model.activate()
        #expect(library.state.withLockUnchecked { $0.asked } == 1)
        #expect(model.noAccess == (photos ? .camera : [.camera, .photos]))
        #expect(model.noAccess.title == (photos ? "No access to Camera" : "No access to Camera or Photos"))
        #expect(model.noAccess.action == (photos ? "Allow it in Settings" : "Allow them in Settings"))
        #expect(model.capabilities == nil)
    }

    @Test("Photos turned off later, then back on: the camera returns and the waiting shot is saved once")
    func backOn() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, library, store) = try make(camera: Camera(true), photos: true)
        await model.activate()
        #expect(try await eventually { model.running })

        library.state.withLockUnchecked { $0.access = false }
        await model.deactivate()
        _ = try await store.add(.bayer, taken: .now) { Data([7]) }
        await model.activate()
        #expect(model.noAccess == .photos)
        #expect(try await eventually { !model.running })
        #expect(library.saved.isEmpty)

        library.state.withLockUnchecked { $0.access = true }
        await model.deactivate()
        await model.activate()
        #expect(model.noAccess.isEmpty)
        #expect(try await eventually { model.running })
        #expect(try await eventually { library.saved == [Data([7])] })
        #expect(try await eventually { (try? await store.pending().isEmpty) == true })
    }
}
