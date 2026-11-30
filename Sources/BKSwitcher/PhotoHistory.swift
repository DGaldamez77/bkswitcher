import Foundation

/// One photo placed in one generated background.
struct PhotoHistoryEntry: Codable, Identifiable {
    let assetLocalIdentifier: String
    /// File name with extension, e.g. `IMG_1732.heic`.
    let fileName: String
    let usedAt: Date
    /// The run (`wallpaper-<stamp>.jpg`) this photo appeared in.
    let runStamp: String
    let photoTakenDate: Date?
    let photoLocationText: String?

    var id: String { "\(runStamp)|\(assetLocalIdentifier)" }

    /// Deep link that opens the photo in the Photos app.
    var libraryUrl: URL? {
        let uuid = assetLocalIdentifier.split(separator: "/").first.map(String.init) ?? assetLocalIdentifier
        var components = URLComponents()
        components.scheme = "photos"
        components.host = "asset"
        components.queryItems = [URLQueryItem(name: "identifier", value: uuid)]
        return components.url
    }
}

/// Memory of photos already used in backgrounds, so random selection doesn't keep showing the same
/// pictures.
///
/// - `entries` is the browsable history (newest last), capped at `maximumEntries`.
/// - `currentCycleAssetIDs` is every photo shown since the current round started. Those photos are
///   skipped when picking new ones. Once too few unused photos remain, a new round starts, so every
///   eligible photo gets shown before any repeats.
///
/// Stored at `~/Library/Application Support/BKSwitcher/photo-history.json` (next to the config,
/// not in the cache folder, which is pruned).
struct PhotoHistory: Codable {
    static let fileName = "photo-history.json"
    static let maximumEntries = 20_000

    private(set) var entries: [PhotoHistoryEntry] = []
    private(set) var currentCycleAssetIDs: Set<String> = []
    private(set) var currentCycleStartedAt: Date?

    static var fileURL: URL {
        AppConfig.configURL.deletingLastPathComponent().appendingPathComponent(fileName)
    }

    private static let lock = NSLock()

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// Loads the history. If there is no history file yet, it is seeded from the run manifests
    /// still in `outputDirectory` (the last few backgrounds) and saved.
    static func load(seedingFrom outputDirectory: URL?) -> PhotoHistory {
        lock.lock()
        defer { lock.unlock() }

        if let data = try? Data(contentsOf: fileURL),
           let history = try? decoder.decode(PhotoHistory.self, from: data) {
            return history
        }

        var history = PhotoHistory()
        if let outputDirectory {
            for manifest in RunManifest.loadAll(in: outputDirectory).sorted(by: { $0.generatedAt < $1.generatedAt }) {
                history.append(
                    manifest.photos.map { photo in
                        PhotoHistoryEntry(
                            assetLocalIdentifier: photo.assetLocalIdentifier,
                            fileName: fileNameWithExtension(original: photo.originalFilename, exported: photo.exportedFilename),
                            usedAt: manifest.generatedAt,
                            runStamp: manifest.stamp,
                            photoTakenDate: photo.photoTakenDate,
                            photoLocationText: photo.photoLocationText
                        )
                    }
                )
            }
            if !history.entries.isEmpty {
                try? history.writeUnlocked()
            }
        }
        return history
    }

    /// Records the photos picked for a new background and saves the history.
    static func recordRun(
        selections: [PhotosLibrarySelection],
        runStamp: String,
        at date: Date,
        startedNewCycle: Bool,
        finishedPreviousRoundAssetIDs: Set<String> = [],
        outputDirectory: URL
    ) throws {
        var history = load(seedingFrom: outputDirectory)
        lock.lock()
        defer { lock.unlock() }

        if startedNewCycle {
            history.currentCycleAssetIDs = []
            history.currentCycleStartedAt = date
        }
        history.append(
            selections.map { selection in
                PhotoHistoryEntry(
                    assetLocalIdentifier: selection.assetLocalIdentifier,
                    fileName: fileNameWithExtension(
                        original: selection.originalFilename,
                        exported: selection.exportedURL.lastPathComponent
                    ),
                    usedAt: date,
                    runStamp: runStamp,
                    photoTakenDate: selection.photoTakenDate,
                    photoLocationText: selection.photoLocationText
                )
            }
        )
        if startedNewCycle {
            // Those photos closed out the previous round; only the fill photos open the new one.
            history.currentCycleAssetIDs.subtract(finishedPreviousRoundAssetIDs)
        }
        try history.writeUnlocked()
    }

    /// Deletes all history, so every photo becomes eligible again.
    static func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL)
        try PhotoHistory().writeUnlocked()
    }

    /// History grouped by background, newest first.
    var runsNewestFirst: [(runStamp: String, usedAt: Date, entries: [PhotoHistoryEntry])] {
        var order: [String] = []
        var grouped: [String: [PhotoHistoryEntry]] = [:]
        for entry in entries {
            if grouped[entry.runStamp] == nil {
                order.append(entry.runStamp)
            }
            grouped[entry.runStamp, default: []].append(entry)
        }
        return order.reversed().compactMap { stamp in
            guard let runEntries = grouped[stamp], let first = runEntries.first else {
                return nil
            }
            return (stamp, first.usedAt, runEntries)
        }
    }

    private mutating func append(_ newEntries: [PhotoHistoryEntry]) {
        entries.append(contentsOf: newEntries)
        if entries.count > Self.maximumEntries {
            entries.removeFirst(entries.count - Self.maximumEntries)
        }
        currentCycleAssetIDs.formUnion(newEntries.map(\.assetLocalIdentifier))
        if currentCycleStartedAt == nil {
            currentCycleStartedAt = newEntries.first?.usedAt
        }
    }

    private func writeUnlocked() throws {
        let url = Self.fileURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder.encode(self).write(to: url, options: .atomic)
    }

    /// Manifests record the original name without an extension; the exported copy keeps it.
    static func fileNameWithExtension(original: String, exported: String) -> String {
        let ext = URL(fileURLWithPath: exported).pathExtension
        guard !ext.isEmpty, URL(fileURLWithPath: original).pathExtension.lowercased() != ext.lowercased() else {
            return original
        }
        return "\(original).\(ext)"
    }
}
