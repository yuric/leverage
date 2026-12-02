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

    private struct File: Decodable {
        let stack: String
        let port: Int?
        let healthCheckPath: String?
        let database: Bool?

        enum CodingKeys: String, CodingKey {
            case stack, port, database
            case healthCheckPath = "health_check_path"
        }
    }

    /// Reads and checks the manifest of a snapshot.
    static func read(snapshot: URL) throws(Failure) -> HostedManifest {
        let url = snapshot.appendingPathComponent(fileName)
        guard let data = FileManager.default.contents(atPath: url.path) else { throw .missing }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { throw .invalid }
        switch file.stack {
        case "static_site":
            guard file.port == nil, file.healthCheckPath == nil, file.database == nil else { throw .invalid }
            return HostedManifest(stack: .staticSite)
        case "web_app":
            guard let port = file.port, (1024...65535).contains(port),
                  let path = file.healthCheckPath, path.hasPrefix("/"), path.count <= 256,
                  let database = file.database else { throw .invalid }
            return HostedManifest(stack: .webApp, port: port, healthCheckPath: path, database: database)
        default:
            throw .invalid
        }
    }

    /// The generated Dockerfile for a manifest. The image is a single
    /// `linux/arm64` image: a static site's files under `/site/`; a web app
    /// behind the Lambda Web Adapter on the manifest's port.
    static func dockerfile(for manifest: HostedManifest) -> String {
        switch manifest.stack {
        case .staticSite:
            return """
                FROM scratch
                COPY . /site/

                """
        case .webApp:
            let port = manifest.port ?? 8080
            return """
                FROM public.ecr.aws/docker/library/node:22-slim
                COPY --from=public.ecr.aws/awsguru/aws-lambda-adapter:0.9.1 /lambda-adapter /opt/extensions/lambda-adapter
                ENV PORT=\(port) AWS_LWA_PORT=\(port) NODE_ENV=production
                WORKDIR /app
                COPY . .
                RUN if [ -f package-lock.json ]; then npm ci --omit=dev; else npm install --omit=dev; fi
                EXPOSE \(port)
                CMD ["npm", "start"]

                """
        }
    }
}
