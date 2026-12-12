import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ThemeLoader {
    private static let bundledIDs = ["deep-blue", "orbit", "watercolor"]

    static func discover(bundled: URL, local: URL) async -> [ThemeEntry] {
        await Task.detached(priority: .userInitiated) {
            let builtins = ThemeFolder.folders(in: bundled).map { inspect($0, local: false) }
                .sorted { rank($0) < rank($1) }
            let reserved = Set(["system", "light", "dark"] + bundledIDs + builtins.compactMap { $0.manifest?.id })
            let extras = ThemeFolder.folders(in: local).map { inspect($0, local: true) }
            let ids = extras.compactMap { $0.manifest?.id }
            let counts = Dictionary(grouping: ids, by: { $0 })
            return builtins + extras.map { entry in
                guard let id = entry.manifest?.id else { return entry }
                let reason: String
                if reserved.contains(id) {
                    reason = ThemeProblem.reserved.text
                } else if counts[id, default: []].count > 1 {
                    reason = ThemeProblem.duplicate.text
                } else { return entry }
                return ThemeEntry(folder: entry.folder, local: true, manifest: entry.manifest, problem: reason)
            }.sorted {
                let lhs = $0.manifest?.name ?? $0.folder.lastPathComponent
                let rhs = $1.manifest?.name ?? $1.folder.lastPathComponent
                let order = lhs.localizedStandardCompare(rhs)
                return order == .orderedSame ? $0.folder.path < $1.folder.path : order == .orderedAscending
            }
        }.value
    }

    private static func rank(_ entry: ThemeEntry) -> Int {
        bundledIDs.firstIndex(of: entry.manifest?.id ?? "") ?? bundledIDs.count
    }

    private static func inspect(_ url: URL, local: Bool) -> ThemeEntry {
        var manifest: ThemeManifest?
        do {
            let folder = try ThemeFolder(url)
            let theme = try readManifest(folder)
            manifest = theme
            var revision = try folder.revision(theme.artwork, .artwork)
            if let font = theme.font { revision += (try? folder.revision(font, .font)) ?? [] }
            return ThemeEntry(folder: url, local: local, manifest: theme, problem: nil, revision: revision)
        } catch {
            return ThemeEntry(folder: url, local: local, manifest: manifest, problem: error.localizedDescription)
        }
    }

    private static func readManifest(_ folder: ThemeFolder) throws -> ThemeManifest {
        struct Header: Decodable { let version: Int }
        let data = try folder.read("theme.json", .manifest)
        let decoder = JSONDecoder()
        if let header = try? decoder.decode(Header.self, from: data), header.version > 1 {
            throw ThemeProblem.version
        }
        guard let theme = try? decoder.decode(ThemeManifest.self, from: data), theme.version == 1,
              ["dark", "light"].contains(theme.base),
              [theme.id, theme.name, theme.preview, theme.artwork].allSatisfy({
                  !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }), (0...1).contains(theme.focusX), (0...1).contains(theme.focusY),
              (0.6...1).contains(theme.glass) else { throw ThemeProblem.settings }
        guard theme.readable(opacity: 1) else {
            throw ThemeProblem.contrast
        }
        return theme
    }

    static func preview(_ entry: ThemeEntry, queues: Queues = .shared) async throws -> CGImage {
        try await asset(entry, on: queues.previews) { folder, theme in
            try image(folder.read(theme.preview, .preview), preview: true)
        }
    }

    static func load(_ entry: ThemeEntry, queues: Queues = .shared) async throws -> LoadedTheme {
        try await asset(entry, on: queues.artwork) { folder, theme in
            let artwork = try image(folder.read(theme.artwork, .artwork), preview: false)
            let font = theme.font.flatMap { name -> CTFont? in
                // Keep the face private to this theme. Registering its name
                // globally could change unrelated text or shadow another font.
                guard let bytes = try? folder.read(name, .font),
                      let descriptors = CTFontManagerCreateFontDescriptorsFromData(bytes as CFData) as? [CTFontDescriptor],
                      descriptors.count == 1 else { return nil }
                return CTFontCreateWithFontDescriptor(descriptors[0], 0, nil)
            }
            let warning = theme.font != nil && font == nil ? ThemeProblem.font.text : nil
            return LoadedTheme(manifest: theme, image: artwork, font: font, warning: warning)
        }
    }

    private static func image(_ data: Data, preview: Bool) throws -> CGImage {
        let invalid: ThemeProblem = preview ? .invalidPreview : .invalidArtwork
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              [UTType.png, .jpeg, .webP].contains(where: { $0.identifier == type }),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw invalid }
        let limit = preview ? 2 : 16
        guard width <= limit * 1_000_000 / height else {
            throw invalid
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: preview ? 384 : max(width, height),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let result = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw invalid }
        return result
    }

    // Previews must never consume a selected theme’s time budget. Allow a
    // new selection to start even if a cancelled decoder is still running.
    struct Queues: Sendable {
        static let shared = Queues()
        let previews = OperationQueue()
        let artwork = OperationQueue()

        init() {
            for queue in [previews, artwork] {
                queue.maxConcurrentOperationCount = 2
                queue.qualityOfService = .userInitiated
            }
        }
    }

    // A synchronous decoder cannot be cancelled mid-call. Bound total
    // wait even when all workers are stuck, and drop late results.
    static func asset<T: Sendable>(
        _ entry: ThemeEntry, on queue: OperationQueue,
        _ read: @escaping @Sendable (ThemeFolder, ThemeManifest) throws -> T
    ) async throws -> T {
        guard entry.problem == nil, let theme = entry.manifest else {
            throw ThemeProblem.unavailable
        }
        let (stream, continuation) = AsyncThrowingStream<T, Error>.makeStream()
        let operation = BlockOperation {
            do {
                let folder = try ThemeFolder(entry.folder)
                guard try readManifest(folder) == theme else { throw ThemeProblem.changed }
                continuation.yield(try read(folder, theme))
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        continuation.onTermination = { _ in operation.cancel() }
        queue.addOperation(operation)
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            continuation.finish(throwing: ThemeProblem.timeout)
        }
        for try await value in stream { return value }
        throw CancellationError()
    }
}
