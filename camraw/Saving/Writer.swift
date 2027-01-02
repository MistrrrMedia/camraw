import Foundation
import os
import Photos

/// The photo library as the writer needs it; the tests have their own.
protocol PhotoLibrary: Sendable {
    /// Full access, or some photos only: saving works with both.
    var canSave: Bool { get }
    /// The user said no, or turned it off later. False while iOS has not asked yet.
    var isOff: Bool { get }
    func askForAccess() async
    func contains(_ asset: String) -> Bool
    /// `willAdd` gets the new asset's identifier before anything is added. If it throws, nothing is.
    func add(_ photo: URL, named name: String, taken: Date, willAdd: @escaping @Sendable (String) throws -> Void) async throws
}

/// Saves the shots on disk to the photo library, one at a time, oldest first (performance › Shots go to disk first).
actor Writer {
    private let store: JobStore
    private let library: PhotoLibrary
    private var running: Task<Void, Never>?
    private var again = false
    private static let log = Logger(subsystem: "camraw", category: "saving")

    init(store: JobStore, library: PhotoLibrary = PhotosLibrary()) {
        self.store = store
        self.library = library
    }

    /// Asks the first time only.
    func askForAccess() async { await library.askForAccess() }
    nonisolated var accessIsOff: Bool { library.isOff }

    /// Returns once every shot on disk at the time of the call has been tried. One that fails stays on disk for the next call.
    func saveAll() async {
        again = true
        if let running { return await running.value }
        let task = Task {
            while again {
                again = false
                await savePending()
            }
            running = nil
        }
        running = task
        await task.value
    }

    private func savePending() async {
        guard library.canSave else { return }
        var tried: Set<UUID> = []
        do {
            while let job = try await store.pending().first(where: { !tried.contains($0.id) }) {
                tried.insert(job.id)
                do { try await save(job) }
                catch { Self.log.error("\(job.id) not saved: \(error)") }
            }
        } catch { Self.log.error("Can't read the shots on disk: \(error)") }
    }

    private func save(_ job: Job) async throws {
        // Stopped last time between adding the photo and removing the shot.
        if case .saving(let asset) = job.state, library.contains(asset) { return try await store.finish(job) }
        try await library.add(store.photo(of: job), named: Self.name(job), taken: job.taken) { [store] asset in
            try store.startSaving(job, as: asset)
        }
        try await store.finish(job)
    }

    /// Date and time until the filename setting exists (settings › Filename format).
    static func name(_ job: Job) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        return format.string(from: job.taken) + "." + (job.file as NSString).pathExtension
    }
}

struct PhotosLibrary: PhotoLibrary {
    var canSave: Bool { [.authorized, .limited].contains(PHPhotoLibrary.authorizationStatus(for: .readWrite)) }

    var isOff: Bool { [.denied, .restricted].contains(PHPhotoLibrary.authorizationStatus(for: .readWrite)) }

    func askForAccess() async { _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }

    func contains(_ asset: String) -> Bool {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        return PHAsset.fetchAssets(withLocalIdentifiers: [asset], options: options).count > 0
    }

    func add(_ photo: URL, named name: String, taken: Date, willAdd: @escaping @Sendable (String) throws -> Void) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            // Left empty, the request fails, so nothing is added.
            guard let asset = request.placeholderForCreatedAsset?.localIdentifier, (try? willAdd(asset)) != nil else { return }
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = name
            request.addResource(with: .photo, fileURL: photo, options: options)
            // To the millisecond, so quick shots keep their order.
            request.creationDate = taken
        }
    }
}
