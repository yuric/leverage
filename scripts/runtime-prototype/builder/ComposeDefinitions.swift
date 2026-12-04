import Foundation
import LeverageKit

@main struct ComposeDefinitions {
    static func main() throws {
        let manifest = try AppManifest.read(snapshot: URL(fileURLWithPath: CommandLine.arguments[1]))
        let output = URL(fileURLWithPath: CommandLine.arguments[2])
        try Data(AppManifest.dockerfile(for: manifest).utf8).write(to: output.appendingPathComponent("Dockerfile"))
        try Data(AppManifest.dockerignore(for: manifest).utf8).write(to: output.appendingPathComponent("Dockerfile.dockerignore"))
    }
}
