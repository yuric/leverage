#if LEVERAGE_NATIVE_CANDIDATE && os(macOS)
import CryptoKit
import Foundation
@testable import LeverageAppServices

/// A scripted `docker` that plays one installed beta's Compose project:
/// its engine, containers, volume and database answers. `state.json` beside
/// it holds the project and the faults a test injects; `calls` records each
/// command's first words. Nothing reaches a real Docker engine.
struct DockerStub {
    let folder: URL
    var program: URL { folder.appendingPathComponent("docker") }
    var stateFile: URL { folder.appendingPathComponent("state.json") }

    init(folder: URL, server: URL) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(Self.script.utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        try write([
            "server": try InstalledBetaImport.physical(server).path,
            "containers": ["api", "sweep", "backup", "db"],
            "marks": [["id": "8b2975f8-4ac6-4fde-9088-a0191959d3ea", "count": 16, "last": 16]],
            "migrations": "20261201000000\n20261204120000",
            "held_deploys": "0", "logins": [], "snapshots": [], "fail": [], "hang": [],
        ])
    }

    /// The SHA-256 the candidate's profile names for the stub's migrations.
    var schema: String {
        SHA256.hash(data: Data("20261201000000\n20261204120000\n".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func read() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: stateFile)) as! [String: Any]
    }

    func write(_ state: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: state).write(to: stateFile)
    }

    func set(_ key: String, _ value: Any) throws {
        var state = try read()
        state[key] = value
        try write(state)
    }

    var calls: [String] {
        ((try? String(contentsOf: folder.appendingPathComponent("calls"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    var containers: [String] { (try? read()["containers"] as? [String]) ?? [] }

    static let script = #"""
        #!/usr/bin/python3 -I
        import json, os, sys, time
        here = os.path.dirname(os.path.abspath(__file__))
        path = os.path.join(here, "state.json")
        state = json.load(open(path))
        args = sys.argv[1:]
        if args[:1] == ["--host"]:
            args = args[2:]
        def save():
            json.dump(state, open(path, "w"))
        def step(name):
            with open(os.path.join(here, "calls"), "a") as log:
                log.write(name + "\n")
            if name in state["hang"]:
                time.sleep(60)
            if name in state["fail"]:
                sys.exit(1)
        project, server = "fixture", state["server"]
        ids = ["id-" + c for c in state["containers"]]
        def labels(service):
            return {"com.docker.compose.project": project, "com.docker.compose.service": service,
                    "com.docker.compose.project.working_dir": state.get("label_dir", server),
                    "com.docker.compose.project.config_files": state.get("label_dir", server) + "/compose.yaml",
                    "com.docker.compose.oneoff": "False"}
        a = " ".join(args)
        if args[:2] == ["context", "show"]:
            step("context"); print("desktop-linux")
        elif args[:2] == ["context", "inspect"]:
            step("context"); print("unix:///fixture.sock")
        elif args[0] == "info":
            step("info"); print("engine-1")
        elif args[:2] == ["ps", "-a"] and "label=com.docker.compose.project" in args:
            step("discover"); print(project + "\t" + state.get("label_dir", server))
        elif args[:2] == ["volume", "inspect"]:
            step("volume")
            print("fixture_db-data\tcreated-1\t" + json.dumps({"com.docker.compose.project": project, "com.docker.compose.volume": "db-data"}))
        elif args[:2] == ["ps", "-aq"] and args[-1].startswith("label="):
            step("ps"); print("\n".join(ids))
        elif args[:2] == ["ps", "-aq"] and args[-1].startswith("volume="):
            step("ps"); print("id-db" if "db" in state["containers"] else "")
        elif args[0] == "inspect" and "{{.State.Running}}" in a:
            step("running"); print("true")
        elif args[0] == "inspect":
            step("inspect")
            rows = []
            for cid in args[3:]:
                service = cid[3:]
                mounts = [{"Name": "fixture_db-data", "Destination": "/var/lib/postgresql/data"}] if service == "db" else []
                rows.append(cid + "\t" + json.dumps(labels(service)) + "\t" + json.dumps(mounts))
            print("\n".join(rows))
        elif args[:2] == ["container", "inspect"]:
            step("inspect"); print("{}\t" + json.dumps({"fixture_default": {}}))
        elif args[:2] == ["network", "inspect"]:
            step("inspect"); print(json.dumps({cid: {} for cid in ids}))
        elif args[:2] == ["compose", "version"]:
            step("compose")
        elif args[0] == "compose" and "config" in args:
            step("images"); print("leverage-api:fixture")
        elif args[:2] == ["image", "inspect"]:
            step("images"); print("sha256:fixture")
        elif args[0] == "compose" and "leverage:verify_log" in args:
            step("verify_log")
        elif args[0] == "exec" and "pg_dump" in a:
            step("pg_dump")
            sys.stdout.write("PGDMP fixture archive\n")
            if state.get("write_after_dump"):
                state["marks"][0]["count"] += 1; state["marks"][0]["last"] += 1; save()
        elif args[0] == "exec":
            query = args[-1]
            if "row_to_json(w)" in query:
                step("marks"); print(json.dumps(state["marks"]))
            elif "schema_migrations" in query:
                step("schema"); print(state["migrations"])
            elif "kind='deploy'" in query and "count(*)" in query:
                step("deploys"); print(state["held_deploys"])
            elif "credentials" in query:
                step("logins"); print(json.dumps(state["logins"]))
            elif "reviews r" in query:
                step("snapshots"); print(json.dumps(state["snapshots"]))
            else:
                sys.exit(3)
        elif args[0] == "stop":
            step("stop-db" if "id-db" in args else "stop")
        elif args[0] == "rm":
            step("rm-db" if "id-db" in args else "rm")
            state["containers"] = [c for c in state["containers"] if "id-" + c not in args]; save()
        else:
            sys.exit(2)
        """#
}
#endif
