import Foundation
import os
import Testing
@testable import camraw

/// Shots on disk saved to the photo library (performance › Shots go to disk first).
@Suite("Writer")
struct WriterTests {
    let folder = URL.temporaryDirectory.appending(path: "jobs-\(UUID().uuidString)")
    let start = Date(timeIntervalSince1970: 1_000_000)

    /// A library in memory.
    final class Library: PhotoLibrary {
        struct Failed: Error {}
        struct State {
            /// Nil until asked; then `answer`.
            var access: Bool? = true, answer = true, asked = 0, adds = 0
            var photos: [(asset: String, data: Data, name: String)] = []
            /// The adds, counted from 1, that fail after the identifier is recorded.
            var failing: Set<Int> = []
        }
        let state = OSAllocatedUnfairLock(uncheckedState: State())
        var saved: [Data] { state.withLockUnchecked { $0.photos.map(\.data) } }

        var canSave: Bool { state.withLockUnchecked { $0.access == true } }
        var isOff: Bool { state.withLockUnchecked { $0.access == false } }
        func askForAccess() async { state.withLockUnchecked { $0.asked += 1; $0.access = $0.access ?? $0.answer } }
        func contains(_ asset: String) -> Bool { state.withLockUnchecked { $0.photos.contains { $0.asset == asset } } }
        func add(_ photo: URL, named name: String, taken: Date, willAdd: @escaping @Sendable (String) throws -> Void) async throws {
            let number = state.withLockUnchecked { $0.adds += 1; return $0.adds }
            try willAdd("asset \(number)")
            try await Task.sleep(for: .milliseconds(5))
            let data = try Data(contentsOf: photo)
            try state.withLockUnchecked {
                if $0.failing.contains(number) { throw Failed() }
                $0.photos.append(("asset \(number)", data, name))
            }
        }
    }

    func fill(_ store: JobStore, _ shots: Range<Int>) async throws {
        for i in shots { _ = try await store.add(.bayer, taken: start.addingTimeInterval(Double(i) / 10)) { Data([UInt8(i)]) } }
    }

    @Test("Shots left from last time are saved once each, oldest first, and leave the disk")
    func saves() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await fill(JobStore(folder: folder), 0..<5)
        let store = JobStore(folder: folder), library = Library(), writer = Writer(store: store, library: library)
        await writer.saveAll()
        #expect(library.saved == (0..<5).map { Data([$0]) })
        #expect(try await store.pending().isEmpty)
    }

    @Test("Shots that arrive while others are being saved are saved too, and none twice")
    func overlapping() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder), library = Library(), writer = Writer(store: store, library: library)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<10 {
                group.addTask {
                    try await fill(store, i..<(i + 1))
                    await writer.saveAll()
                }
            }
            try await group.waitForAll()
        }
        #expect(Set(library.saved) == Set((0..<10).map { Data([$0]) }))
        #expect(library.saved.count == 10)
        #expect(try await store.pending().isEmpty)
    }

    @Test("Stopped after the photo reached the library: the shot is removed, not saved again")
    func stoppedAfterAdding() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder), library = Library()
        try await fill(store, 0..<1)
        let job = try #require(try await store.pending().first)
        try await library.add(store.photo(of: job), named: "", taken: job.taken) { try store.startSaving(job, as: $0) }
        let again = JobStore(folder: folder)
        await Writer(store: again, library: library).saveAll()
        #expect(library.saved.count == 1)
        #expect(try await again.pending().isEmpty)
    }

    @Test("Stopped before the photo reached the library: it is saved next time")
    func stoppedBeforeAdding() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder), library = Library()
        try await fill(store, 0..<1)
        let job = try #require(try await store.pending().first)
        try store.startSaving(job, as: "never added")
        await Writer(store: JobStore(folder: folder), library: library).saveAll()
        #expect(library.saved == [Data([0])])
    }

    @Test("A shot that fails doesn't hold up the others, and is saved next time")
    func failure() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder), library = Library(), writer = Writer(store: store, library: library)
        try await fill(store, 0..<3)
        library.state.withLockUnchecked { $0.failing = [1] }
        await writer.saveAll()
        #expect(library.saved == [Data([1]), Data([2])])
        #expect(try await store.pending().count == 1)
        await writer.saveAll()
        #expect(library.saved == [Data([1]), Data([2]), Data([0])])
        #expect(try await store.pending().isEmpty)
    }

    @Test("Without Photos access shots wait on disk, and are saved once it is back")
    func noAccess() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JobStore(folder: folder), library = Library(), writer = Writer(store: store, library: library)
        try await fill(store, 0..<2)
        library.state.withLockUnchecked { $0.access = false }
        await writer.saveAll()
        #expect(library.saved.isEmpty)
        #expect(try await store.pending().map(\.state) == [.written, .written])
        library.state.withLockUnchecked { $0.access = true }
        await writer.saveAll()
        #expect(library.saved.count == 2)
    }

    @Test("Photos are named by date and time, with the file's own type")
    func names() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let job = try await JobStore(folder: folder).add(.bayer, taken: start) { Data([1]) }
        #expect(Writer.name(job).wholeMatch(of: /\d{8}-\d{6}\.dng/) != nil)
    }
}
