import Photos
import UIKit

/// The newest photo in the library, whatever app took it (layout › Last-photo thumbnail).
final class LastPhoto: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    /// A small picture each time the newest photo changes; nil for an empty library.
    let pictures: AsyncStream<UIImage?>
    private let show: AsyncStream<UIImage?>.Continuation
    /// Everything below is used on this queue only.
    private let queue = DispatchQueue(label: "camraw.lastPhoto", qos: .userInitiated)
    private var photos: PHFetchResult<PHAsset>?
    private var request: PHImageRequestID?
    /// 44 pt at 3x.
    private static let side = 132

    override init() {
        (pictures, show) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        super.init()
    }

    /// Call once Photos access is there: reading the library earlier makes iOS ask. Later calls do nothing.
    func start() {
        queue.async { [self] in
            guard photos == nil else { return }
            PHPhotoLibrary.shared().register(self)
            guard let recents = PHAssetCollection.fetchAssetCollections(
                with: .smartAlbum, subtype: .smartAlbumUserLibrary, options: nil).firstObject else { return }
            let options = PHFetchOptions()
            options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
            // No sort order: the album's own is the one Photos shows, newest last.
            photos = PHAsset.fetchAssets(in: recents, options: options)
            load()
        }
    }

    func stop() {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
        show.finish()
    }

    func photoLibraryDidChange(_ change: PHChange) {
        queue.async { [self] in
            guard let old = photos, let changes = change.changeDetails(for: old) else { return }
            let now = changes.fetchResultAfterChanges
            photos = now
            // An edit changes the photo in place.
            let edited = now.lastObject.map { last in changes.changedObjects.contains { $0.localIdentifier == last.localIdentifier } }
            if now.lastObject?.localIdentifier != old.lastObject?.localIdentifier || edited == true { load() }
        }
    }

    private func load() {
        if let request { PHImageManager.default().cancelImageRequest(request) }
        guard let last = photos?.lastObject else {
            show.yield(nil)
            return
        }
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        request = PHImageManager.default().requestImage(
            for: last, targetSize: CGSize(width: Self.side, height: Self.side), contentMode: .aspectFill, options: options
        ) { [show] image, info in
            guard let image, info?[PHImageCancelledKey] as? Bool != true else { return }
            show.yield(image)
        }
    }
}
