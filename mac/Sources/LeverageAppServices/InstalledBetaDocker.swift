#if LEVERAGE_NATIVE_CANDIDATE && os(macOS)
import CryptoKit
import Foundation

/// Only the original beta uses Docker, and only while it is exported. The
/// native runtime and every later reopen use the bundled PostgreSQL.
struct InstalledBetaDocker: BetaImportBackend {
    private struct CLI {
        let docker: URL
        let environment: [String: String]
        var host: [String] = []

        func run(_ args: [String], to file: URL? = nil, timeout: Double = 60) throws -> String {
            let (code, output) = try result(args, to: file, timeout: timeout)
            guard code == 0 else { throw ImportFailure("Docker could not finish the beta workspace operation. Open Docker Desktop, then try again.") }
            return output
        }

        func result(_ args: [String], to file: URL? = nil, timeout: Double = 60) throws -> (Int32, String) {
            let process = Process()
            process.executableURL = docker
            process.arguments = host + args
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice // Compose diagnostics can interpolate secrets.
            let pipe = Pipe()
            let output = try file.map { try FileHandle(forWritingTo: $0) }
            defer { try? output?.close() }
            if let output { process.standardOutput = output } else { process.standardOutput = pipe }
            try process.run()
            let stop = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
            defer { stop.cancel() }
            let data = output == nil ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    let project: String
    let identity: ImportIdentity
    private let cli: CLI
    private let server: URL
    private var compose: [String] { ["compose", "--project-directory", server.path, "-f", server.appendingPathComponent("compose.yaml").path, "-p", project] }

    init(source: URL, project suppliedProject: String?, docker: URL?, home: URL) throws {
        guard let docker else { throw ImportFailure("Open Docker Desktop to export the installed beta workspace, then try again.") }
        var cli = CLI(docker: docker, environment: DockerLocator.environment(docker: docker, home: home))
        let context = try cli.run(["context", "show"])
        let endpoint = try cli.run(["context", "inspect", context, "--format", "{{.Endpoints.docker.Host}}"])
        guard endpoint.hasPrefix("unix:///") else { throw ImportFailure("Select the local Docker engine that holds this beta workspace.") }
        cli.host = ["--host", endpoint]
        self.cli = cli
        self.server = try InstalledBetaImport.physical(source.appendingPathComponent("server"))
        let engine = try cli.run(["info", "--format", "{{.ID}}"])
        if let suppliedProject {
            project = suppliedProject
        } else {
            let projects = try cli.run(["ps", "-a", "--filter", "label=com.docker.compose.project.working_dir=" + server.path,
                                        "--format", "{{.Label \"com.docker.compose.project\"}}"]).split(separator: "\n")
            let names = Set(projects)
            guard names.count == 1, let name = names.first else {
                throw ImportFailure("Open the selected beta once to start its workspace, quit it, then try again.")
            }
            project = String(name)
        }
        guard project.range(of: "^[a-z0-9][a-z0-9_-]*$", options: .regularExpression) != nil else {
            throw ImportFailure("The original Compose project could not be identified.")
        }
        let volume = project + "_db-data"
        let facts = try cli.run(["volume", "inspect", "--format",
                                 "{{.Name}}\t{{.CreatedAt}}\t{{json .Labels}}", volume]).components(separatedBy: "\t")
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
        let ids = try cli.run(["ps", "-aq", "--no-trunc", "--filter", "label=com.docker.compose.project=" + project]).split(separator: "\n").map(String.init)
        var services: [String: String] = [:]
        if !ids.isEmpty {
            let list = try cli.run(["inspect", "--format", "{{.Id}}\t{{json .Config.Labels}}\t{{json .Mounts}}"] + ids)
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
        let holders = try cli.run(["ps", "-aq", "--no-trunc", "--filter", "volume=" + identity.volume]).split(separator: "\n").map(String.init)
        guard Set(holders) == Set([services["db"]].compactMap { $0 }) else {
            throw ImportFailure("Another container is using the original beta volume.")
        }
        if let db = services["db"] {
            let fields = try cli.run(["container", "inspect", "--format", "{{json .HostConfig.PortBindings}}\t{{json .NetworkSettings.Networks}}", db]).components(separatedBy: "\t")
            let network = project + "_default"
            guard fields.count == 2, let networks = try Self.json(fields[1]) as? [String: Any],
                  Set(networks.keys) == [network] else { throw ImportFailure("The beta database has another network.") }
            let ports = try Self.json(fields[0])
            guard ports is NSNull || (ports as? [String: Any])?.isEmpty == true else { throw ImportFailure("The beta database publishes a port.") }
            let connected = try Self.json(cli.run(["network", "inspect", "--format", "{{json .Containers}}", network]))
            guard connected is NSNull || (connected as? [String: Any]).map({ Set($0.keys).isSubset(of: Set(services.values)) }) == true else {
                throw ImportFailure("Another client is connected to the beta database.")
            }
        }
        return services
    }

    private func sql(_ query: String, db: String) throws -> String {
        try cli.run(["exec", db, "sh", "-ec", #"exec psql -XAt -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d leverage_production -c "$1""#, "cutover", query])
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

    func preflight(schema: String) throws {
        guard let db = try containers()["db"] else { throw ImportFailure("Open the installed beta once, quit it, then try again.") }
        _ = try cli.run(["compose", "version"])
        let images = try cli.run(compose + ["config", "--images"]).split(separator: "\n").map(String.init)
        guard !images.isEmpty else { throw ImportFailure("The beta's Compose images are unavailable.") }
        _ = try cli.run(["image", "inspect", "--format", "{{.Id}}"] + images)
        _ = try marks(db)
        // A live-app deploy in flight keeps its reviewed files and approved
        // image in the beta's Docker engine, which the native workspace
        // does not read. Finish it in the beta first.
        let deploys = try sql("""
            SELECT count(*) FROM actions WHERE kind='deploy'
            AND state IN ('contracted','awaiting_build','requested','approved','started')
            """, db: db)
        guard deploys == "0" else {
            throw ImportFailure("A live app deploy is still in progress in the beta. Finish or cancel it there, quit the beta, then try again.")
        }
        let applied = try sql("SELECT version FROM schema_migrations ORDER BY version", db: db) + "\n"
        let hash = SHA256.hash(data: Data(applied.utf8)).map { String(format: "%02x", $0) }.joined()
        guard hash == schema else { throw ImportFailure("Upgrade the installed beta to the matching schema, quit it, then try again.") }
    }

    private func remove(_ ids: [String], grace: Int) throws {
        if ids.isEmpty { return }
        _ = try cli.run(["stop", "--time", String(grace)] + ids, timeout: Double(grace * ids.count + 30))
        _ = try cli.run(["rm"] + ids)
    }

    func freeze(to archive: URL) throws -> [ImportWatermark] {
        var services = try containers()
        guard let db = services.removeValue(forKey: "db") else { throw ImportFailure("The original database stopped.") }
        try remove(Array(services.values), grace: 30)
        guard try containers() == ["db": db] else { throw ImportFailure("Another beta writer appeared.") }
        let before = try marks(db)
        _ = try cli.run(compose + ["run", "--rm", "-T", "--no-deps", "--pull", "never", "backup", "bin/rails", "leverage:verify_log"], timeout: 3600)
        _ = try cli.run(["exec", db, "sh", "-ec", #"exec pg_dump --format=custom --no-owner --no-privileges -U "$POSTGRES_USER" leverage_production"#], to: archive, timeout: 3600)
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
        try InstalledBetaHostFiles(selection, generation: generation)
            .stage(logins: JSONDecoder().decode([BetaLogin].self, from: Data(logins.utf8)))
        guard try containers() == ["db": db], try marks(db) == expected else { throw ImportFailure("The beta changed during the Mac files export.") }
    }

    func retire(expected: [ImportWatermark]) throws {
        let services = try containers()
        guard Set(services.keys).isSubset(of: ["db"]) else { throw ImportFailure("Another beta writer appeared behind the fence.") }
        if let db = services["db"], try cli.run(["inspect", "--format", "{{.State.Running}}", db]) == "true" {
            guard try marks(db) == expected else { throw ImportFailure("The parked beta database changed.") }
        }
        try remove(Array(services.values), grace: 120)
    }

    func checkRetired() throws {
        guard try containers().isEmpty else { throw ImportFailure("The retired beta is still running.") }
    }
}
#endif
