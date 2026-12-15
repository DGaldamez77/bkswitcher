import Foundation
import CoreLocation
import Photos

struct PhotosLibrarySelection {
    let assetLocalIdentifier: String
    let originalFilename: String
    let exportedURL: URL
    let photoTakenDate: Date?
    let photoLocationText: String?

    /// Deep link that opens this photo in the macOS Photos app.
    var photosLibraryURL: URL? {
        let uuid = assetLocalIdentifier.split(separator: "/").first.map(String.init) ?? assetLocalIdentifier
        var components = URLComponents()
        components.scheme = "photos"
        components.host = "asset"
        components.queryItems = [URLQueryItem(name: "identifier", value: uuid)]
        return components.url
    }
}

enum PhotosLibraryCollectorError: LocalizedError {
    case accessDenied
    case noEligibleImagesFound
    case assetExportFailed(String, String)
    case albumUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .accessDenied:
            if Bundle.main.bundleURL.pathExtension == "app" {
                return "Photos library access denied. Grant access to BKSwitcher in System Settings > Privacy & Security > Photos."
            }
            let termProgram = ProcessInfo.processInfo.environment["TERM_PROGRAM"]?.lowercased() ?? ""
            if termProgram == "vscode" {
                return "Photos library access denied. Grant access to Visual Studio Code in System Settings > Privacy & Security > Photos."
            }
            if termProgram == "warp" {
                return "Photos library access denied. Grant access to Warp in System Settings > Privacy & Security > Photos."
            }
            return "Photos library access denied. Grant access to the app that launched bkswitcher (for example Visual Studio Code or Terminal) in System Settings > Privacy & Security > Photos."
        case .noEligibleImagesFound:
            return "No eligible images found in Photos library after applying excludedAlbums and allowedExtensions."
        case .assetExportFailed(let assetID, let details):
            return "Failed to export photo asset \(assetID): \(details)"
        case .albumUnavailable(let name):
            return "Could not find or create the Photos album \u{201C}\(name)\u{201D}."
        }
    }
}

/// Photos picked for a new background.
struct PhotoSelectionResult {
    let selections: [PhotosLibrarySelection]
    /// True when there weren't enough not-yet-shown photos left, so a new round of the photo
    /// history was started (see `PhotoHistory`).
    let startedNewCycle: Bool
    /// When a new round starts: the last unused photos of the previous round, which finish that
    /// round and shouldn't also count against the new one.
    let finishedPreviousRoundAssetIDs: Set<String>
    /// Eligible photos not yet shown in the current round, before this pick.
    let unusedBeforePick: Int
    let eligibleCount: Int
}

/// Outcome of adding photos to the curated album.
struct AlbumAddResult {
    let albumName: String
    let added: Int
    let alreadyInAlbum: Int
    /// Photos no longer in the library (deleted since the background was made).
    let missing: Int
    let createdAlbum: Bool
}

struct PhotosLibraryCollector {
    private static let geocodeCacheLock = NSLock()
    private static var geocodeCache: [String: String] = [:]
    private static let geocodeCacheLimit = 2000
    /// Picks `count` random photos, skipping excluded albums, disallowed file types and photos
    /// already shown in the current round (`alreadyUsedAssetIDs`). When fewer unused photos remain
    /// than needed, all of them are used and the rest are drawn at random from the others, which
    /// starts a new round.
    static func randomPhotos(
        count: Int,
        excludedAlbumNames: [String],
        allowedExtensions: Set<String>,
        alreadyUsedAssetIDs: Set<String> = [],
        stagingDirectory: URL
    ) throws -> PhotoSelectionResult {
        guard count > 0 else {
            return PhotoSelectionResult(selections: [], startedNewCycle: false, finishedPreviousRoundAssetIDs: [], unusedBeforePick: 0, eligibleCount: 0)
        }

        try ensureAuthorization()
        let excludedAssetIDs = excludedAssetIdentifiers(albumNames: excludedAlbumNames)
        let eligibleAssets = fetchEligibleAssets(excluding: excludedAssetIDs, allowedExtensions: allowedExtensions)

        guard !eligibleAssets.isEmpty else {
            throw PhotosLibraryCollectorError.noEligibleImagesFound
        }

        let unused = eligibleAssets.filter { !alreadyUsedAssetIDs.contains($0.localIdentifier) }
        let selectedAssets: [PHAsset]
        let startedNewCycle: Bool
        var finishedPreviousRound: Set<String> = []
        if unused.count >= count {
            selectedAssets = pickRandomAssets(from: unused, count: count)
            startedNewCycle = false
        } else {
            // Not enough fresh photos: use every remaining one, then fill from the rest of the
            // library at random. The fill photos open the next round.
            let unusedIDs = Set(unused.map(\.localIdentifier))
            let others = eligibleAssets.filter { !unusedIDs.contains($0.localIdentifier) }
            let fill = pickRandomAssets(from: others.isEmpty ? eligibleAssets : others, count: count - unused.count)
            selectedAssets = (unused + fill).shuffled()
            startedNewCycle = true
            finishedPreviousRound = unusedIDs
        }

        return PhotoSelectionResult(
            selections: try exportAssets(selectedAssets, to: stagingDirectory),
            startedNewCycle: startedNewCycle,
            finishedPreviousRoundAssetIDs: finishedPreviousRound,
            unusedBeforePick: unused.count,
            eligibleCount: eligibleAssets.count
        )
    }

    /// Re-exports a known set of assets, preserving the requested identifier order. Identifiers that
    /// no longer resolve (deleted from the library) are omitted, so callers must handle a short result.
    static func exportAssets(
        withLocalIdentifiers identifiers: [String],
        stagingDirectory: URL
    ) throws -> [PhotosLibrarySelection] {
        guard !identifiers.isEmpty else {
            return []
        }

        try ensureAuthorization()

        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var assetsByIdentifier: [String: PHAsset] = [:]
        fetched.enumerateObjects { asset, _, _ in
            assetsByIdentifier[asset.localIdentifier] = asset
        }

        let orderedAssets = identifiers.compactMap { assetsByIdentifier[$0] }
        return try exportAssets(orderedAssets, to: stagingDirectory)
    }

    /// Adds the given photos to the user album named `albumName` (matched ignoring case), creating
    /// the album if it doesn't exist. Photos already in it are skipped. Blocks; call off the main thread.
    static func addAssets(withLocalIdentifiers identifiers: [String], toAlbumNamed albumName: String) throws -> AlbumAddResult {
        try ensureAuthorization()

        let assets = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var found: [PHAsset] = []
        assets.enumerateObjects { asset, _, _ in found.append(asset) }

        let normalized = albumName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var album: PHAssetCollection?
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            .enumerateObjects { collection, _, stop in
                if collection.localizedTitle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalized {
                    album = collection
                    stop.pointee = true
                }
            }

        var createdAlbum = false
        if album == nil {
            var placeholderID: String?
            try PHPhotoLibrary.shared().performChangesAndWait {
                placeholderID = PHAssetCollectionChangeRequest
                    .creationRequestForAssetCollection(withTitle: albumName)
                    .placeholderForCreatedAssetCollection.localIdentifier
            }
            if let placeholderID {
                album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [placeholderID], options: nil).firstObject
            }
            createdAlbum = true
        }
        guard let album else {
            throw PhotosLibraryCollectorError.albumUnavailable(albumName)
        }

        var existing = Set<String>()
        PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in
            existing.insert(asset.localIdentifier)
        }
        let toAdd = found.filter { !existing.contains($0.localIdentifier) }
        if !toAdd.isEmpty {
            try PHPhotoLibrary.shared().performChangesAndWait {
                PHAssetCollectionChangeRequest(for: album)?.addAssets(toAdd as NSArray)
            }
        }

        return AlbumAddResult(
            albumName: album.localizedTitle ?? albumName,
            added: toAdd.count,
            alreadyInAlbum: found.count - toAdd.count,
            missing: Set(identifiers).count - found.count,
            createdAlbum: createdAlbum
        )
    }

    private static func ensureAuthorization() throws {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        switch current {
        case .authorized, .limited:
            return
        case .notDetermined:
            let semaphore = DispatchSemaphore(value: 0)
            var resolvedStatus = current
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                resolvedStatus = status
                semaphore.signal()
            }
            semaphore.wait()
            guard resolvedStatus == .authorized || resolvedStatus == .limited else {
                throw PhotosLibraryCollectorError.accessDenied
            }
        default:
            throw PhotosLibraryCollectorError.accessDenied
        }
    }

    private static func excludedAssetIdentifiers(albumNames: [String]) -> Set<String> {
        let normalizedAlbumNames = Set(albumNames.map { $0.lowercased() })
        guard !normalizedAlbumNames.isEmpty else {
            return []
        }

        let imageOnlyFetchOptions = PHFetchOptions()
        imageOnlyFetchOptions.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        var excluded: Set<String> = []

        for collection in matchingCollections(for: normalizedAlbumNames) {
            let assets = PHAsset.fetchAssets(in: collection, options: imageOnlyFetchOptions)
            assets.enumerateObjects { asset, _, _ in
                excluded.insert(asset.localIdentifier)
            }
        }

        return excluded
    }

    private static func matchingCollections(for normalizedAlbumNames: Set<String>) -> [PHAssetCollection] {
        var matches: [PHAssetCollection] = []

        func appendMatches(from fetchResult: PHFetchResult<PHAssetCollection>) {
            fetchResult.enumerateObjects { collection, _, _ in
                guard let title = collection.localizedTitle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                    return
                }
                if normalizedAlbumNames.contains(title) {
                    matches.append(collection)
                }
            }
        }

        appendMatches(from: PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil))
        appendMatches(from: PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .any, options: nil))
        return matches
    }

    private static func fetchEligibleAssets(excluding excludedAssetIDs: Set<String>, allowedExtensions: Set<String>) -> [PHAsset] {
        let fetchOptions = PHFetchOptions()
        fetchOptions.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        let assets = PHAsset.fetchAssets(with: .image, options: fetchOptions)

        var eligible: [PHAsset] = []
        eligible.reserveCapacity(assets.count)

        assets.enumerateObjects { asset, _, _ in
            if excludedAssetIDs.contains(asset.localIdentifier) {
                return
            }
            if !allowedExtensions.isEmpty && !hasAllowedExtension(asset: asset, allowedExtensions: allowedExtensions) {
                return
            }
            eligible.append(asset)
        }

        return eligible
    }

    private static func pickRandomAssets(from assets: [PHAsset], count: Int) -> [PHAsset] {
        guard !assets.isEmpty else {
            return []
        }

        if assets.count >= count {
            return Array(assets.shuffled().prefix(count))
        }

        var selected = assets.shuffled()
        while selected.count < count {
            if let extra = assets.randomElement() {
                selected.append(extra)
            }
        }
        return selected
    }

    private static func hasAllowedExtension(asset: PHAsset, allowedExtensions: Set<String>) -> Bool {
        guard let ext = preferredFileExtension(for: asset) else {
            return true
        }
        return allowedExtensions.contains(ext)
    }

    private static func preferredFileExtension(for asset: PHAsset) -> String? {
        for resource in PHAssetResource.assetResources(for: asset) {
            let ext = URL(fileURLWithPath: resource.originalFilename).pathExtension.lowercased()
            if !ext.isEmpty {
                return ext
            }
        }
        return nil
    }

    private static func exportAssets(_ assets: [PHAsset], to stagingDirectory: URL) throws -> [PhotosLibrarySelection] {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)

        let imageManager = PHImageManager.default()
        let requestOptions = PHImageRequestOptions()
        requestOptions.deliveryMode = .highQualityFormat
        requestOptions.isSynchronous = true
        requestOptions.isNetworkAccessAllowed = true
        requestOptions.version = .current

        var selections: [PhotosLibrarySelection] = []
        selections.reserveCapacity(assets.count)

        for (index, asset) in assets.enumerated() {
            let selection: PhotosLibrarySelection = try autoreleasepool {
                var imageData: Data?
                var exportError: Error?
                var wasCancelled = false

                imageManager.requestImageDataAndOrientation(for: asset, options: requestOptions) { data, _, _, info in
                    if let info {
                        if let cancelled = info[PHImageCancelledKey] as? Bool, cancelled {
                            wasCancelled = true
                            return
                        }
                        if let err = info[PHImageErrorKey] as? Error {
                            exportError = err
                            return
                        }
                    }
                    imageData = data
                }

                if let exportError {
                    throw PhotosLibraryCollectorError.assetExportFailed(asset.localIdentifier, exportError.localizedDescription)
                }
                guard !wasCancelled, let imageData else {
                    throw PhotosLibraryCollectorError.assetExportFailed(asset.localIdentifier, "Image request returned no data.")
                }

                let originalFilename = preferredFilename(for: asset)
                let ext = preferredFileExtension(for: asset) ?? "jpg"
                let destination = stagingDirectory.appendingPathComponent("asset-\(index)-\(UUID().uuidString)-\(originalFilename).\(ext)")
                try imageData.write(to: destination, options: .atomic)
                return PhotosLibrarySelection(
                    assetLocalIdentifier: asset.localIdentifier,
                    originalFilename: originalFilename,
                    exportedURL: destination,
                    photoTakenDate: asset.creationDate,
                    photoLocationText: formattedLocationText(from: asset.location)
                )
            }

            selections.append(selection)
        }

        return selections
    }

    private static func preferredFilename(for asset: PHAsset) -> String {
        for resource in PHAssetResource.assetResources(for: asset) {
            let trimmed = resource.originalFilename.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let base = URL(fileURLWithPath: trimmed).deletingPathExtension().lastPathComponent
                return sanitizedFilename(base)
            }
        }
        return "photo"
    }

    private static func sanitizedFilename(_ filename: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = filename.unicodeScalars.map { scalar -> Character in
            invalid.contains(scalar) ? "-" : Character(scalar)
        }
        let result = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? "photo" : result
    }

    private static func formattedLocationText(from location: CLLocation?) -> String? {
        guard let location else {
            return nil
        }

        let latitude = location.coordinate.latitude
        let longitude = location.coordinate.longitude
        guard latitude.isFinite, longitude.isFinite else {
            return nil
        }
        let cacheKey = locationCacheKey(latitude: latitude, longitude: longitude)
        if let cached = cachedLocationText(for: cacheKey) {
            return cached
        }

        guard let resolved = reverseGeocodedLocationText(from: location) else {
            return nil
        }
        storeLocationText(resolved, for: cacheKey)
        return resolved
    }

    private static func locationCacheKey(latitude: Double, longitude: Double) -> String {
        let roundedLatitude = (latitude * 10_000).rounded() / 10_000
        let roundedLongitude = (longitude * 10_000).rounded() / 10_000
        return String(format: "%.4f,%.4f", roundedLatitude, roundedLongitude)
    }

    private static func cachedLocationText(for key: String) -> String? {
        geocodeCacheLock.lock()
        defer { geocodeCacheLock.unlock() }
        return geocodeCache[key]
    }

    private static func storeLocationText(_ text: String, for key: String) {
        geocodeCacheLock.lock()
        defer { geocodeCacheLock.unlock() }

        if geocodeCache.count >= geocodeCacheLimit, let staleKey = geocodeCache.keys.first {
            geocodeCache.removeValue(forKey: staleKey)
        }
        geocodeCache[key] = text
    }

    private static func reverseGeocodedLocationText(from location: CLLocation) -> String? {
        let geocoder = CLGeocoder()
        var resolvedPlacemark: CLPlacemark?
        var didComplete = false

        geocoder.reverseGeocodeLocation(location) { placemarks, _ in
            resolvedPlacemark = placemarks?.first
            didComplete = true
        }

        let deadline = Date().addingTimeInterval(4)
        while !didComplete && Date() < deadline {
            // On a background thread the run loop has no input sources and returns immediately;
            // the geocoder then calls back on the main thread, so just wait briefly instead of spinning.
            if !RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05)) {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        if !didComplete {
            geocoder.cancelGeocode()
            return nil
        }

        guard let placemark = resolvedPlacemark else {
            return nil
        }

        let locality = normalizedComponent(placemark.locality)
            ?? normalizedComponent(placemark.subAdministrativeArea)
            ?? normalizedComponent(placemark.name)
        let region = normalizedComponent(placemark.administrativeArea)
            ?? normalizedComponent(placemark.subAdministrativeArea)
        let countryCode = normalizedComponent(placemark.isoCountryCode)?.uppercased()
        let country = normalizedComponent(placemark.country)

        var components: [String] = []
        if let locality {
            components.append(locality)
        }
        if let region, !components.contains(region) {
            components.append(region)
        }
        if countryCode != "US", let country, !components.contains(country) {
            components.append(country)
        }

        return components.isEmpty ? nil : components.joined(separator: ", ")
    }

    private static func normalizedComponent(_ value: String?) -> String? {
        guard let value else {
            return nil
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
