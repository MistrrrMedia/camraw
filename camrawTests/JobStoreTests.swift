import Foundation
import Testing
@testable import camraw

/// Shots on disk (performance › Shots go to disk first). A new store on the same folder stands in for a restart.
@Suite("Job store")
struct JobStoreTests {
    let folder = URL.temporaryDirectory.appending(path: "jobs-\(UUID().uuidString)")
    let start = Date(timeIntervalSince1970: 1_000_000)

    func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }

    @Test("Five shots survive a restart, in the order taken, whatever order they arrived in")
    func restart() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try JobStore(folder: folder)
        for i in [1, 0, 2, 4, 3] {
            _ = try await store.add(.bayer, taken: start.addingTimeInterval(Double(i) / 10)) { Data([UInt8(i), 9]) }
        }
        let again = try JobStore(folder: folder), jobs = try await again.pending()
        var photos: [Data] = []
        for job in jobs { photos.append(try Data(contentsOf: await again.photo(of: job))) }
        #expect(photos == (0..<5).map { Data([$0, 9]) })
        #expect(jobs.allSatisfy { $0.state == .written && $0.kind == .bayer && $0.file == "photo.dng" })
    }

    @Test("Saving is remembered with its latest asset, and a finished shot is gone")
    func states() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try JobStore(folder: folder)
        let a = try await store.add(.proRAW, taken: start) { Data([1]) }
        let b = try await store.add(.proRAW, taken: start.addingTimeInterval(1)) { Data([2]) }
        for i in 1...12 { _ = try await store.startSaving(a, as: "asset \(i)") }
        let after = try await JobStore(folder: folder).pending()
        #expect(after.map(\.state) == [.saving(asset: "asset 12"), .written])
        try await store.finish(a)
        let left = try await JobStore(folder: folder).pending()
        #expect(left == [b])
        #expect(try names().count == 1)
    }

    @Test("A shot cut off while being written or removed never shows, and is cleared at launch")
    func cutOff() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try JobStore(folder: folder)
        let job = try await store.add(.bayer, taken: start) { Data([1]) }
        try FileManager.default.moveItem(at: folder.appending(path: job.id.uuidString), to: folder.appending(path: "unfinished-x"))
        #expect(try await store.pending().isEmpty)
        let found = try await JobStore(folder: folder).pending()
        #expect(found.isEmpty)
        #expect(try names().isEmpty)
    }

    @Test("A shot that can't be written throws and leaves nothing behind")
    func noData() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try JobStore(folder: folder)
        await #expect(throws: JobStore.Failure.noData) { try await store.add(.bayer, taken: .now) { nil } }
        #expect(try names().isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        await #expect(throws: (any Error).self) { try await store.add(.bayer, taken: .now) { Data([1]) } }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        #expect(try names().isEmpty)
    }

    @Test("A folder it can't read is left where it is")
    func unreadable() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try JobStore(folder: folder)
        let job = try await store.add(.bayer, taken: start) { Data([1]) }
        try Data("?".utf8).write(to: folder.appending(path: "\(job.id.uuidString)/job.json"))
        let found = try await JobStore(folder: folder).pending()
        #expect(found.isEmpty)
        #expect(try names() == [job.id.uuidString])
    }

    @Test("Processed photos are named for what they are")
    func types() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try JobStore(folder: folder)
        #expect(try await store.add(.processed, taken: start) { Data([0xFF, 0xD8, 0xFF]) }.file == "photo.jpg")
        #expect(try await store.add(.processed, taken: start) { Data([0, 0, 0, 0x24]) }.file == "photo.heic")
    }
}
