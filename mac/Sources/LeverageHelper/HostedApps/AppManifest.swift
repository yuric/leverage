import Foundation
import LeverageKit

/// The stack's manifest the agent writes in the work folder (FR-171), read
/// from the snapshot, and the Dockerfile Leverage generates from it.
///
/// Provisional: the manifest's file and the generated Dockerfiles are
/// build order step 3 of docs/hosted-apps/PRD.md, not yet specified. The
/// file name and the templates live here only, so that step changes this
/// file alone. The fields and their limits are the push grant's `manifest`
/// in docs/hosted-apps/hosting-api.md.
enum AppManifest {
    /// The manifest's file at the work folder's top.
    static let fileName = "leverage-app.json"

    enum Failure: Error, Equatable {
        case missing
        case invalid
    }

    /// The ports a web app may name. The events front listens on the port
    /// and runs the app on the next one, so 65535 is not among them.
    static let ports = 1024...65534

    /// The characters a health check path may hold: those of a URL path,
    /// without `$`, quotes, a backslash, spaces or control characters, so
    /// that it reads the same in the generated Dockerfile's `ENV` line.
    static let pathCharacters = Set(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/-._~%!*+,;=:@&?")

    /// Reads and checks the manifest of a snapshot, strictly: a JSON object
    /// with exactly the fields of its stack, `stack` one of the two stacks,
    /// a web app's `port` from 1024 to 65534, its `health_check_path` a
    /// path of at most 256 of `pathCharacters` beginning with `/`, and its
    /// `database` true or false.
    static func read(snapshot: URL) throws(Failure) -> HostedManifest {
        let url = snapshot.appendingPathComponent(fileName)
        guard let data = FileManager.default.contents(atPath: url.path) else { throw .missing }
        guard data.count <= 4096,
              let object = try? JSONDecoder().decode([String: JSONValue].self, from: data),
              case .string(let stack)? = object["stack"] else { throw .invalid }
        switch stack {
        case HostedManifest.Stack.staticSite.rawValue:
            guard Set(object.keys) == ["stack"] else { throw .invalid }
            return HostedManifest(stack: .staticSite)
        case HostedManifest.Stack.webApp.rawValue:
            guard Set(object.keys) == ["stack", "port", "health_check_path", "database"],
                  case .number(let number)? = object["port"], number.rounded() == number,
                  let port = Int(exactly: number), ports.contains(port),
                  case .string(let path)? = object["health_check_path"], path.hasPrefix("/"), path.utf8.count <= 256,
                  path.allSatisfy(pathCharacters.contains),
                  case .bool(let database)? = object["database"] else { throw .invalid }
            return HostedManifest(stack: .webApp, port: port, healthCheckPath: path, database: database)
        default:
            throw .invalid
        }
    }

    /// The ignore file the build gives with each generated Dockerfile
    /// (`<Dockerfile>.dockerignore`, beside it, which BuildKit takes in
    /// place of any `.dockerignore` of the context): what a snapshot never
    /// holds (`WorkSnapshot.isExcluded`), and for a static site every
    /// dot-file and dot-folder, so its image never holds one.
    static func dockerignore(for manifest: HostedManifest) -> String {
        var lines = ["**/.git", "**/node_modules", "**/.env", "**/.env.*", "**/.DS_Store", "**/.leverage-snapshot"]
        if manifest.stack == .staticSite { lines.append("**/.*") }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The images the generated Dockerfiles start from, each pinned to a
    /// version and the digest of its multi-platform index; the build picks
    /// `linux/arm64` from it. Declared under AR-004 in docs/ARCHITECTURE.md
    /// ("Technology choices", Generated app images).
    enum Pinned {
        /// Node.js 22.20.0 on Debian, slim (MIT for Node.js).
        static let node =
            "public.ecr.aws/docker/library/node:22.20.0-slim@sha256:b21fe589dfbe5cc39365d0544b9be3f1f33f55f3c86c87a76ff65a02f8f5848e"
        /// The AWS Lambda Web Adapter 0.9.1 (Apache-2.0), the Lambda
        /// extension that turns the function's events into HTTP requests.
        static let lambdaWebAdapter =
            "public.ecr.aws/awsguru/aws-lambda-adapter:0.9.1@sha256:46d6625e68cbbdd2efab4a20245977664513f13ffef47915b000d431adcea0b4"
    }

    /// The path the Lambda Web Adapter passes the hosting service's events
    /// to (hosting-api.md, "Events the hosting service sends an app").
    static let eventsPath = "/events"

    /// The generated Dockerfile for a manifest. The image is a single
    /// `linux/arm64` image (the build's platform).
    ///
    /// A static site's image is its files under `/site/`, from scratch.
    ///
    /// A web app's image runs Leverage's events front (`eventsFront`) on
    /// the manifest's port, behind the Lambda Web Adapter. The front answers
    /// `POST /events` itself: `{"leverage": "warm"}` with 200 and nothing
    /// else, so the database is never touched; `{"leverage": "migrate"}` by
    /// running the app's `npm run migrate`: 200 with the body
    /// `{"leverage":"migrate","status":200}` when it exits 0 (the hosting
    /// service counts the migrations done only on that body), else 500 with
    /// `{"leverage":"migrate","status":500}`.
    /// Every other request goes to the app, which `npm start` runs with
    /// `PORT` set to the next port. The front never connects to the
    /// database; the app's own code connects when a request first needs it,
    /// as the stack's prompt tells the agent (FR-171, HA-2).
    static func dockerfile(for manifest: HostedManifest) -> String {
        switch manifest.stack {
        case .staticSite:
            return """
                FROM scratch
                COPY . /site/

                """
        case .webApp:
            let port = manifest.port ?? 8080
            let health = manifest.healthCheckPath ?? "/"
            return """
                FROM \(Pinned.lambdaWebAdapter) AS adapter
                FROM \(Pinned.node)
                COPY --from=adapter /lambda-adapter /opt/extensions/lambda-adapter
                ENV PORT=\(port) AWS_LWA_PORT=\(port) AWS_LWA_READINESS_CHECK_PATH=\(health) \\
                    AWS_LWA_PASS_THROUGH_PATH=\(eventsPath) NODE_ENV=production
                WORKDIR /app
                COPY . .
                RUN if [ -f package-lock.json ]; then npm ci --omit=dev; else npm install --omit=dev; fi
                COPY <<'LEVERAGE_EVENTS_FRONT' /leverage/events.mjs
                \(eventsFront)
                LEVERAGE_EVENTS_FRONT
                EXPOSE \(port)
                CMD ["node", "/leverage/events.mjs"]

                """
        }
    }

    /// Leverage's events front for a web app, Node.js standard library only.
    static let eventsFront = """
        import http from "node:http";
        import { spawn } from "node:child_process";
        const port = Number(process.env.PORT || 8080);
        const appPort = port + 1;
        const app = spawn("npm", ["start"], { stdio: "inherit", env: { ...process.env, PORT: String(appPort) } });
        app.on("exit", (code) => process.exit(code ?? 1));
        function migrate(res) {
          let answered = false;
          const answer = (status) => {
            if (answered) return;
            answered = true;
            res.writeHead(status, { "content-type": "application/json" });
            res.end(JSON.stringify({ leverage: "migrate", status }));
          };
          try {
            const run = spawn("npm", ["run", "migrate", "--if-present"], { stdio: "inherit", env: process.env });
            run.on("error", () => answer(500));
            run.on("exit", (code) => answer(code === 0 ? 200 : 500));
          } catch { answer(500); }
        }
        http.createServer((req, res) => {
          if (req.method === "POST" && req.url === "\(eventsPath)") {
            let body = "";
            req.on("data", (chunk) => { body += chunk; if (body.length > 65536) req.destroy(); });
            req.on("end", () => {
              let event;
              try { event = JSON.parse(body).leverage; } catch { event = null; }
              if (event === "warm") { res.writeHead(200); res.end(); return; }
              if (event === "migrate") { migrate(res); return; }
              res.writeHead(400); res.end();
            });
            return;
          }
          const forward = http.request({ host: "127.0.0.1", port: appPort, method: req.method, path: req.url,
            headers: req.headers }, (answer) => { res.writeHead(answer.statusCode, answer.headers); answer.pipe(res); });
          forward.on("error", () => { res.writeHead(502); res.end(); });
          req.pipe(forward);
        }).listen(port, "0.0.0.0");
        """
}
