import Foundation
import Photos
import Testing
import UIKit
@testable import camraw

/// The real photo library, on a simulator allowed to use it: `xcrun simctl privacy booted grant photos local.somecamera.app`.
/// Each run leaves eight small photos there.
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

    @Test("Five shots that reach the disk out of order are in Photos in the order taken, once each")
    func inOrder() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder), start = Date.now
        for i in [1, 0, 2, 4, 3] {
            // Told apart by width.
            let size = CGSize(width: 40 + i, height: 30), format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let data = UIGraphicsImageRenderer(size: size, format: format).image { $0.fill(CGRect(origin: .zero, size: size)) }.jpegData(compressionQuality: 0.9)
            _ = try await store.add(.processed, taken: start.addingTimeInterval(Double(i) / 10)) { data }
        }
        await Writer(store: store).saveAll()
        #expect(try await store.pending().isEmpty)
        let album = try #require(PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumUserLibrary, options: nil).firstObject)
        let all = PHAsset.fetchAssets(in: album, options: nil)
        // Six, so a photo added twice shows up.
        let last = (max(0, all.count - 6)..<all.count).map { all.object(at: $0) }.filter { abs($0.creationDate?.timeIntervalSince(start) ?? 9) < 1 }
        #expect(last.map(\.pixelWidth) == [40, 41, 42, 43, 44])
        #expect(last.compactMap(\.creationDate) == last.compactMap(\.creationDate).sorted())
    }

    @Test("The thumbnail follows the newest photo, even one dated earlier")
    func lastPhoto() async throws {
        let last = LastPhoto()
        last.start()
        var pictures = last.pictures.makeAsyncIterator()
        for (color, red) in [(UIColor.red, true), (.blue, false)] {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image {
                color.setFill()
                $0.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
            }
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image).creationDate = taken
            }
            let limit = Task { try await Task.sleep(for: .seconds(10)); last.stop() }
            var found = false
            while !found, let picture = await pictures.next() { found = picture.map { isMostly($0, red: red) } ?? false }
            limit.cancel()
            #expect(found)
        }
        last.stop()
    }

    private func isMostly(_ image: UIImage, red: Bool) -> Bool {
        var p = [UInt8](repeating: 0, count: 4)
        guard let cg = image.cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &p, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return red ? p[0] > 150 && p[2] < 100 : p[2] > 150 && p[0] < 100
    }
}
#endif
