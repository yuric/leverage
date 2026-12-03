import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The folder of a Node.js on this Mac, if there is one; the events
/// front's run test needs it and is skipped without it.
let nodeFolder: String? = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"].first {
    FileManager.default.isExecutableFile(atPath: $0 + "/node") && FileManager.default.isExecutableFile(atPath: $0 + "/npm")
}

@Suite("Generated stacks (FR-171, HA-2)")
struct GeneratedStackTests {
    @Test("a web app's Dockerfile pins both base images by digest and routes the adapter's events to the front")
    func webAppDockerfile() {
        let manifest = HostedManifest(stack: .webApp, port: 8080, healthCheckPath: "/health", database: true)
        let dockerfile = AppManifest.dockerfile(for: manifest)
        #expect(dockerfile.contains("FROM \(AppManifest.Pinned.node)\n"))
        #expect(dockerfile.contains("FROM \(AppManifest.Pinned.lambdaWebAdapter) AS adapter"))
        for image in [AppManifest.Pinned.node, AppManifest.Pinned.lambdaWebAdapter] {
            #expect(image.range(of: #":[0-9][0-9.]*[^@]*@sha256:[0-9a-f]{64}$"#, options: .regularExpression) != nil, "\(image)")
        }
        #expect(dockerfile.contains("AWS_LWA_PASS_THROUGH_PATH=/events"))
        #expect(dockerfile.contains("AWS_LWA_READINESS_CHECK_PATH=/health"))
        #expect(dockerfile.contains("PORT=8080 AWS_LWA_PORT=8080"))
        #expect(dockerfile.contains(#"CMD ["node", "/leverage/events.mjs"]"#))
        #expect(dockerfile.contains("COPY <<'LEVERAGE_EVENTS_FRONT' /leverage/events.mjs\nimport http"))
        #expect(!dockerfile.contains("DATABASE_URL"), "the hosting service sets it; the image never holds one")
    }

    @Test("a static site's Dockerfile keeps its files under /site/ and nothing else")
    func staticSiteDockerfile() {
        #expect(AppManifest.dockerfile(for: HostedManifest(stack: .staticSite)) == "FROM scratch\nCOPY . /site/\n")
    }

    @Test("the events front answers a failing migration with a status 500 body the hosting service refuses",
          .enabled(if: nodeFolder != nil, "needs Node.js and npm"),
          arguments: ["process.exit(3);\n", "throw new Error('made-up failure');\n"])
    func eventsFrontFailedMigration(migrate: String) async throws {
        let folder = try TemporaryFolder(prefix: "events-front-failing")
        let app = try folder.folder("app")
        try write(AppManifest.eventsFront, to: folder.url.appendingPathComponent("events.mjs"))
        try write(#"{"name": "made-up", "scripts": {"start": "node app.js", "migrate": "node migrate.js"}}"#,
                  to: app.appendingPathComponent("package.json"))
        try write("""
            require("node:http").createServer((req, res) => { res.end("ok"); })
              .listen(Number(process.env.PORT), "127.0.0.1");
            """, to: app.appendingPathComponent("app.js"))
        try write(migrate, to: app.appendingPathComponent("migrate.js"))
        let port = Int.random(in: 41000...48000)
        let front = try Subprocess.start(SubprocessRequest(
            executable: nodeFolder! + "/node", arguments: [folder.url.appendingPathComponent("events.mjs").path],
            environment: ["PATH": nodeFolder! + ":/usr/bin:/bin", "HOME": folder.url.path, "PORT": String(port)],
            workingDirectory: app.path, timeLimit: Patience.scaled(.seconds(60))))
        defer { front.stop() }

        var answered: (Int, String)?
        let deadline = Date().addingTimeInterval(Patience.seconds(30))
        while Date() < deadline {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/events")!)
            request.httpMethod = "POST"
            request.httpBody = Data(#"{"leverage": "migrate"}"#.utf8)
            if let (data, response) = try? await HTTPTransport.uncachedSession.data(for: request),
               let status = (response as? HTTPURLResponse)?.statusCode {
                answered = (status, String(decoding: data, as: UTF8.self))
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(answered?.0 == 500)
        #expect(answered?.1 == #"{"leverage":"migrate","status":500}"#, "not the migrated body")
    }

    @Test("the events front answers warm without running anything, runs migrate, and passes the rest to the app",
          .enabled(if: nodeFolder != nil, "needs Node.js and npm"))
    func eventsFront() async throws {
        let folder = try TemporaryFolder(prefix: "events-front")
        let app = try folder.folder("app")
        try write(AppManifest.eventsFront, to: folder.url.appendingPathComponent("events.mjs"))
        try write(#"{"name": "made-up", "scripts": {"start": "node app.js", "migrate": "node migrate.js"}}"#,
                  to: app.appendingPathComponent("package.json"))
        try write("""
            require("node:http").createServer((req, res) => { res.end("app " + req.method + " " + req.url); })
              .listen(Number(process.env.PORT), "127.0.0.1");
            """, to: app.appendingPathComponent("app.js"))
        try write("require('node:fs').writeFileSync('migrated', 'yes');\n", to: app.appendingPathComponent("migrate.js"))
        let port = Int.random(in: 41000...48000)
        let front = try Subprocess.start(SubprocessRequest(
            executable: nodeFolder! + "/node", arguments: [folder.url.appendingPathComponent("events.mjs").path],
            environment: ["PATH": nodeFolder! + ":/usr/bin:/bin", "HOME": folder.url.path, "PORT": String(port)],
            workingDirectory: app.path, timeLimit: Patience.scaled(.seconds(60))))
        defer { front.stop() }

        func call(_ method: String, _ path: String, _ body: String? = nil) async -> (Int, String)? {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.httpMethod = method
            request.httpBody = body.map { Data($0.utf8) }
            guard let (data, response) = try? await HTTPTransport.uncachedSession.data(for: request),
                  let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
            return (status, String(decoding: data, as: UTF8.self))
        }

        var answered: (Int, String)?
        let deadline = Date().addingTimeInterval(Patience.seconds(30))
        while Date() < deadline {
            answered = await call("GET", "/health")
            if answered?.0 == 200 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(answered?.0 == 200 && answered?.1 == "app GET /health", "the app answers through the front")
        #expect(await call("POST", "/events", #"{"leverage": "warm"}"#)?.0 == 200)
        #expect(!FileManager.default.fileExists(atPath: app.appendingPathComponent("migrated").path),
                "warm runs nothing")
        let migrated = await call("POST", "/events", #"{"leverage": "migrate"}"#)
        #expect(migrated?.0 == 200)
        #expect(migrated?.1 == #"{"leverage":"migrate","status":200}"#,
                "the hosting service counts the migrations done only on exactly this body")
        #expect(FileManager.default.fileExists(atPath: app.appendingPathComponent("migrated").path))
        #expect(await call("POST", "/events", #"{"leverage": "other"}"#)?.0 == 400)
        #expect(await call("POST", "/orders", "x")?.1 == "app POST /orders")
    }
}
