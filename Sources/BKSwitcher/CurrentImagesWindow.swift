import AppKit
import ImageIO
import SwiftUI

/// One photo from the current wallpaper's run, as shown in the `--current-images` window.
struct CurrentImageItem: Identifiable {
    let id: Int
    let photo: RunManifestPhoto
    /// The copy exported from Photos for this run (`used-photos/<stamp>/...`).
    let exportedURL: URL

    /// File name with extension, e.g. `IMG_1732.heic`. The manifest records the name without an
    /// extension, so it is taken from the exported copy (which keeps the original's extension).
    var fileName: String {
        let name = photo.originalFilename
        let ext = exportedURL.pathExtension
        guard !ext.isEmpty, URL(fileURLWithPath: name).pathExtension.lowercased() != ext.lowercased() else {
            return name
        }
        return "\(name).\(ext)"
    }

    var fileExists: Bool {
        FileManager.default.fileExists(atPath: exportedURL.path)
    }
}

/// Selection state for "Add Images to Curated Album".
final class CuratedSelectionModel: ObservableObject {
    /// nil when no curated album is configured (the feature is disabled).
    let albumName: String?
    @Published var isSelecting = false
    @Published var selected: Set<Int> = []
    @Published var isAdding = false

    init(albumName: String?) {
        self.albumName = albumName
    }

    func toggle(_ id: Int) {
        if selected.contains(id) {
            selected.remove(id)
        } else {
            selected.insert(id)
        }
    }

    func begin() {
        selected = []
        isSelecting = true
    }

    func end() {
        selected = []
        isSelecting = false
    }
}

/// Window contents: a header describing the run, then a grid of every photo used in the collage.
struct CurrentImagesView: View {
    let manifest: RunManifest
    let items: [CurrentImageItem]
    let collageURL: URL
    @ObservedObject var selection: CuratedSelectionModel
    let onAddToAlbum: ([CurrentImageItem]) -> Void
    let onClose: () -> Void

    private static let runDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                if selection.isSelecting {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Select photos to add to \u{201C}\(selection.albumName ?? "")\u{201D}")
                            .font(.headline)
                        Text("\(selection.selected.count) of \(items.count) selected  ·  Click photos to select or deselect them")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if selection.isAdding {
                        ProgressView().controlSize(.small)
                    }
                    Button(selection.selected.count == items.count ? "Deselect All" : "Select All") {
                        if selection.selected.count == items.count {
                            selection.selected = []
                        } else {
                            selection.selected = Set(items.map(\.id))
                        }
                    }
                    .disabled(selection.isAdding)
                    Button("Cancel") { selection.end() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(selection.isAdding)
                    Button("Done") {
                        onAddToAlbum(items.filter { selection.selected.contains($0.id) })
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection.selected.isEmpty || selection.isAdding)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(items.count) photo\(items.count == 1 ? "" : "s") in the current background")
                            .font(.headline)
                        Text("Generated \(Self.runDateFormatter.string(from: manifest.generatedAt))  ·  Click a photo to copy its file name")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Add Images to Curated Album…") { selection.begin() }
                        .disabled(selection.albumName == nil)
                        .help(selection.albumName.map { "Choose photos to add to the \u{201C}\($0)\u{201D} album in Photos" }
                              ?? "Set a curated album in Configuration to turn this on")
                    Button("Open Collage") {
                        NSWorkspace.shared.open(collageURL)
                    }
                    .disabled(!FileManager.default.fileExists(atPath: collageURL.path))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 320), spacing: 16)], spacing: 16) {
                    ForEach(items) { item in
                        CurrentImageCard(
                            item: item,
                            isSelecting: selection.isSelecting,
                            isSelected: selection.selected.contains(item.id),
                            onToggleSelection: { selection.toggle(item.id) }
                        )
                    }
                }
                .padding(16)
            }

            Divider()
            HStack {
                Spacer()
                if selection.isSelecting {
                    Button("Close", action: onClose)
                } else {
                    Button("Close", action: onClose)
                        .keyboardShortcut(.cancelAction)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(12)
        }
        .frame(minWidth: 560, idealWidth: 1000, minHeight: 420, idealHeight: 760)
    }
}

private struct CurrentImageCard: View {
    let item: CurrentImageItem
    let isSelecting: Bool
    let isSelected: Bool
    let onToggleSelection: () -> Void
    @State private var thumbnail: NSImage?
    @State private var isHovering = false
    @State private var showCopied = false

    private static let takenDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM/dd/yyyy"
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.black.opacity(0.85))
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(4)
                } else if item.fileExists {
                    ProgressView().controlSize(.small)
                } else {
                    Text("Image file no longer available")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding()
                }
            }
            .frame(height: 190)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.accentColor, lineWidth: isSelected ? 4 : (isHovering ? 2 : 0))
            )
            .overlay(alignment: .topTrailing) {
                if isSelecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, isSelected ? Color.accentColor : Color.black.opacity(0.35))
                        .padding(8)
                }
            }
            .overlay(alignment: .bottom) {
                if showCopied {
                    Text("File name copied")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.bottom, 8)
                        .transition(.opacity)
                }
            }

            Text(item.fileName)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(item.photo.photoTakenDate.map { Self.takenDateFormatter.string(from: $0) } ?? "Date unknown")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(item.photo.photoLocationText ?? "Location unknown")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture {
            if isSelecting {
                onToggleSelection()
            } else {
                copyFileName()
            }
        }
        .help(isSelecting ? (isSelected ? "Click to deselect" : "Click to select") : "Click to copy \u{201C}\(item.fileName)\u{201D}")
        .contextMenu {
            Button("Copy File Name", action: copyFileName)
            Button("Open in Photos", action: openInPhotos)
            Button("Open Exported Copy") { NSWorkspace.shared.open(item.exportedURL) }
                .disabled(!item.fileExists)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.exportedURL]) }
                .disabled(!item.fileExists)
        }
        .task(id: item.exportedURL) {
            if let cgImage = await Self.loadThumbnail(url: item.exportedURL, maxPixelSize: 640) {
                thumbnail = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            }
        }
    }

    /// Copies the photo's file name with extension (as shown on the card) to the clipboard.
    private func copyFileName() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(item.fileName, forType: .string)

        withAnimation(.easeOut(duration: 0.15)) { showCopied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeIn(duration: 0.3)) { showCopied = false }
        }
    }

    private func openInPhotos() {
        if let url = item.photo.libraryUrl {
            NSWorkspace.shared.open(url)
        }
    }

    /// Decodes a downsampled, orientation-corrected thumbnail off the main thread. ImageIO avoids
    /// decoding full-resolution HEIC/JPEG files just to show a small preview.
    private static func loadThumbnail(url: URL, maxPixelSize: Int) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                return nil
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
    }
}

/// Hosts the photo grid for the current background. `onClose` runs when the window closes.
final class CurrentImagesWindowController: NSObject, NSWindowDelegate {
    private let manifest: RunManifest
    private let items: [CurrentImageItem]
    private let collageURL: URL
    private let onClose: () -> Void
    private let selection: CuratedSelectionModel
    private var window: NSWindow?

    init(manifest: RunManifest, outputDirectory: URL, onClose: @escaping () -> Void) {
        self.manifest = manifest
        self.onClose = onClose
        self.selection = CuratedSelectionModel(albumName: (try? AppConfig.loadForEditing())?.normalizedCuratedAlbumName)
        let photosDirectory = outputDirectory.appendingPathComponent("used-photos/\(manifest.stamp)", isDirectory: true)
        self.items = manifest.photos.enumerated().map { index, photo in
            CurrentImageItem(
                id: index,
                photo: photo,
                exportedURL: photosDirectory.appendingPathComponent(photo.exportedFilename)
            )
        }
        self.collageURL = outputDirectory.appendingPathComponent("wallpaper-\(manifest.stamp).jpg")
    }

    func show() {
        let view = CurrentImagesView(
            manifest: manifest,
            items: items,
            collageURL: collageURL,
            selection: selection,
            onAddToAlbum: { [weak self] items in self?.addToCuratedAlbum(items) },
            onClose: { [weak self] in self?.window?.close() }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 760),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "BKSwitcher – Current Images"
        window.contentView = NSHostingView(rootView: view)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
    }

    /// Adds the chosen photos to the curated album off the main thread, then reports the result.
    /// The selection stays open if it fails, so the user can retry.
    private func addToCuratedAlbum(_ items: [CurrentImageItem]) {
        guard let albumName = selection.albumName, !items.isEmpty else {
            return
        }
        selection.isAdding = true
        let identifiers = items.map(\.photo.assetLocalIdentifier)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Result { try PhotosLibraryCollector.addAssets(withLocalIdentifiers: identifiers, toAlbumNamed: albumName) }
            DispatchQueue.main.async {
                guard let self else {
                    return
                }
                self.selection.isAdding = false
                let alert = NSAlert()
                switch outcome {
                case .success(let result):
                    self.selection.end()
                    alert.messageText = result.added == 0
                        ? "No new photos added to \u{201C}\(result.albumName)\u{201D}"
                        : "Added \(result.added) photo\(result.added == 1 ? "" : "s") to \u{201C}\(result.albumName)\u{201D}"
                    var details: [String] = []
                    if result.createdAlbum {
                        details.append("The album didn't exist, so it was created.")
                    }
                    if result.alreadyInAlbum > 0 {
                        details.append("\(result.alreadyInAlbum) photo\(result.alreadyInAlbum == 1 ? " was" : "s were") already in the album.")
                    }
                    if result.missing > 0 {
                        details.append("\(result.missing) photo\(result.missing == 1 ? " is" : "s are") no longer in your Photos library.")
                    }
                    alert.informativeText = details.joined(separator: " ")
                case .failure(let error):
                    alert.alertStyle = .warning
                    alert.messageText = "Could not add photos to \u{201C}\(albumName)\u{201D}"
                    alert.informativeText = error.localizedDescription
                }
                if let window = self.window {
                    alert.beginSheetModal(for: window)
                } else {
                    alert.runModal()
                }
            }
        }
    }

    /// Brings an already-open window back to the front.
    func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
        window?.releaseContentAfterClose()
        window = nil
    }
}

/// Opens the window listing the photos from the most recent run (the current background).
func runCurrentImagesWindow(manifest: RunManifest, outputDirectory: URL) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    app.mainMenu = makeStandardMainMenu(appName: "BKSwitcher Current Images")

    let controller = CurrentImagesWindowController(manifest: manifest, outputDirectory: outputDirectory) {
        NSApp.terminate(nil)
    }
    controller.show()
    app.activate(ignoringOtherApps: true)
    app.run()
    withExtendedLifetime(controller) {}
    exit(0)
}
