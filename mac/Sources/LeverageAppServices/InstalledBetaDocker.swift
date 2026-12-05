#if LEVERAGE_NATIVE_CANDIDATE && os(macOS)
import CryptoKit
import Foundation

/// Only the original beta uses Docker, and only while it is exported. The
/// native runtime and every later reopen use the bundled PostgreSQL.
struct InstalledBetaDocker: BetaImportBackend {
    static let engineDown = "Docker Desktop is not running or not answering. Open Docker Desktop, wait until it says it is running, then choose Try again. The beta workspace was not changed."

    private struct CLI {
        let docker: URL
        let environment: [String: String]
        var host: [String] = []

        /// `step` names the operation in the message and the app's log.
        /// Docker's own output is never shown: Compose diagnostics can
        /// interpolate the beta's passwords.
        func run(_ args: [String], step: String, to file: URL? = nil, timeout: Double = 60, hint: String? = nil) throws -> String {
            let (code, output) = try result(args, step: step, to: file, timeout: timeout)
            guard code == 0 else {
                throw ImportFailure("Docker could not \(step) (exit \(code)). " + (hint ?? "Check Docker Desktop, then choose Try again."))
            }
            return output
        }

        /// Ends the child when the import is cancelled (the owner quits) or
        /// takes longer than `timeout`.
        func result(_ args: [String], step: String, to file: URL? = nil, timeout: Double = 60) throws -> (Int32, String) {
            let process = Process()
            process.executableURL = docker
            process.arguments = host + args
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let pipe = Pipe()
            let output = try file.map { try FileHandle(forWritingTo: $0) }
            defer { try? output?.close() }
            if let output { process.standardOutput = output } else { process.standardOutput = pipe }
            try Task.checkCancellation()
            try process.run()
            let collected = Collected()
            let reading = DispatchGroup()
            if output == nil {
                DispatchQueue.global().async(group: reading) { collected.set(pipe.fileHandleForReading.readDataToEndOfFile()) }
            }
            let deadline = Date().addingTimeInterval(timeout)
            var timedOut = false
            while process.isRunning {
                if Task.isCancelled || Date() >= deadline {
                    timedOut = !Task.isCancelled
                    process.terminate()
                    break
                }
                usleep(20_000)
            }
            process.waitUntilExit()
            reading.wait()
            try Task.checkCancellation()
            if timedOut { throw ImportFailure("Docker did not finish in time while it tried to \(step). Check Docker Desktop, then choose Try again.") }
            return (process.terminationStatus, String(decoding: collected.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Data()
        var data: Data { lock.withLock { value } }
        func set(_ data: Data) { lock.withLock { value = data } }
    }

    let project: String
    let identity: ImportIdentity
    private let cli: CLI
    private let server: URL
    private var compose: [String] { ["compose", "--project-directory", server.path, "-f", server.appendingPathComponent("compose.yaml").path, "-p", project] }

    init(source: URL, project suppliedProject: String?, docker: URL?, home: URL) throws {
        guard let docker else { throw ImportFailure("Docker Desktop is needed once, to export the beta workspace. Open Docker Desktop, then choose Try again.") }
        var cli = CLI(docker: docker, environment: DockerLocator.environment(docker: docker, home: home))
        // The engine answers first; any later failure is a failed step.
        let context: String, endpoint: String, engine: String
        do {
            context = try cli.run(["context", "show"], step: "read its context")
            endpoint = try cli.run(["context", "inspect", context, "--format", "{{.Endpoints.docker.Host}}"], step: "read its context")
            guard endpoint.hasPrefix("unix:///") else { throw ImportFailure("Select the local Docker engine that holds this beta workspace.") }
            cli.host = ["--host", endpoint]
            engine = try cli.run(["info", "--format", "{{.ID}}"], step: "reach its engine", timeout: 20)
        } catch let failure as ImportFailure where failure.errorDescription?.hasPrefix("Docker") == true {
            throw ImportFailure(Self.engineDown)
        }
        self.cli = cli
        self.server = try InstalledBetaImport.physical(source.appendingPathComponent("server"))
        if let suppliedProject {
            project = suppliedProject
        } else {
            // Compose may record the folder through a link; compare physical paths.
            let rows = try cli.run(["ps", "-a", "--filter", "label=com.docker.compose.project",
                                    "--format", "{{.Label \"com.docker.compose.project\"}}\t{{.Label \"com.docker.compose.project.working_dir\"}}"],
                                   step: "list the beta's containers").split(separator: "\n")
            let folder = server.path
            let names = Set(rows.compactMap { row -> String? in
                let fields = row.components(separatedBy: "\t")
                guard fields.count == 2, let path = try? InstalledBetaImport.physical(URL(fileURLWithPath: fields[1])).path,
                      path == folder else { return nil }
                return fields[0]
            })
            guard names.count == 1, let name = names.first else {
                throw ImportFailure("Open the selected beta once to start its workspace, quit it, then try again.")
            }
            project = name
        }
        guard project.range(of: "^[a-z0-9][a-z0-9_-]*$", options: .regularExpression) != nil else {
            throw ImportFailure("The original Compose project could not be identified.")
        }
        let volume = project + "_db-data"
        let facts = try cli.run(["volume", "inspect", "--format", "{{.Name}}\t{{.CreatedAt}}\t{{json .Labels}}", volume],
                                step: "find the beta's database volume").components(separatedBy: "\t")
        guard facts.count == 3, !engine.isEmpty, facts[0] == volume, !facts[1].isEmpty,
              let labels = try Self.json(facts[2]) as? [String: String],
              labels["com.docker.compose.project"] == project,
              labels["com.docker.compose.volume"] == "db-data" else { throw ImportFailure("The original beta volume could not be verified.") }
        identity = ImportIdentity(engine: engine, volume: volume, created: facts[1])
    }

    private static func json(_ text: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
    }

    private func containers() throws -> [String: String] {
        let step = "inspect the beta's containers"
        let ids = try cli.run(["ps", "-aq", "--no-trunc", "--filter", "label=com.docker.compose.project=" + project], step: step)
            .split(separator: "\n").map(String.init)
        var services: [String: String] = [:]
        if !ids.isEmpty {
            let list = try cli.run(["inspect", "--format", "{{.Id}}\t{{json .Config.Labels}}\t{{json .Mounts}}"] + ids, step: step)
            for row in list.components(separatedBy: "\n") {
                let fields = row.components(separatedBy: "\t")
                guard fields.count == 3, let labels = try Self.json(fields[1]) as? [String: String],
                      let working = labels["com.docker.compose.project.working_dir"],
                      let config = labels["com.docker.compose.project.config_files"],
                      try InstalledBetaImport.physical(URL(fileURLWithPath: working)).path == server.path,
                      try InstalledBetaImport.physical(URL(fileURLWithPath: config)).path == server.appendingPathComponent("compose.yaml").path,
                      let service = labels["com.docker.compose.service"], ["api", "sweep", "backup", "db"].contains(service),
                      services[service] == nil, labels["com.docker.compose.oneoff"]?.lowercased() == "false" else {
                    throw ImportFailure("Another container is using this Compose project.")
                }
                if service == "db" {
                    let mounts = try Self.json(fields[2]) as? [[String: Any]]
                    guard mounts?.contains(where: { $0["Name"] as? String == identity.volume && $0["Destination"] as? String == "/var/lib/postgresql/data" }) == true else {
                        throw ImportFailure("The beta database is using another volume.")
                    }
                }
                services[service] = fields[0]
            }
        }
        let holders = try cli.run(["ps", "-aq", "--no-trunc", "--filter", "volume=" + identity.volume], step: step)
            .split(separator: "\n").map(String.init)
        guard Set(holders) == Set([services["db"]].compactMap { $0 }) else {
            throw ImportFailure("Another container is using the original beta volume.")
        }
        if let db = services["db"] {
            let fields = try cli.run(["container", "inspect", "--format", "{{json .HostConfig.PortBindings}}\t{{json .NetworkSettings.Networks}}", db],
                                     step: step).components(separatedBy: "\t")
            let network = project + "_default"
            guard fields.count == 2, let networks = try Self.json(fields[1]) as? [String: Any],
                  Set(networks.keys) == [network] else { throw ImportFailure("The beta database has another network.") }
            let ports = try Self.json(fields[0])
            guard ports is NSNull || (ports as? [String: Any])?.isEmpty == true else { throw ImportFailure("The beta database publishes a port.") }
            let connected = try Self.json(cli.run(["network", "inspect", "--format", "{{json .Containers}}", network], step: step))
            guard connected is NSNull || (connected as? [String: Any]).map({ Set($0.keys).isSubset(of: Set(services.values)) }) == true else {
                throw ImportFailure("Another client is connected to the beta database.")
            }
        }
        return services
    }

    private func sql(_ query: String, db: String) throws -> String {
        try cli.run(["exec", db, "sh", "-ec", #"exec psql -XAt -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d leverage_production -c "$1""#, "cutover", query],
                    step: "read the beta's database", hint: "Make sure the beta's database container is running in Docker Desktop, then choose Try again.")
    }

    private func marks(_ db: String) throws -> [ImportWatermark] {
        let rows = try sql("""
            SELECT coalesce(json_agg(row_to_json(w) ORDER BY w.id), '[]') FROM
            (SELECT workspaces.id, count(events.seq) AS count, coalesce(max(events.seq), 0) AS last
            FROM workspaces LEFT JOIN events ON events.workspace_id = workspaces.id GROUP BY workspaces.id) w
            """, db: db)
        let result = try JSONDecoder().decode([ImportWatermark].self, from: Data(rows.utf8))
        guard !result.isEmpty else { throw ImportFailure("The selected beta has no populated workspace.") }
        return result
    }

    /// An approved image, or one being deployed, exists only in the beta's
    /// Docker engine, which the native workspace never reads. Earlier steps
    /// (a contract, a build to come) move with their review snapshots.
    private func refuseDeploysHeldInDocker(_ db: String) throws {
        let held = try sql("SELECT count(*) FROM actions WHERE kind='deploy' AND state IN ('requested','approved','started')", db: db)
        guard held == "0" else {
            throw ImportFailure("A live app in the beta is waiting for approval or deploying. Finish or cancel it in the beta, quit the beta, then try again.")
        }
    }

    func preflight(schema: String) throws {
        guard let db = try containers()["db"] else { throw ImportFailure("Open the installed beta once, quit it, then try again.") }
        _ = try cli.run(["compose", "version"], step: "run Docker Compose")
        let images = try cli.run(compose + ["config", "--images"], step: "read the beta's Compose file").split(separator: "\n").map(String.init)
        guard !images.isEmpty else { throw ImportFailure("The beta's Compose images are unavailable.") }
        _ = try cli.run(["image", "inspect", "--format", "{{.Id}}"] + images, step: "find the beta's server images",
                        hint: "Open the beta app once so that it loads its images, quit it, then choose Try again.")
        _ = try marks(db)
        // Checked again once the writers stop; this one spares a needless stop.
        try refuseDeploysHeldInDocker(db)
        let applied = try sql("SELECT version FROM schema_migrations ORDER BY version", db: db) + "\n"
        let hash = SHA256.hash(data: Data(applied.utf8)).map { String(format: "%02x", $0) }.joined()
        guard hash == schema else { throw ImportFailure("Upgrade the installed beta to the matching schema, quit it, then try again.") }
    }

    private func remove(_ ids: [String], grace: Int) throws {
        if ids.isEmpty { return }
        _ = try cli.run(["stop", "--time", String(grace)] + ids, step: "stop the beta's services", timeout: Double(grace * ids.count + 30))
        _ = try cli.run(["rm"] + ids, step: "remove the beta's stopped services")
    }

    func freeze(to archive: URL) throws -> [ImportWatermark] {
        var services = try containers()
        guard let db = services.removeValue(forKey: "db") else { throw ImportFailure("The original database stopped.") }
        try remove(Array(services.values), grace: 30)
        guard try containers() == ["db": db] else { throw ImportFailure("Another beta writer appeared.") }
        try refuseDeploysHeldInDocker(db)
        let before = try marks(db)
        _ = try cli.run(compose + ["run", "--rm", "-T", "--no-deps", "--pull", "never", "backup", "bin/rails", "leverage:verify_log"],
                        step: "check the beta's log (replay and audit)", timeout: 3600,
                        hint: "The beta's log did not pass its replay and audit check, so it was not moved. Reopen the beta to inspect it.")
        _ = try cli.run(["exec", db, "sh", "-ec", #"exec pg_dump --format=custom --no-owner --no-privileges -U "$POSTGRES_USER" leverage_production"#],
                        step: "export the beta's database", to: archive, timeout: 3600,
                        hint: "Check that this Mac has free disk space for a copy of the workspace, then choose Try again.")
        guard try containers() == ["db": db], try marks(db) == before,
              (try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 else {
            throw ImportFailure("The beta database changed while exporting.")
        }
        return before
    }

    func stageHostFiles(_ selection: InstalledBetaImport, generation: String, expected: [ImportWatermark]) throws {
        guard let db = try containers()["db"], try containers() == ["db": db], try marks(db) == expected else {
            throw ImportFailure("The beta workspace changed before its Mac files could be copied.")
        }
        let logins = try sql("SELECT coalesce(json_agg(row_to_json(c)), '[]') FROM (SELECT id, workspace_id FROM credentials WHERE kind='login' ORDER BY id) c", db: db)
        // The current round's review snapshot of each task with a deploy not yet built.
        let snapshots = try sql("""
            SELECT coalesce(json_agg(row_to_json(p)), '[]') FROM
              (SELECT DISTINCT r.task_id, r.snapshot_hash FROM reviews r
               JOIN tasks t ON t.id=r.task_id AND t.workspace_id=r.workspace_id AND t.round=r.round
               WHERE r.snapshot_hash IS NOT NULL AND EXISTS (
                 SELECT 1 FROM actions a WHERE a.task_id=t.id AND a.kind='deploy' AND a.state IN ('contracted','awaiting_build'))
               ORDER BY r.task_id) p
            """, db: db)
        try InstalledBetaHostFiles(selection, generation: generation)
            .stage(logins: JSONDecoder().decode([BetaLogin].self, from: Data(logins.utf8)),
                   snapshots: JSONDecoder().decode([BetaSnapshot].self, from: Data(snapshots.utf8)))
        guard try containers() == ["db": db], try marks(db) == expected else { throw ImportFailure("The beta changed during the Mac files export.") }
    }

    func retire(expected: [ImportWatermark]) throws {
        let services = try containers()
        guard Set(services.keys).isSubset(of: ["db"]) else { throw ImportFailure("Another beta writer appeared behind the fence.") }
        if let db = services["db"], try cli.run(["inspect", "--format", "{{.State.Running}}", db], step: "inspect the beta's database") == "true" {
            guard try marks(db) == expected else { throw ImportFailure("The parked beta database changed.") }
        }
        try remove(Array(services.values), grace: 120)
    }

    func checkRetired() throws {
        guard try containers().isEmpty else { throw ImportFailure("The retired beta is still running.") }
    }
}
#endif
