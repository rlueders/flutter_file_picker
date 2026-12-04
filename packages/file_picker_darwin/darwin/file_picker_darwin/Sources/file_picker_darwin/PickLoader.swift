import Foundation
import UniformTypeIdentifiers

/// Turns picked items into the file descriptions sent back to Dart.
///
/// Kept free of UIKit, AppKit and Flutter so it can be unit tested on its own.
@available(iOS 14.0, macOS 11.0, *)
struct PickLoader {
    /// Where picked files are stored, each one in its own subdirectory.
    var temporaryDirectory = PickerTemporaryFiles.root()

    /// Loads and copies each of `items`, then calls `completion` on `queue`
    /// with the ones that loaded, in the order of `items`, and why the others
    /// could not be.
    ///
    /// The items load concurrently and may finish in any order, so the
    /// results are collected by index rather than appended as they arrive.
    ///
    /// With `fetchingOriginalVideo`, each video is first asked for its original
    /// video file through `PickedMediaItem.loadOriginalVideo`, written straight
    /// into its own subdirectory, and only loaded through `loadFile` when that
    /// does not apply. The item provider re-renders slow-motion videos to
    /// 30 fps even in `.current` mode, so this is how `.current` returns the
    /// actual high-frame-rate file.
    func loadMedia(
        _ items: [PickedMediaItem],
        preferringCompatible: Bool,
        fetchingOriginalVideo: Bool = false,
        queue: DispatchQueue = .main,
        completion: @escaping ([[String: Any]], [LoadFailure]) -> Void
    ) {
        let group = DispatchGroup()
        var resolved = [[String: Any]?](repeating: nil, count: items.count)
        var failures: [LoadFailure] = []
        let resolvedLock = NSLock()

        for (index, item) in items.enumerated() {
            group.enter()

            // Records the item's file, or why it could not be loaded, once.
            let finish: (() throws -> URL) -> Void = { storedFile in
                defer { group.leave() }
                do {
                    var info = try fileInfo(for: storedFile())
                    if let assetIdentifier = item.assetIdentifier {
                        info["assetIdentifier"] = assetIdentifier
                    }
                    resolvedLock.lock()
                    resolved[index] = info
                    resolvedLock.unlock()
                } catch {
                    resolvedLock.lock()
                    failures.append(LoadFailure(index: index, error: error))
                    resolvedLock.unlock()
                }
            }

            let loadRepresentation = {
                // Loading the image or video itself, instead of any
                // representation, keeps a Live Photo from bringing its whole
                // bundle, paired video included (#2260).
                let typeIdentifier = MediaRepresentation.typeIdentifier(
                    for: item.registeredTypeIdentifiers,
                    preferringCompatible: preferringCompatible)
                item.loadFile(forTypeIdentifier: typeIdentifier) { url, error in
                    finish {
                        // Should `url` be missing without an error, still
                        // report a failure rather than nothing.
                        guard let url else {
                            throw error ?? CocoaError(.fileReadUnknown)
                        }
                        // The file may be deleted when this returns, so it has
                        // to be copied.
                        return try store(url, copying: true)
                    }
                }
            }

            // Only videos have an original to fetch, so anything else skips
            // the photo library lookup and the directory it would write into.
            let isVideo = MediaRepresentation.mediaType(
                in: item.registeredTypeIdentifiers
            )?.conforms(to: .movie) ?? false
            guard fetchingOriginalVideo, isVideo else {
                loadRepresentation()
                continue
            }
            // Looking the asset up in the photo library is synchronous, and
            // this runs on the main queue when the picker finishes.
            DispatchQueue.global(qos: .userInitiated).async {
                guard let directoryURL = try? makeItemDirectory() else {
                    loadRepresentation()
                    return
                }
                item.loadOriginalVideo(into: directoryURL) { originalURL in
                    guard let originalURL else {
                        try? FileManager.default.removeItem(at: directoryURL)
                        loadRepresentation()
                        return
                    }
                    finish { originalURL }
                }
            }
        }

        group.notify(queue: queue) {
            completion(resolved.compactMap { $0 }, failures)
        }
    }

    /// Moves each of the document picker's `urls` into its own temporary
    /// subdirectory, and describes the ones that could be moved and why the
    /// others could not be.
    ///
    /// The picker opens with `asCopy`, so each file is already a copy the app
    /// owns, and moving it avoids storing it twice (#2261).
    func moveDocuments(_ urls: [URL]) -> (loaded: [[String: Any]], failures: [LoadFailure]) {
        var loaded: [[String: Any]] = []
        var failures: [LoadFailure] = []
        for (index, url) in urls.enumerated() {
            do {
                loaded.append(try fileInfo(for: store(url, copying: false)))
            } catch {
                failures.append(LoadFailure(index: index, error: error))
            }
        }
        return (loaded, failures)
    }

    /// Describes a picked photo library asset without copying it, by its
    /// `assetIdentifier` and a `ph:///` URI. Returns `nil` for items that do
    /// not come from the photo library and so have no identifier.
    func assetInfo(
        for item: PickedMediaItem,
        preferringCompatible: Bool
    ) -> [String: Any]? {
        guard let assetIdentifier = item.assetIdentifier else {
            return nil
        }

        var name = item.suggestedName ?? assetIdentifier
        // Use the extension of the image or video representation. A Live
        // Photo registers its bundle type first, and its suggested name may
        // already end in that bundle's ".pvt" extension, so replace any
        // extension that is not an image or video one.
        let mediaType = MediaRepresentation.mediaType(
            in: item.registeredTypeIdentifiers,
            preferringCompatible: preferringCompatible)
        let currentExtension = (name as NSString).pathExtension
        let hasMediaExtension = UTType(filenameExtension: currentExtension)
            .map(MediaRepresentation.isMedia) ?? false
        if !hasMediaExtension, let ext = mediaType?.preferredFilenameExtension {
            if !currentExtension.isEmpty {
                name = (name as NSString).deletingPathExtension
            }
            name += ".\(ext)"
        }

        return [
            // Three slashes keep the identifier out of the URI host, which
            // would be lowercased and stop matching the identifier.
            "uri": "ph:///\(assetIdentifier)",
            "name": name,
            "assetIdentifier": assetIdentifier,
        ]
    }

    /// Moves a picked item into its own freshly created subdirectory of
    /// `temporaryDirectory`, or copies it when `copying` is set, for sources
    /// the app does not own.
    ///
    /// The destination used to be `NSTemporaryDirectory()` plus the source's
    /// `lastPathComponent`, which is not unique: two picked assets can share a
    /// file name. Photos edited in the Photos app are exported under a fixed
    /// name, and Live Photos arrive as `.pvt` packages. These copies also run
    /// concurrently, because `loadFileRepresentation` calls its completion
    /// handler on an arbitrary queue, once per selected item. Colliding names
    /// therefore raced:
    ///
    ///     A: fileExists? no  -> starts copying to /tmp/NAME
    ///     B: fileExists? yes -> removes /tmp/NAME, deleting A's in-flight copy
    ///     A: copyItem throws -> returns nil
    ///     B: copyItem throws -> returns nil
    ///
    /// Both items are then dropped by the `compactMap` over `resolved`, and
    /// when every item loses the race the picker calls back with `nil`, which
    /// reaches Dart as an empty list. That is indistinguishable from the user
    /// cancelling, so the failure is silent.
    ///
    /// Giving each item its own directory removes the shared destination, so
    /// the copies can no longer observe or delete each other. The existence
    /// check is gone with it, the directory is new every time. The
    /// directories live under `PickerTemporaryFiles.root()`, so
    /// `clearTemporaryFiles()` removes them without touching the app's own
    /// temporary files.
    ///
    /// Throws the file system error, such as a full disk, so the pick can
    /// report why the item could not be loaded.
    func store(_ sourceURL: URL, copying: Bool) throws -> URL {
        let destinationURL = try makeItemDirectory()
            .appendingPathComponent(sourceURL.lastPathComponent)

        if copying {
            try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
        } else {
            try FileManager.default.moveItem(at: sourceURL, to: destinationURL)
        }
        return destinationURL
    }

    /// Creates a new, uniquely named subdirectory of `temporaryDirectory` for
    /// one picked item. See `store` for why each item gets its own.
    func makeItemDirectory() throws -> URL {
        let directoryURL = temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        return directoryURL
    }

    /// Describes a stored file for Dart.
    func fileInfo(for fileURL: URL) throws -> [String: Any] {
        let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
        let size = values.fileSize

        var info: [String: Any] = [
            "path": fileURL.path,
            "identifier": fileURL.absoluteString,
            "name": fileURL.lastPathComponent,
        ]
        if let size { info["size"] = size }
        return info
    }
}
