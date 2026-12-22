import AppKit
import ImageIO
import Photos
import SwiftUI

/// Backs the photo history window; reloads from disk on demand.
final class PhotoHistoryModel: ObservableObject {
    @Published private(set) var history: PhotoHistory
    let outputDirectory: URL?

    init(outputDirectory: URL?) {
        self.outputDirectory = outputDirectory
        self.history = PhotoHistory.load(seedingFrom: outputDirectory)
    }

    func reload() {
        history = PhotoHistory.load(seedingFrom: outputDirectory)
    }
}

struct PhotoHistoryView: View {
    @ObservedObject var model: PhotoHistoryModel
    let onClear: () -> Void
    let onClose: () -> Void

    static let runDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .full
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    var body: some View {
        let runs = model.history.runsNewestFirst
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(model.history.entries.count) photo\(model.history.entries.count == 1 ? "" : "s") used in \(runs.count) background\(runs.count == 1 ? "" : "s")")
                        .font(.headline)
                    Text(roundDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Clear History…", action: onClear)
                    .disabled(model.history.entries.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            if runs.isEmpty {
                VStack(spacing: 6) {
                    Text("No photo history yet").font(.title3)
                    Text("Photos are recorded here each time a new background is generated.")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20, pinnedViews: [.sectionHeaders]) {
                        ForEach(runs, id: \.runStamp) { run in
                            Section {
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 260), spacing: 14)], spacing: 14) {
                                    ForEach(run.entries) { entry in
                                        PhotoHistoryCard(entry: entry, outputDirectory: model.outputDirectory)
                                    }
                                }
                                .padding(.horizontal, 16)
                            } header: {
                                HStack {
                                    Text(Self.runDateFormatter.string(from: run.usedAt))
                                        .font(.subheadline.weight(.semibold))
                                    Text("· \(run.entries.count) photo\(run.entries.count == 1 ? "" : "s")")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 6)
                                .background(.bar)
                            }
                        }
                    }
                    .padding(.vertical, 12)
                }
            }

            Divider()
            HStack {
                Text("Click a photo to copy its file name")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Close", action: onClose)
                    .keyboardShortcut(.cancelAction)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 560, idealWidth: 1000, minHeight: 420, idealHeight: 760)
    }

    private var roundDescription: String {
        let shown = model.history.currentCycleAssetIDs.count
        var text = "\(shown) different photo\(shown == 1 ? "" : "s") shown this round; they won't be picked again until every eligible photo has been shown"
        if let started = model.history.currentCycleStartedAt {
            text += " (round started \(Self.shortDateFormatter.string(from: started)))"
        }
        return text
    }
}

private struct PhotoHistoryCard: View {
    let entry: PhotoHistoryEntry
    let outputDirectory: URL?
    @State private var thumbnail: NSImage?
    @State private var didFinishLoading = false
    @State private var isHovering = false
    @State private var showCopied = false

    private static let takenDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM/dd/yyyy"
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.black.opacity(0.85))
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(4)
                } else if !didFinishLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Text("Preview unavailable")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(height: 150)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.accentColor, lineWidth: isHovering ? 2 : 0)
            )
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

            Text(entry.fileName)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(entry.photoTakenDate.map { Self.takenDateFormatter.string(from: $0) } ?? "Date unknown")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(entry.photoLocationText ?? "Location unknown")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture(perform: copyFileName)
        .help("Click to copy \u{201C}\(entry.fileName)\u{201D}")
        .contextMenu {
            Button("Copy File Name", action: copyFileName)
            Button("Open in Photos") {
                if let url = entry.libraryUrl {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        .task(id: entry.id) {
            if let cgImage = await PhotoThumbnailLoader.thumbnail(for: entry, outputDirectory: outputDirectory, maxPixelSize: 500) {
                thumbnail = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            }
            didFinishLoading = true
        }
    }

    private func copyFileName() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(entry.fileName, forType: .string)
        withAnimation(.easeOut(duration: 0.15)) { showCopied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeIn(duration: 0.3)) { showCopied = false }
        }
    }
}

/// Thumbnails for history entries. Recent runs still have their exported copies on disk, which need
/// no permission; older ones (copies are pruned after a few runs) come from the Photos library.
enum PhotoThumbnailLoader {
    static func thumbnail(for entry: PhotoHistoryEntry, outputDirectory: URL?, maxPixelSize: CGFloat) async -> CGImage? {
        if let outputDirectory, let copy = exportedCopy(of: entry, in: outputDirectory) {
            let image = await Task.detached(priority: .userInitiated) {
                downsampledImage(at: copy, maxPixelSize: maxPixelSize)
            }.value
            if let image {
                return image
            }
        }
        return await libraryThumbnail(assetLocalIdentifier: entry.assetLocalIdentifier, maxPixelSize: maxPixelSize)
    }

    /// Exported copies are named `asset-<n>-<random UUID>-<original name>.<ext>`.
    private static func exportedCopy(of entry: PhotoHistoryEntry, in outputDirectory: URL) -> URL? {
        let directory = outputDirectory.appendingPathComponent("used-photos/\(entry.runStamp)", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return nil
        }
        return files.first { $0.hasSuffix("-\(entry.fileName)") }.map { directory.appendingPathComponent($0) }
    }

    private static func downsampledImage(at url: URL, maxPixelSize: CGFloat) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Only reads the library when access was already granted; never prompts (and never touches
    /// Photos from a process without permission, which macOS would terminate).
    private static func libraryThumbnail(assetLocalIdentifier: String, maxPixelSize: CGFloat) async -> CGImage? {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            return nil
        }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetLocalIdentifier], options: nil).firstObject else {
            return nil
        }

        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        options.isSynchronous = false

        let scale = maxPixelSize / CGFloat(max(asset.pixelWidth, asset.pixelHeight, 1))
        let targetSize = CGSize(
            width: max(1, CGFloat(asset.pixelWidth) * min(scale, 1)),
            height: max(1, CGFloat(asset.pixelHeight) * min(scale, 1))
        )

        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: targetSize,
                contentMode: .aspectFit,
                options: options
            ) { image, _ in
                continuation.resume(returning: image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            }
        }
    }
}

/// Hosts the photo history. `onClose` runs when the window closes.
final class PhotoHistoryWindowController: NSObject, NSWindowDelegate {
    private let model: PhotoHistoryModel
    private let onClose: () -> Void
    private var window: NSWindow?

    init(outputDirectory: URL?, onClose: @escaping () -> Void) {
        self.model = PhotoHistoryModel(outputDirectory: outputDirectory)
        self.onClose = onClose
    }

    func show() {
        let view = PhotoHistoryView(
            model: model,
            onClear: { [weak self] in self?.confirmClear() },
            onClose: { [weak self] in self?.window?.close() }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 760),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "BKSwitcher – Photo History"
        window.contentView = NSHostingView(rootView: view)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
    }

    /// Re-reads the history (e.g. after a new background was generated).
    func reload() {
        model.reload()
    }

    func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
        model.reload()
        window?.makeKeyAndOrderFront(nil)
    }

    private func confirmClear() {
        guard let window else {
            return
        }
        let alert = NSAlert()
        alert.messageText = "Clear photo history?"
        alert.informativeText = "This forgets every photo used so far, so any photo can be picked again. It can't be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Clear History")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else {
                return
            }
            do {
                try PhotoHistory.clear()
            } catch {
                NSAlert(error: error).runModal()
            }
            self?.model.reload()
        }
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
        window?.releaseContentAfterClose()
        window = nil
    }
}

/// Opens the photo history window as a standalone app (`bkswitcher --history`).
func runPhotoHistoryWindow(outputDirectory: URL?) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    app.mainMenu = makeStandardMainMenu(appName: "BKSwitcher Photo History")

    let controller = PhotoHistoryWindowController(outputDirectory: outputDirectory) {
        NSApp.terminate(nil)
    }
    controller.show()
    app.activate(ignoringOtherApps: true)
    app.run()
    withExtendedLifetime(controller) {}
    exit(0)
}
