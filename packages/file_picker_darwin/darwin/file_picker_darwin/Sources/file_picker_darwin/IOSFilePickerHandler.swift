#if os(iOS)
import AVFoundation
import Flutter
import Foundation
import PhotosUI
import UniformTypeIdentifiers
import UIKit

final class IOSFilePickerHandler: NSObject,
    FlutterStreamHandler,
    PHPickerViewControllerDelegate,
    UIDocumentPickerDelegate,
    UIAdaptivePresentationControllerDelegate {

    private weak var registrar: FlutterPluginRegistrar?

    private var result: FlutterResult?
    private var eventSink: FlutterEventSink?
    private var allowMultipleSelection = false
    private var assetRepresentationMode = PHPickerConfiguration.AssetRepresentationMode.automatic
    private var orderedSelection = true
    private var copyMedia = true
    private var isDirectoryPicker = false
    private var isFileAndDirectoryPicker = false
    private var isSaveFile = false
    /// The temporary file `saveFile` exports, which only lives until the
    /// request ends.
    private var exportFile: URL?
    /// The picker shown for the pending request, to tell a request that is
    /// still open from one whose picker went away without a callback.
    private weak var presentedPicker: UIViewController?
    private var pickerWasPresented = false
    private var isLoadingPickedItems = false
    private let loader = PickLoader()

    init(registrar: FlutterPluginRegistrar) {
        self.registrar = registrar
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        if call.method == "clear" {
            _ = clearTemporaryFiles()
            result(nil)
            return
        }

        if self.result != nil {
            let isStale = PendingRequest.isStale(
                wasPresented: pickerWasPresented,
                isStillPresented: presentedPicker?.presentingViewController != nil,
                isLoadingPickedItems: isLoadingPickedItems)
            guard isStale else {
                result(
                    FlutterError(
                        code: "multiple_request",
                        message: "Cancelled by a second request",
                        details: nil))
                return
            }
            // The previous picker is gone without telling us, so its request
            // completes as cancelled instead of blocking this one (#2291).
            finishCurrentRequest(nil)
        }

        self.result = result
        presentedPicker = nil
        pickerWasPresented = false

        if call.method == "dir" {
            isDirectoryPicker = true
            allowMultipleSelection = false
            presentDocumentPicker(
                contentTypes: [.folder],
                allowsMultipleSelection: false,
                asDirectoryPicker: true)
            return
        }

        guard let arguments = call.arguments as? [String: Any] else {
            self.result?(
                FlutterError(
                    code: "invalid_arguments",
                    message: "Expected method arguments as a map.",
                    details: nil))
            self.result = nil
            return
        }

        allowMultipleSelection =
            (arguments["allowMultipleSelection"] as? Bool) ?? false
        assetRepresentationMode = resolveAssetRepresentationMode(
            arguments["assetRepresentationMode"] as? String)
        orderedSelection = (arguments["orderedSelection"] as? Bool) ?? true
        copyMedia = (arguments["copyMedia"] as? Bool) ?? true

        switch call.method {
        case "any":
            presentDocumentPicker(
                contentTypes: [.item],
                allowsMultipleSelection: allowMultipleSelection,
                asDirectoryPicker: false)
        case "custom":
            let allowed = arguments["allowedExtensions"] as? [String] ?? []
            let contentTypes = resolveCustomContentTypes(allowed)
            if contentTypes.isEmpty {
                self.result?(
                    FlutterError(
                        code: "Unsupported file extension",
                        message:
                            "If you are providing extension filters make sure that you are only using FileType.custom and the extension are provided without the dot, (ie., jpg instead of .jpg).",
                        details: nil))
                self.result = nil
                return
            }
            presentDocumentPicker(
                contentTypes: contentTypes,
                allowsMultipleSelection: allowMultipleSelection,
                asDirectoryPicker: false)
        case "image", "video", "media":
            presentMediaPicker(
                type: call.method,
                allowsMultipleSelection: allowMultipleSelection)
        case "audio":
            presentDocumentPicker(
                contentTypes: [.audio],
                allowsMultipleSelection: allowMultipleSelection,
                asDirectoryPicker: false)
        case "save":
            saveFile(arguments)
        case "pickFileAndDirectoryPaths":
            let allowed = arguments["allowedExtensions"] as? [String] ?? []
            var contentTypes = allowed.isEmpty ? [.item] : resolveCustomContentTypes(allowed)
            if contentTypes.isEmpty {
                contentTypes = [.item]
            }
            contentTypes.append(.folder)
            isFileAndDirectoryPicker = true
            presentDocumentPicker(
                contentTypes: contentTypes,
                allowsMultipleSelection: true,
                asDirectoryPicker: false)
        default:
            result(FlutterMethodNotImplemented)
            self.result = nil
        }
    }

    func onListen(withArguments _: Any?, eventSink events: @escaping FlutterEventSink)
        -> FlutterError?
    {
        eventSink = events
        return nil
    }

    func onCancel(withArguments _: Any?) -> FlutterError? {
        eventSink = nil
        return nil
    }

    func picker(
        _ picker: PHPickerViewController,
        didFinishPicking results: [PHPickerResult]
    ) {
        picker.dismiss(animated: true)

        guard let currentResult = result else {
            return
        }

        if results.isEmpty {
            currentResult(nil)
            result = nil
            eventSink?(false)
            return
        }

        let preferringCompatible = assetRepresentationMode == .compatible
        // Without a copy, only the photo library identifier is returned, so
        // apps can open the original asset later without duplicating storage.
        if !copyMedia {
            let assets = results.compactMap {
                loader.assetInfo(for: $0, preferringCompatible: preferringCompatible)
            }
            complete(currentResult, pickedCount: results.count, loaded: assets)
            result = nil
            return
        }

        eventSink?(true)
        isLoadingPickedItems = true
        loader.loadMedia(
            results,
            preferringCompatible: preferringCompatible,
            fetchingOriginalVideo: assetRepresentationMode == .current
        ) { [weak self] loaded, failures in
            guard let self else {
                return
            }
            isLoadingPickedItems = false
            eventSink?(false)
            complete(
                currentResult,
                pickedCount: results.count,
                loaded: loaded,
                failures: failures)
            result = nil
        }
    }

    func documentPickerWasCancelled(_: UIDocumentPickerViewController) {
        finishCurrentRequest(nil)
    }

    func presentationControllerWillDismiss(
        _ presentationController: UIPresentationController
    ) {
        // UIKit calls this as soon as the user starts pulling the sheet down,
        // even if they let it spring back, so finishing right away would
        // report a cancellation while the picker is still open and drop the
        // later selection. Wait for the dismissal to end instead. A fast swipe
        // may never reach presentationControllerDidDismiss, so this still
        // finishes the request when the dismissal completes.
        guard
            let coordinator = presentationController.presentedViewController
                .transitionCoordinator
        else {
            finishCurrentRequest(nil)
            return
        }
        coordinator.animate(alongsideTransition: nil) { [weak self] context in
            if !context.isCancelled {
                self?.finishCurrentRequest(nil)
            }
        }
    }

    func presentationControllerDidDismiss(
        _: UIPresentationController
    ) {
        finishCurrentRequest(nil)
    }

    func documentPicker(
        _: UIDocumentPickerViewController,
        didPickDocumentsAt urls: [URL]
    ) {
        guard let currentResult = result else {
            return
        }

        if isSaveFile {
            eventSink?(false)
            currentResult(urls.first?.path)
            result = nil
            isSaveFile = false
            discardExport()
            return
        }

        if isDirectoryPicker {
            currentResult(urls.first?.path)
            result = nil
            isDirectoryPicker = false
            return
        }

        if isFileAndDirectoryPicker {
            currentResult(urls.map { $0.path })
            result = nil
            isFileAndDirectoryPicker = false
            return
        }

        let documents = loader.moveDocuments(urls)
        complete(
            currentResult,
            pickedCount: urls.count,
            loaded: documents.loaded,
            failures: documents.failures)
        result = nil
    }

    /// Completes a pick of `pickedCount` items with the ones that could be
    /// `loaded`, following `PickOutcome`. `failures` holds why the others
    /// could not be, where an error was available.
    private func complete(
        _ currentResult: FlutterResult,
        pickedCount: Int,
        loaded: [[String: Any]],
        failures: [LoadFailure] = []
    ) {
        switch PickOutcome.resolve(pickedCount: pickedCount, loaded: loaded) {
        case .cancelled:
            currentResult(nil)
        case .loaded(let items):
            currentResult(items)
        case .loadFailed:
            currentResult(loadFailedError(failures))
        }
    }

    /// The error for a pick where the user picked at least one item but none
    /// could be loaded, for example photos only stored in iCloud while the
    /// device is offline, or a device with no space left for the copy.
    /// Completing with `nil` instead would look like a cancellation to the app.
    ///
    /// `details` lists one `LoadFailure.details` map per item that failed with
    /// an error, in pick order, so the app can tell those causes apart. It is
    /// empty when no error was available, for example with `copyMedia: false`.
    private func loadFailedError(_ failures: [LoadFailure]) -> FlutterError {
        FlutterError(
            code: "load_failed",
            message: "None of the picked items could be loaded.",
            details: failures.sorted { $0.index < $1.index }.map(\.details))
    }

    private func presentMediaPicker(type: String, allowsMultipleSelection: Bool) {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.preferredAssetRepresentationMode = assetRepresentationMode
        configuration.selectionLimit = allowsMultipleSelection ? 0 : 1
        // Ordered selection keeps the results in the order the user picked
        // them, but disables swipe to select, so apps can opt out.
        if orderedSelection, #available(iOS 15.0, *) {
            configuration.selection = .ordered
        }

        switch type {
        case "image":
            configuration.filter = .images
        case "video":
            configuration.filter = .videos
        default:
            configuration.filter = .any(of: [.images, .videos])
        }

        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        picker.presentationController?.delegate = self
        present(picker)
    }

    private func presentDocumentPicker(
        contentTypes: [UTType],
        allowsMultipleSelection: Bool,
        asDirectoryPicker: Bool
    ) {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes,
            asCopy: !asDirectoryPicker)
        picker.delegate = self
        picker.presentationController?.delegate = self
        picker.allowsMultipleSelection = allowsMultipleSelection
        present(picker)
    }

    private func saveFile(_ arguments: [String: Any]) {
        isSaveFile = true
        let fileName = (arguments["fileName"] as? String) ?? ""
        let bytes = arguments["bytes"] as? FlutterStandardTypedData
        let tempFile = PickerTemporaryFiles.uniqueExportURL(fileName: fileName)
        exportFile = tempFile

        eventSink?(true)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                guard let data = bytes?.data else {
                    throw NSError(
                        domain: "file_picker", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "File bytes are missing."])
                }
                try FileManager.default.createDirectory(
                    at: tempFile.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: tempFile, options: .atomic)
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.eventSink?(false)
                    self.result?(
                        FlutterError(
                            code: "save_file_error",
                            message: error.localizedDescription,
                            details: nil))
                    self.result = nil
                    self.isSaveFile = false
                    self.discardExport()
                }
                return
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let picker = UIDocumentPickerViewController(
                    forExporting: [tempFile],
                    asCopy: true)
                picker.delegate = self
                picker.presentationController?.delegate = self
                self.present(picker)
            }
        }
    }

    private func resolveCustomContentTypes(_ allowedExtensions: [String]) -> [UTType] {
        allowedExtensions.compactMap { ext in
            let sanitized = ext.hasPrefix(".") ? String(ext.dropFirst()) : ext
            return UTType(filenameExtension: sanitized)
        }
    }

    private func resolveAssetRepresentationMode(
        _ value: String?
    ) -> PHPickerConfiguration.AssetRepresentationMode {
        switch value {
        case "current":
            return .current
        case "compatible":
            return .compatible
        default:
            return .automatic
        }
    }

    private func clearTemporaryFiles() -> Bool {
        do {
            try PickerTemporaryFiles.clear(keeping: exportFile)
            return true
        } catch {
            return false
        }
    }
    
    private func getKeyWindow() -> UIWindow? {
        if #available(iOS 15.0, *) {
            return self.registrar?.viewController?.view.window?.windowScene?.keyWindow
        } else {
            return self.registrar?.viewController?.view.window?.windowScene?.windows
                .filter({ $0.isKeyWindow }).first
        }
    }

    private func topViewController() -> UIViewController? {
        var topController = getKeyWindow()?.rootViewController

        while topController?.presentedViewController != nil {
            topController = topController?.presentedViewController
        }

        return topController
    }

    /// Shows `picker` for the pending request and remembers it.
    private func present(_ picker: UIViewController) {
        presentedPicker = picker
        pickerWasPresented = true
        topViewController()?.present(picker, animated: true)
    }

    /// Deletes the temporary file of a save once its request is over, after a
    /// save, a cancel or a failure. `asCopy` gives the destination its own copy.
    private func discardExport() {
        guard let file = exportFile else { return }
        exportFile = nil
        PickerTemporaryFiles.removeExport(file)
    }

    private func finishCurrentRequest(_ value: Any?) {
        guard let currentResult = result else {
            return
        }

        if isSaveFile {
            eventSink?(false)
            isSaveFile = false
            discardExport()
        }

        isDirectoryPicker = false
        isFileAndDirectoryPicker = false
        result = nil
        currentResult(value)
    }
}

extension PHPickerResult: PickedMediaItem {
    var suggestedName: String? {
        itemProvider.suggestedName
    }

    var registeredTypeIdentifiers: [String] {
        itemProvider.registeredTypeIdentifiers
    }

    func loadFile(
        forTypeIdentifier typeIdentifier: String,
        completion: @escaping (URL?, Error?) -> Void
    ) {
        itemProvider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
            completion(url, error)
        }
    }

    /// Fetches a picked video's file via `PHAssetResource` instead of the
    /// item provider, writing it once into `directory`, and calls
    /// `completion` with the written file's URL, or `nil` whenever this path
    /// does not apply, in which case the caller falls back to
    /// `loadFileRepresentation`.
    ///
    /// This exists because `loadFileRepresentation` ignores
    /// `PHPickerConfiguration.preferredAssetRepresentationMode.current` for
    /// slow-motion videos: it always re-renders the slow-motion composition
    /// into a 30 fps H.264 file, at roughly real-time speed
    /// (https://developer.apple.com/forums/thread/693127). Reading the asset's
    /// resource returns the actual high-frame-rate file. It needs
    /// photo-library read access plus an asset identifier; the picker only
    /// provides identifiers when initialized with a `PHPhotoLibrary`.
    func loadOriginalVideo(
        into directory: URL,
        completion: @escaping (URL?) -> Void
    ) {
        guard let assetIdentifier else {
            completion(nil)
            return
        }

        let authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard authStatus == .authorized || authStatus == .limited else {
            completion(nil)
            return
        }

        guard let asset = PHAsset.fetchAssets(
            withLocalIdentifiers: [assetIdentifier], options: nil
        ).firstObject, asset.mediaType == .video else {
            completion(nil)
            return
        }

        let resources = PHAssetResource.assetResources(for: asset)
        let original = resources.first(where: { $0.type == .video })
        // Slow-motion is stored as an adjustment, so a slow-mo capture has a
        // .fullSizeVideo resource — the rendered 30 fps H.264 bake this whole
        // path exists to avoid, and Photos may spend minutes generating it.
        // For high-frame-rate assets always take the original .video resource;
        // for anything else prefer the edited render when one exists so
        // `.current` keeps meaning "what the library currently shows".
        let isHighFrameRate = asset.mediaSubtypes.contains(.videoHighFrameRate)
        guard let resource = isHighFrameRate
            ? original
            : resources.first(where: { $0.type == .fullSizeVideo }) ?? original
        else {
            completion(nil)
            return
        }

        // An edited render is named after the edit, such as
        // "FullSizeRender.mov", so name the file after the original and keep
        // only the extension of the resource that is written.
        let baseName = ((original ?? resource).originalFilename as NSString)
            .deletingPathExtension
        let pathExtension = (resource.originalFilename as NSString).pathExtension
        let fileName = pathExtension.isEmpty ? baseName : "\(baseName).\(pathExtension)"
        let destinationURL = directory.appendingPathComponent(fileName)

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        PHAssetResourceManager.default().writeData(
            for: resource, toFile: destinationURL, options: options
        ) { error in
            completion(error == nil ? destinationURL : nil)
        }
    }
}
#endif
