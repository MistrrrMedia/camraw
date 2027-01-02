import CryptoKit
import ImageIO
import os
import Photos
import XCTest
@testable import camraw

/// Phone only. Five quick presses of the app's own shutter reach Photos in order, each DNG byte for byte as it was on disk
/// (performance › Shutter). Puts 10 photos in the library and then asks to delete them, so it only runs when asked to:
/// TEST_RUNNER_SAVE_TO_PHOTOS=1, with someone there to tap Delete.
@MainActor
final class QuickSaveTests: XCTestCase {
    /// The real library, noting what goes in.
    private final class Library: PhotoLibrary {
        struct Saved { var asset: String, taken: Date, hash: SHA256Digest }
        let saved = OSAllocatedUnfairLock(initialState: [Saved]())
        private let photos = PhotosLibrary()

        var canSave: Bool { photos.canSave }
        var isOff: Bool { photos.isOff }
        func askForAccess() async { await photos.askForAccess() }
        func contains(_ asset: String) -> Bool { photos.contains(asset) }
        func add(_ photo: URL, named name: String, taken: Date, willAdd: @escaping @Sendable (String) throws -> Void) async throws {
            let hash = SHA256.hash(data: try Data(contentsOf: photo)), id = OSAllocatedUnfairLock<String?>(initialState: nil)
            try await photos.add(photo, named: name, taken: taken) { asset in
                try willAdd(asset)
                id.withLock { $0 = asset }
            }
            let asset = try XCTUnwrap(id.withLock { $0 })
            saved.withLock { $0.append(Saved(asset: asset, taken: taken, hash: hash)) }
        }
    }

    func testFiveQuickPressesLandInPhotos() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Needs a phone.")
        #else
        guard ProcessInfo.processInfo.environment["SAVE_TO_PHOTOS"] == "1" else { throw XCTSkip("Saves to Photos; see above.") }
        let folder = URL.temporaryDirectory.appending(path: "quick-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder), library = Library()
        guard library.canSave else { throw XCTSkip("Needs Photos access.") }
        let model = CameraScreenModel(service: CaptureService(store: store), writer: Writer(store: store, library: library), needsPermission: true)
        await model.activate()
        var ready = try await eventually { model.ready && model.lens != nil }
        XCTAssertTrue(ready)

        var assets: [String] = []
        for mode in [CaptureMode.veryRAW, .proRAW] where model.modes.contains(mode) {
            model.choose(mode)
            try await Task.sleep(for: .seconds(1))
            ready = try await eventually { model.ready }
            XCTAssertTrue(ready)
            library.saved.withLock { $0 = [] }
            let start = Date.now
            for _ in 0..<5 {
                model.shutter()
                try await Task.sleep(for: .milliseconds(150))
            }
            let done = try await eventually { library.saved.withLock { $0.count } == 5 }
            let saved = library.saved.withLock { $0 }, ids = saved.map(\.asset)
            assets += ids
            XCTAssertTrue(done, "\(mode): \(saved.count) of 5 saved")
            print("SAVED \(mode): \(saved.count) of 5 in \(Int(Date.now.timeIntervalSince(start) * 1000)) ms, pressed at \(saved.map { Int($0.taken.timeIntervalSince(start) * 1000) }) ms")
            XCTAssertEqual(saved.map(\.taken), saved.map(\.taken).sorted(), "\(mode): saved out of order")
            XCTAssertEqual(Set(ids).count, saved.count)

            // By date taken, and in Recents, which goes by when each was added.
            let found = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
            var photos: [String: PHAsset] = [:]
            found.enumerateObjects { asset, _, _ in photos[asset.localIdentifier] = asset }
            let dates = ids.compactMap { photos[$0]?.creationDate }
            XCTAssertEqual(dates.count, 5)
            XCTAssertTrue(zip(dates, dates.dropFirst()).allSatisfy(<), "\(mode): \(dates)")
            XCTAssertEqual(recents().filter(ids.contains), ids, "\(mode): out of order in Recents")

            for shot in saved {
                let file = folder.appending(path: "back.dng")
                let asset = try XCTUnwrap(photos[shot.asset]), resources = PHAssetResource.assetResources(for: asset)
                XCTAssertEqual(resources.count, 1)
                try await PHAssetResourceManager.default().writeData(for: try XCTUnwrap(resources.first), toFile: file, options: nil)
                let data = try Data(contentsOf: file)
                try FileManager.default.removeItem(at: file)
                XCTAssertTrue(SHA256.hash(data: data) == shot.hash, "\(mode): not the file that was on disk")
                let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
                XCTAssertEqual(CGImageSourceGetType(source) as String?, "com.adobe.raw-image")
                let raw = try XCTUnwrap(CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image"))
                XCTAssertGreaterThan(try XCTUnwrap(raw.outputImage).extent.width, 3000)
                print("SAVED \(mode): \(asset.pixelWidth)x\(asset.pixelHeight), \(data.count / 1_000_000) MB")
            }
            let left = try await store.pending()
            XCTAssertEqual(left, [], "\(mode): still on disk")
        }
        await model.deactivate()

        let deleted = expectation(description: "Delete tapped")
        let all = assets
        Task.detached {
            try? await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(PHAsset.fetchAssets(withLocalIdentifiers: all, options: nil))
            }
            deleted.fulfill()
        }
        await fulfillment(of: [deleted], timeout: 60)
        let kept = PHAsset.fetchAssets(withLocalIdentifiers: all, options: nil).count
        print("SAVED \(kept) of \(all.count) left in Photos")
        #endif
    }

    /// The newest photos in Recents, oldest first.
    private func recents() -> [String] {
        guard let album = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumUserLibrary, options: nil).firstObject else { return [] }
        let all = PHAsset.fetchAssets(in: album, options: nil)
        return (max(0, all.count - 20)..<all.count).map { all.object(at: $0).localIdentifier }
    }
}
