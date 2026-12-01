import Foundation

/// Whether a program runs from inside an app bundle (TK-2). A bundled
/// program refuses the loopback override of `ProviderHTTP`, and a bundled
/// helper keeps tokens in the Keychain.
public enum BundledProgram {
    /// Matches the bundle's executable directory, including a program
    /// launched through a symlink.
    public static func isBundled(executableURL: URL) -> Bool {
        guard executableURL.isFileURL else { return false }
        return [executableURL.standardizedFileURL, executableURL.resolvingSymlinksInPath()].contains { url in
            let executableDirectory = url.deletingLastPathComponent()
            let contents = executableDirectory.deletingLastPathComponent()
            let bundle = contents.deletingLastPathComponent()
            return executableDirectory.lastPathComponent.lowercased() == "macos"
                && contents.lastPathComponent.lowercased() == "contents"
                && bundle.pathExtension.lowercased() == "app"
        }
    }
}
