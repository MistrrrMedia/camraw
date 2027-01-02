import Foundation
import Photos
import Testing
import UIKit
@testable import camraw

/// The real photo library, on a simulator allowed to use it: `xcrun simctl privacy booted grant photos local.somecamera.app`.
/// Each run leaves one small photo there.
#if targetEnvironment(simulator)
@Suite("Photos library", .serialized, .enabled(if: PhotosLibrary().canSave))
struct PhotosLibraryTests {
    let folder = URL.temporaryDirectory.appending(path: "jobs-\(UUID().uuidString)")
    let taken = Date(timeIntervalSince1970: 1_700_000_000.25)

    func shot(_ store: JobStore) async throws -> Job {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { $0.fill(CGRect(x: 0, y: 0, width: 40, height: 30)) }
        let data = image.jpegData(compressionQuality: 0.9)
        return try await store.add(.processed, taken: taken) { data }
    }

    @Test("The identifier recorded before saving is the saved photo's, with its name and time")
    func saves() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder), library = PhotosLibrary(), job = try await shot(store)
        try await library.add(store.photo(of: job), named: Writer.name(job), taken: taken) { try store.startSaving(job, as: $0) }
        guard case .saving(let id) = try #require(try await store.pending().first).state else { Issue.record("No identifier"); return }
        #expect(library.contains(id))
        let asset = try #require(PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject)
        #expect(abs(try #require(asset.creationDate).timeIntervalSince(taken)) < 0.001)
        #expect(PHAssetResource.assetResources(for: asset).map(\.originalFilename) == [Writer.name(job)])
    }

    @Test("If the identifier can't be recorded, nothing is added")
    func notRecorded() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder), job = try await shot(store), before = PHAsset.fetchAssets(with: nil).count
        await #expect(throws: (any Error).self) {
            try await PhotosLibrary().add(store.photo(of: job), named: "no.jpg", taken: taken) { _ in throw CocoaError(.fileWriteOutOfSpace) }
        }
        #expect(PHAsset.fetchAssets(with: nil).count == before)
    }
}
#endif
