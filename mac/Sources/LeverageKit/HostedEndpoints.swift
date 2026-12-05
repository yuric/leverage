import Foundation

/// Where the hosted session may be sent, and where the helper finds the
/// local API (FR-188).
///
/// A public build (`LEVERAGE_PUBLIC_RELEASE`) compiles both in: the hosting
/// service's control API is `publicHostingOrigin`, and the local API is
/// plain HTTP on 127.0.0.1 at a port of `WorkspacePort.range`, the only
/// ports the app's server takes. Such a build ignores
/// `LEVERAGE_HOSTING_URL` and `LEVERAGE_HOSTED_SESSION_ACCOUNT` in its
/// environment, and takes from `LEVERAGE_API_URL` only the port of that
/// compiled-in address. Any other build keeps the environment's overrides,
/// so tests can name stand-ins.
public enum HostedEndpoints {
    /// True in a public build.
    public static let isPublicRelease: Bool = {
        #if LEVERAGE_PUBLIC_RELEASE || LEVERAGE_MANAGED_CANDIDATE
        return true
        #else
        return false
        #endif
    }()

    /// The hosting service's control API in a public build: the service
    /// stack's `ControlUrl` output, its Lambda function URL, as deployed on
    /// 4 December 2026. There is no control host alias yet
    /// (infra/hosted-apps/README.md, Provisioning order step 17).
    public static let publicHostingOrigin = URL(
        string: "https://egg2isd3yjrrlihl5e75xrciw40tsewe.lambda-url.us-east-1.on.aws")!

    /// The control API's address: in a public build `publicHostingOrigin`;
    /// otherwise `LEVERAGE_HOSTING_URL` when it is HTTPS or loopback, and
    /// nil when it is unset or anything else.
    public static func hostingURL(
        environment: [String: String], publicRelease: Bool = isPublicRelease
    ) -> URL? {
        if publicRelease { return publicHostingOrigin }
        guard let text = environment[EnvironmentKeys.hostingURL], let url = URL(string: text),
              url.host() != nil,
              url.scheme == "https" || url.host() == "127.0.0.1" || url.host() == "localhost" else { return nil }
        return url
    }

    /// The local API's address the helper calls: in a public build
    /// `http://127.0.0.1:<port>` when `LEVERAGE_API_URL` is exactly that
    /// with a port of `WorkspacePort.range`, and nil for anything else;
    /// otherwise `Configuration`'s reading of the environment.
    public static func localAPI(
        environment: [String: String], publicRelease: Bool = isPublicRelease
    ) -> URL? {
        guard publicRelease else { return Configuration(environment: environment).apiBaseURL }
        guard let text = environment[EnvironmentKeys.apiURL],
              let components = URLComponents(string: text),
              components.scheme == "http", components.host == "127.0.0.1",
              let port = components.port, WorkspacePort.range.contains(port),
              components.user == nil, components.password == nil,
              components.path.isEmpty || components.path == "/",
              components.query == nil, components.fragment == nil else { return nil }
        return URL(string: "http://127.0.0.1:\(port)")
    }
}
