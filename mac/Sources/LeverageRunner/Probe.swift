import Foundation
import LeverageKit

/// `LeverageRunner probe`: the answering check of the add flow (PV-3). It
/// runs the test prompt once with the provider's check arguments, in a new
/// empty folder of its own, and exits 0 when the tool answers the word
/// "ready", 1 otherwise. It needs no seat token. The tool's output is never
/// logged: only whether it answered, or how it failed.
enum Probe {
    static func run(environment: [String: String], log: Log) async -> Int32 {
        let configuration: RunConfiguration
        let driver: any ToolDriver
        do {
            configuration = try RunConfiguration(
                environment: environment, defaultTimeout: RunConfiguration.probeTimeoutSeconds)
            // The driver of the harness's runtime (ADR 0022).
            driver = try RunDrivers.driver(for: configuration)
        } catch {
            log.error("probe: \(error)")
            return 1
        }
        let provider = configuration.provider.rawValue
        let base = configuration.parentEnvironment[EnvironmentKeys.tmpdir].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        let folder = base.appendingPathComponent("leverage-probe-\(UUID().uuidString.lowercased())", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            log.error("probe: no folder to run the check in")
            return 1
        }
        defer { try? FileManager.default.removeItem(at: folder) }

        do {
            let answer = try await driver.run(prompt: Prompts.ready, in: folder, purpose: .check)
            guard AnswerParser.isReady(answer.text) else {
                log.warning("probe: \(provider) answered something other than the word asked for")
                return 1
            }
            log.info("probe: \(provider) answered")
            return 0
        } catch let failure as ToolFailure {
            log.warning("probe: \(provider): \(failure)")
            return 1
        } catch {
            log.warning("probe: stopped")
            return 1
        }
    }
}
