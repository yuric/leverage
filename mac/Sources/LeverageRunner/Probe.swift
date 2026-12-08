import Foundation
import LeverageKit

/// `LeverageRunner probe`: the answering check of the add flow (PV-3). It
/// runs the test prompt once with the provider's check arguments, in a new
/// empty folder of its own, and exits 0 when the tool answers the word
/// "ready", 1 otherwise (writing one sanitized `{"error":...}` JSON line to
/// standard output when available). It needs no seat token. The tool's output
/// is never logged (CL-29): only whether it answered, or how it failed.
enum Probe {
    private struct ErrorLine: Encodable {
        let error: String
    }

    static func run(
        environment: [String: String], log: Log, write: (String) -> Void = RunnerEnd.standardOutput
    ) async -> Int32 {
        let home = environment[EnvironmentKeys.home] ?? NSHomeDirectory()
        let configuration: RunConfiguration
        let driver: any ToolDriver
        do {
            configuration = try RunConfiguration(
                environment: environment, defaultTimeout: RunConfiguration.probeTimeoutSeconds)
            // The driver of the harness's runtime (ADR 0022).
            driver = try RunDrivers.driver(for: configuration)
        } catch {
            log.error("probe: \(error)")
            emitError("\(error)", removing: [home], write: write)
            return 1
        }
        let provider = configuration.provider.rawValue
        let translation = HarnessTranslations.translation(for: configuration.harness, provider: configuration.provider)
        let base = configuration.parentEnvironment[EnvironmentKeys.tmpdir].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        let folder = base.appendingPathComponent("leverage-probe-\(UUID().uuidString.lowercased())", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            log.error("probe: no folder to run the check in")
            emitError("no folder to run the check in", removing: [home], write: write)
            return 1
        }
        defer { try? FileManager.default.removeItem(at: folder) }

        let sensitivePaths = [
            folder.path, configuration.tool?.accountFolder, configuration.supportFolder, configuration.home,
        ]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }

        do {
            switch try await driver.execute(ToolRunRequest(prompt: Prompts.ready, folder: folder, purpose: .check)) {
            case .answered(let answer):
                guard AnswerParser.isReady(answer.text) else {
                    log.warning("probe: \(provider) answered something other than the word asked for")
                    emitError(
                        answer.text, fallback: "the tool answered something other than ready",
                        removing: sensitivePaths, write: write)
                    return 1
                }
                log.info("probe: \(provider) answered")
                return 0
            case .failed(let failure, let evidence):
                log.warning("probe: \(provider): \(failure)")
                let detail = failureDetail(failure: failure, evidence: evidence, translation: translation)
                emitError(detail, fallback: failure.description, removing: sensitivePaths, write: write)
                return 1
            }
        } catch {
            log.warning("probe: stopped")
            emitError("stopped", removing: sensitivePaths, write: write)
            return 1
        }
    }

    private static func failureDetail(
        failure: ToolFailure, evidence: RunEvidence?, translation: any HarnessTranslation
    ) -> String {
        if case .process(let record)? = evidence, let extracted = translation.failureDetail(record) {
            return extracted
        }
        return failure.description
    }

    private static func emitError(
        _ raw: String, fallback: String? = nil, removing secrets: [String], write: (String) -> Void
    ) {
        let detail = Redaction.sanitizeErrorDetail(raw, removing: secrets)
            ?? fallback.flatMap { Redaction.sanitizeErrorDetail($0, removing: secrets) }
        guard let detail,
              let data = try? JSONEncoder().encode(ErrorLine(error: detail)),
              let line = String(data: data, encoding: .utf8)
        else { return }
        write(line + "\n")
    }
}
