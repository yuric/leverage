import Foundation

/// The hash of the path-ordered archive the helper records for FR-173.
package struct SnapshotArchive {
    package static let maximumEntries = 100_000
    package static let maximumBytes: Int64 = 1 << 30

    package enum Entry {
        case directory
        case file(executable: Bool, digest: String)
        case link(target: String)
    }

    private var hash = SHA256Hasher()

    package init() { hash.update("leverage-snapshot-v1\0") }

    package mutating func append(path: String, entry: Entry) {
        let fields: [String]
        switch entry {
        case .directory: fields = ["D", path]
        case .file(let executable, let digest): fields = ["F", path, executable ? "x" : "-", digest]
        case .link(let target): fields = ["L", path, target]
        }
        for field in fields {
            hash.update(field)
            hash.update(Data([0]))
        }
    }

    package var digest: String { hash.finalizeHex() }
}
