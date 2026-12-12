import Darwin
import Foundation

/// Pin the directory and open relative to it, including after discovery.
/// Never pass an unchecked URL to a decoder or let an alias resolve itself.
final class ThemeFolder {
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    private let descriptor: Int32

    static func folders(in root: URL) -> [URL] {
        guard let fd = openRoot(root) else { return [] }
        guard let directory = fdopendir(fd) else { close(fd); return [] }
        defer { closedir(directory) }
        var result: [URL] = []
        while let entry = readdir(directory) {
            let type = Int32(entry.pointee.d_type)
            guard type == DT_DIR || type == DT_LNK else { continue }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
            }
            if let name, !name.hasPrefix(".") {
                result.append(root.appendingPathComponent(name, isDirectory: true))
            }
        }
        return result
    }

    private static func openRoot(_ root: URL) -> Int32? {
        guard root.isFileURL else { return nil }
        let fd = open(root.path, directoryFlags)
        guard fd >= 0 else { return nil }
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    init(_ folder: URL) throws {
        let error = ThemeProblem.folder
        guard let parent = Self.openRoot(folder.deletingLastPathComponent()) else { throw error }
        defer { close(parent) }
        descriptor = openat(parent, folder.lastPathComponent, Self.directoryFlags)
        guard descriptor >= 0 else { throw error }
    }

    deinit { close(descriptor) }

    // With a single artwork, preview and font, the individual limits
    // plus the manifest cap every Phase 1 folder at less than 28 MiB.
    struct Asset {
        let limit: Int
        let invalid: ThemeProblem
        static let manifest = Asset(limit: 64 << 10, invalid: .manifest)
        static let preview = Asset(limit: 2 << 20, invalid: .preview)
        static let artwork = Asset(limit: 20 << 20, invalid: .artwork)
        static let font = Asset(limit: 5 << 20, invalid: .font)
    }

    func revision(_ path: String, _ asset: Asset) throws -> [Int64] {
        try withFile(path, asset) { _, info in
            [Int64(bitPattern: info.st_ino), info.st_size, Int64(info.st_ctimespec.tv_sec),
             Int64(info.st_ctimespec.tv_nsec)]
        }
    }

    func read(_ path: String, _ asset: Asset) throws -> Data {
        try withFile(path, asset) { fd, info in
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            guard let data = try? file.read(upToCount: Int(info.st_size) + 1),
                  data.count == info.st_size else { throw ThemeProblem.changed }
            return data
        }
    }

    private func withFile<T>(_ path: String, _ asset: Asset, _ body: (Int32, stat) throws -> T) throws -> T {
        guard !path.utf8.contains(0), !path.utf8.contains(UInt8(ascii: ":")),
              path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
              }) else { throw asset.invalid }
        let fd = openat(descriptor, path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw asset.invalid }
        defer { close(fd) }
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_flags & UInt32(SF_DATALESS) == 0,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw asset.invalid }
        // The high bit of the Finder flags marks a Finder alias.
        var finder = [UInt8](repeating: 0, count: 32)
        let size = fgetxattr(fd, "com.apple.FinderInfo", &finder, finder.count, 0, 0)
        guard (size == 32 && finder[8] & 0x80 == 0) || (size < 0 && errno == ENOATTR) else { throw asset.invalid }
        guard info.st_size > 0, info.st_size <= asset.limit else {
            throw ThemeProblem.size
        }
        return try body(fd, info)
    }
}
