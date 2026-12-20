import SwiftUI
import PhotosUI
import Photos
import ImageIO

@MainActor
final class DarkroomModel: ObservableObject {
    @Published var params: FilmParams { didSet { if params != oldValue { persist(); schedule() } } }
    @Published var stockName: String
    @Published private(set) var developed: CGImage?
    @Published private(set) var original: CGImage?
    @Published private(set) var stats = DevelopStats()
    @Published private(set) var busy = false
    @Published private(set) var status = "Choose a photo to develop."
    @Published private(set) var hasGainMap = false

    private var photo: LoadedPhoto?
    private let engine: FilmEngine?
    private let work = DispatchQueue(label: "film.develop", qos: .userInitiated)
    private var running = false, pending = false
    nonisolated static let previewEdge = 1600, fullEdge = 6144

    init() {
        engine = try? FilmEngine()
        if let d = UserDefaults.standard.data(forKey: "params"), let p = try? JSONDecoder().decode(FilmParams.self, from: d) {
            params = p
        } else {
            params = Film.stocks[1].params
        }
        stockName = UserDefaults.standard.string(forKey: "stock") ?? Film.stocks[1].name
        if engine == nil { status = "This device has no Metal GPU." }
        #if DEBUG
        // Test hook: SIMCTL_CHILD_SOMECAMERA_PHOTO=/path/to/photo loads a file at launch and logs each decode path.
        if let path = ProcessInfo.processInfo.environment["SOMECAMERA_PHOTO"], let data = FileManager.default.contents(atPath: path), let engine {
            photo = LoadedPhoto(data: data)
            if let photo, let s = try? engine.inputStats(photo, maxEdge: 800) {
                NSLog("SOMECAM gain=%d mean=%.4f peak=%.3f", photo.gain != nil ? 1 : 0, s.mean, s.peak)
            }
            hasGainMap = photo?.hasGainMap ?? false
            schedule()
        }
        #endif
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(params) { UserDefaults.standard.set(d, forKey: "params") }
        UserDefaults.standard.set(stockName, forKey: "stock")
    }

    func apply(_ s: Stock) {
        stockName = s.name
        var p = s.params
        p.seed = params.seed
        params = p
    }

    func edited() { stockName = "Custom" }

    func reroll() { params.seed = UInt32.random(in: 1...UInt32.max) }

    func load(_ item: PhotosPickerItem?) async {
        guard let item, let engine else { return }
        status = "Loading…"
        guard let data = try? await item.loadTransferable(type: Data.self), let ph = LoadedPhoto(data: data) else {
            status = "Couldn't read that photo."
            return
        }
        photo = ph
        hasGainMap = ph.hasGainMap
        developed = nil
        original = await withCheckedContinuation { c in
            work.async { c.resume(returning: engine.previewOriginal(ph, maxEdge: Self.previewEdge)) }
        }
        status = ph.hasGainMap ? "HDR gain map found: real highlight values in use." : "No gain map: highlights rebuilt from clipped pixels."
        schedule()
    }

    /// Develops the preview; slider moves during a develop collapse into one more run.
    func schedule() {
        guard let photo, let engine else { return }
        if running { pending = true; return }
        running = true
        busy = true
        let p = params
        work.async { [weak self] in
            let r = try? engine.develop(photo, p, maxEdge: Self.previewEdge)
            Task { @MainActor in
                guard let self else { return }
                if let r { self.developed = r.0; self.stats = r.1 }
                self.running = false
                if self.pending { self.pending = false; self.schedule() } else { self.busy = false }
            }
        }
    }

    func saveFullSize() async {
        guard let photo, let engine else { return }
        busy = true
        status = "Developing full size…"
        defer { busy = running }
        let p = params
        let result: (CGImage, DevelopStats)? = await withCheckedContinuation { c in
            work.async { c.resume(returning: try? engine.develop(photo, p, maxEdge: Self.fullEdge)) }
        }
        guard let (img, st) = result, let data = Self.heic(img) else { status = "Couldn't develop at full size."; return }
        guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else {
            status = "Allow adding photos in Settings to save."
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }
            status = "Saved \(img.width)×\(img.height) to Photos (developed in \(Int(st.ms)) ms)."
        } catch {
            status = "Couldn't save: \(error.localizedDescription)"
        }
    }

    static func heic(_ img: CGImage) -> Data? {
        let d = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(d, "public.heic" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        return CGImageDestinationFinalize(dst) ? d as Data : nil
    }

    var statsLine: String {
        guard stats.width > 0 else { return status }
        var s = String(format: "%.1f µm/px · %.0f grain clouds/px · halation %.0f px · %.0f ms", stats.pixelMicrons, stats.cloudsPerPixel, stats.halationPx, stats.ms)
        if hasGainMap { s += String(format: " · highlights to %.1f× white", stats.peak) }
        return s
    }
}
