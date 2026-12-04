import Foundation

/// Decode the untrusted, fixed-size block device only after the VM stops.
/// The guest supplies no paths, links, permissions or other filesystem metadata.
enum WorkerExport {
    static let diskBytes: UInt64 = 2 << 30
    enum Failure: Error { case invalid }

    static func unpack(_ disk: FileHandle, to directory: URL, checkRunning: () throws -> Void = {}) throws {
        func bytes(_ count: Int) throws -> Data {
            guard let data = try disk.read(upToCount: count), data.count == count else { throw Failure.invalid }
            return data
        }
        func integer(_ width: Int) throws -> UInt64 {
            try bytes(width).reduce(0) { ($0 << 8) | UInt64($1) }
        }

        guard try bytes(8) == Data("LVOCI001".utf8) else { throw Failure.invalid }
        let count = try integer(4)
        guard (4...1024).contains(count) else { throw Failure.invalid }
        let layout = directory.appendingPathComponent("export")
        let blobs = layout.appendingPathComponent("blobs/sha256")
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        var seen = Set<String>()
        let smallFiles: Set = ["index.json", "oci-layout", "metadata.json"]
        for _ in 0..<count {
            let field = try bytes(64)
            let nameBytes = field.prefix { $0 != 0 }
            guard field.dropFirst(nameBytes.count).allSatisfy({ $0 == 0 }),
                  let name = String(data: nameBytes, encoding: .ascii),
                  seen.insert(name).inserted else { throw Failure.invalid }
            let length = try integer(8)
            let offset = try disk.offset()
            guard offset <= diskBytes, length <= diskBytes - offset else { throw Failure.invalid }
            let parent: URL
            if smallFiles.contains(name) {
                guard length <= 1 << 20 else { throw Failure.invalid }
                parent = name == "metadata.json" ? directory : layout
            } else {
                guard nameBytes.count == 64, nameBytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                else { throw Failure.invalid }
                parent = blobs
            }
            let file = parent.appendingPathComponent(name)
            let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw Failure.invalid }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var remaining = length
            while remaining > 0 {
                try checkRunning()
                let chunk = try bytes(Int(min(remaining, 1 << 20)))
                try output.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }
            try output.close()
        }
        guard smallFiles.isSubset(of: seen), try bytes(8) == Data("LVOCIDON".utf8) else { throw Failure.invalid }
    }
}
