import CoreGraphics
@preconcurrency import CoreText
import Foundation
#if canImport(LeverageAppServices)
import LeverageAppServices
#endif

/// Version 1 is presentation data only. Only installed capabilities can supply behavior.
struct ThemeManifest: Decodable, Equatable, Sendable {
    let version: Int
    let id, name, base, preview, artwork: String
    let focusX, focusY, glass: Double
    let surface, text, secondary, accent: String
    let font: String?
    let serif: Bool?
    var capabilities: ThemeLinks?
}

/// A folder remains identifiable even if its manifest is missing or duplicates another ID.
struct ThemeEntry: Identifiable, Sendable {
    let folder: URL
    let local: Bool
    let manifest: ThemeManifest?
    let problem: String?
    var revision: [Int64]?
    var id: URL { folder }

    static var bundledRoot: URL {
        // build_app.sh installs the folders directly in the signed app. Source
        // builds and SwiftPM tests use the package's copy instead.
        if Bundle.main.bundleURL.pathExtension == "app", let resources = Bundle.main.resourceURL {
            return resources.appendingPathComponent("Themes", isDirectory: true)
        }
        return Bundle.module.bundleURL.appendingPathComponent("Themes", isDirectory: true)
    }

    static var localRoot: URL {
        #if canImport(LeverageAppServices)
        SupportFolder().url.appendingPathComponent("Themes", isDirectory: true)
        #else
        // The app-only test lane has no live workspace.
        FileManager.default.temporaryDirectory.appendingPathComponent("LeverageAppTests-Themes", isDirectory: true)
        #endif
    }
}

struct LoadedTheme: Sendable {
    let manifest: ThemeManifest
    let image: CGImage
    let font: CTFont?
    let warning: String?
}
