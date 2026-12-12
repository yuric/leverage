import Foundation

/// Validation failures and fallbacks read aloud on the affected tile.
enum ThemeProblem: String, OwnerFacingCopy, LocalizedError {
    case folder = "Choose a local theme folder without links."
    case manifest = "Keep theme.json inside this folder without links."
    case preview = "Keep the preview inside this folder without links."
    case artwork = "Keep the artwork inside this folder without links."
    case font = "The font couldn’t load. Using system type."
    case size = "A theme file is empty or too large."
    case changed = "A theme file changed. Try again."
    case settings = "Check the settings in theme.json."
    case contrast = "Use six-digit colors with enough contrast for text and links."
    case version = "Needs a newer Leverage"
    case reserved = "This ID belongs to a built-in appearance."
    case duplicate = "Another local theme has the same ID."
    case invalidPreview = "Use a still PNG, JPEG or WebP preview of up to 2 megapixels."
    case invalidArtwork = "Use still PNG, JPEG or WebP artwork of up to 16 megapixels."
    case unavailable = "This theme is unavailable."
    case timeout = "This theme took too long to load."

    var text: String { rawValue }
    var errorDescription: String? { text }
}
