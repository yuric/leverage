#if LEVERAGE_MANAGED_IMAGE_REHEARSAL || LEVERAGE_PUBLIC_RELEASE
import Foundation
import LeverageKit

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The one linux/arm64 image exported by BuildKit, without attestations.
/// Copy only verified files to the directory handed to the registry client.
enum HostedOCILayout {
    typealias Folder = WorkSnapshot.OpenFolder

    enum Failure: Error { case invalid }

    private static let media = "application/vnd.oci.image."
    private static let manifestType = media + "manifest.v1+json"
    private static let layerTypes = Set(["", "+gzip", "+zstd"].map { media + "layer.v1.tar" + $0 })
    private static let metadataLimit: Int64 = 1 << 20
    private static let maximumImageSize: Int64 = 10 << 30

    private struct Descriptor: Codable {
        let mediaType: String
        let digest: String
        let size: Int64
        let urls: [String]?
        let data: String?
    }

    private struct Index: Codable {
        let schemaVersion: Int
        let mediaType: String
        let manifests: [Descriptor]
    }

    private struct Manifest: Decodable {
        let schemaVersion: Int
        let mediaType: String
        let config: Descriptor
        let layers: [Descriptor]
    }

    private struct Platform: Decodable {
        let os: String
        let architecture: String
    }

    static func buildDigest(in folder: Folder) throws -> String {
        let data = try copy("metadata.json", from: folder, collect: true)
        let metadata = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let value = metadata?["containerimage.digest"] as? String,
              value.hasPrefix("sha256:"), let digest = DockerTool.bareDigest(value) else { throw Failure.invalid }
        return digest
    }

    /// With no destination, check a copy already retained under this digest.
    static func verify(_ source: Folder, digest: String, copyingTo destination: Folder? = nil) throws {
        let marker = try copy("oci-layout", from: source, to: destination, collect: true)
        let version = try JSONDecoder().decode([String: String].self, from: marker)
        let indexData = try copy("index.json", from: source, collect: true)
        let index = try JSONDecoder().decode(Index.self, from: indexData)
        guard version["imageLayoutVersion"] == "1.0.0", index.schemaVersion == 2,
              index.mediaType == media + "index.v1+json", index.manifests.count == 1,
              let entry = index.manifests.first, entry.mediaType == manifestType,
              entry.digest == "sha256:" + digest, let blobs = source.child("blobs")?.child("sha256")
        else { throw Failure.invalid }

        // A fresh index points crane at exactly this manifest, independent
        // of how it decodes the builder's original index.
        if let destination {
            let encoder = JSONEncoder()
            try write(encoder.encode(index), as: "index.json", in: destination)
        }
        let verifiedBlobs = destination?.makeFolder("blobs")?.makeFolder("sha256")
        guard destination == nil || verifiedBlobs != nil else { throw Failure.invalid }
        let manifestData = try blob(entry, in: blobs, to: verifiedBlobs, collect: true)
        let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
        guard manifest.schemaVersion == 2, manifest.mediaType == manifestType,
              manifest.config.mediaType == media + "config.v1+json",
              manifest.layers.count <= 128 else { throw Failure.invalid }
        let configData = try blob(manifest.config, in: blobs, to: verifiedBlobs, collect: true)
        let platform = try JSONDecoder().decode(Platform.self, from: configData)
        guard platform.os == "linux", platform.architecture == "arm64" else { throw Failure.invalid }

        var remainingBytes = maximumImageSize
        var written: [String: Int64] = [:]
        for layer in manifest.layers {
            guard layerTypes.contains(layer.mediaType), layer.size >= 0,
                  layer.size <= remainingBytes else { throw Failure.invalid }
            remainingBytes -= layer.size
            if let oldSize = written[layer.digest] {
                // A manifest can refer to the same content more than once.
                // The first reference already checked the bytes and type.
                guard oldSize == layer.size, layer.urls == nil, layer.data == nil else { throw Failure.invalid }
                continue
            }
            _ = try blob(layer, in: blobs, to: verifiedBlobs)
            written[layer.digest] = layer.size
        }
    }

    private static func blob(_ descriptor: Descriptor, in source: Folder, to destination: Folder?,
                             collect: Bool = false) throws -> Data {
        guard descriptor.digest.hasPrefix("sha256:"), let digest = DockerTool.bareDigest(descriptor.digest),
              descriptor.urls == nil, descriptor.data == nil else { throw Failure.invalid }
        return try copy(digest, from: source, to: destination, collect: collect, digest: digest, size: descriptor.size)
    }

    static func write(_ data: Data, as name: String, in folder: Folder) throws {
        let file = try writer(name, in: folder)
        try file.write(contentsOf: data)
        try file.close()
    }

    private static func writer(_ name: String, in folder: Folder) throws -> FileHandle {
        let output = openat(folder.descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Failure.invalid }
        return FileHandle(fileDescriptor: output, closeOnDealloc: true)
    }

    private static func copy(
        _ name: String, from source: Folder, to destination: Folder? = nil, collect: Bool,
        digest: String? = nil, size: Int64? = nil
    ) throws -> Data {
        let (input, info) = try WorkSnapshot.openFile(name, in: source)
        let reader = FileHandle(fileDescriptor: input, closeOnDealloc: true)
        let length = Int64(info.st_size)
        guard length >= 0, length <= (collect ? metadataLimit : maximumImageSize),
              size == nil || length == size else { throw Failure.invalid }

        let output = try destination.map { try writer(name, in: $0) }
        var data = Data()
        var hash = SHA256Hasher()
        var remaining = length
        while remaining > 0 {
            try Task.checkCancellation()
            guard let chunk = try reader.read(upToCount: Int(min(remaining, 1 << 20))), !chunk.isEmpty else {
                throw Failure.invalid
            }
            hash.update(chunk)
            try output?.write(contentsOf: chunk)
            if collect { data.append(chunk) }
            remaining -= Int64(chunk.count)
        }
        guard try reader.read(upToCount: 1)?.isEmpty != false,
              digest == nil || hash.finalizeHex() == digest else { throw Failure.invalid }
        try output?.close()
        return data
    }
}
#endif
