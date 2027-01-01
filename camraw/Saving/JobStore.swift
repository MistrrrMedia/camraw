import Foundation

/// One shot on disk, waiting to be saved (performance › Shots go to disk first).
struct Job: Codable, Equatable, Identifiable, Sendable {
    enum State: Equatable, Sendable {
        case written
        /// Being added to Photos as this asset. After a restart the asset may or may not be there.
        case saving(asset: String)
    }

    var version = 1
    let id: UUID
    /// When the shutter was pressed.
    let taken: Date
    let kind: CaptureKind
    /// The photo's file name inside the job's folder.
    let file: String
    /// Read from the files beside it, not stored in the job's own file, which never changes.
    fileprivate(set) var state = State.written

    private enum CodingKeys: CodingKey { case version, id, taken, kind, file }
}

/// Shots on disk, one folder each, until their photos are saved. A folder appears whole, by a rename, and is only added
/// to until it is removed, so the app can be stopped at any point.
actor JobStore {
    enum Failure: Error { case noData }

    /// Application Support: iOS never empties it, unlike Caches.
    static var standardFolder: URL { .applicationSupportDirectory.appending(path: "Jobs") }

    private let folder: URL
    private let files = FileManager.default
    private static let unfinished = "unfinished-", description = "job.json", saving = "saving-"

    init(folder: URL = standardFolder) throws {
        self.folder = folder
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var url = folder, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        // Left by a write the app never finished: no photo to rescue.
        for name in try files.contentsOfDirectory(atPath: folder.path) where name.hasPrefix(Self.unfinished) {
            try files.removeItem(at: folder.appending(path: name))
        }
    }

    /// Writes a shot. `data` is called here, so only one photo's data is in memory at a time.
    func add(_ kind: CaptureKind, taken: Date, data: @Sendable () -> Data?) throws -> Job {
        guard let data = data(), !data.isEmpty else { throw Failure.noData }
        let type = kind != .processed ? "dng" : data.starts(with: [0xFF, 0xD8]) ? "jpg" : "heic"
        let job = Job(id: UUID(), taken: taken, kind: kind, file: "photo.\(type)")
        let temporary = folder.appending(path: Self.unfinished + job.id.uuidString)
        do {
            try files.createDirectory(at: temporary, withIntermediateDirectories: false)
            try write(data, to: temporary.appending(path: job.file))
            try write(try JSONEncoder().encode(job), to: temporary.appending(path: Self.description))
            try files.moveItem(at: temporary, to: place(job))
        } catch {
            try? files.removeItem(at: temporary)
            throw error
        }
        return job
    }

    /// Unfinished shots, oldest first. A folder that can't be read is left alone.
    func pending() throws -> [Job] {
        try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).compactMap(read).sorted { $0.taken < $1.taken }
    }

    func photo(of job: Job) -> URL { place(job).appending(path: job.file) }

    /// Call with the asset's identifier before Photos adds it. The last call counts.
    func startSaving(_ job: Job, as asset: String) throws -> Job {
        let count = try files.contentsOfDirectory(atPath: place(job).path).count { $0.hasPrefix(Self.saving) }
        try write(Data(asset.utf8), to: place(job).appending(path: Self.saving + String(format: "%06d", count)))
        var job = job
        job.state = .saving(asset: asset)
        return job
    }

    /// The photo is in the library. Renamed first, so a stop halfway through leaves nothing that looks like a shot.
    func finish(_ job: Job) throws {
        let gone = folder.appending(path: Self.unfinished + job.id.uuidString)
        try files.moveItem(at: place(job), to: gone)
        try files.removeItem(at: gone)
    }

    private func place(_ job: Job) -> URL { folder.appending(path: job.id.uuidString) }

    private func read(_ url: URL) -> Job? {
        guard !url.lastPathComponent.hasPrefix(Self.unfinished),
              let data = try? Data(contentsOf: url.appending(path: Self.description)),
              var job = try? JSONDecoder().decode(Job.self, from: data),
              let names = try? files.contentsOfDirectory(atPath: url.path), names.contains(job.file) else { return nil }
        if let last = names.filter({ $0.hasPrefix(Self.saving) }).max(),
           let asset = try? String(contentsOf: url.appending(path: last), encoding: .utf8), !asset.isEmpty {
            job.state = .saving(asset: asset)
        }
        return job
    }

    /// Returns once the data has left the app and iOS has been told to put it on the storage itself.
    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .withoutOverwriting)
        let file = try FileHandle(forUpdating: url)
        try file.synchronize()
        try file.close()
    }
}
