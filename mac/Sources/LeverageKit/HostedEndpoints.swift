import Foundation

/// Where the hosted session may be sent, and where the helper finds the
/// local API (FR-188).
///
/// A public build (`LEVERAGE_PUBLIC_RELEASE`) compiles both in: the hosting
/// service's control API is `publicHostingOrigin` (and its receipt keys,
/// `publicReceiptKeys`, go to the local API), and the local API is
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

    /// The hosting service's receipt public keys in a public build, key ID
    /// to PEM P-256 public key (FR-178): the current key and the next, as the
    /// control API's `GET /v1/keys` gave them on 5 December 2026, after the
    /// verification deployment's checks passed (infra/hosted-apps/README.md,
    /// Provisioning order steps 12 and 16). The API checks a deploy receipt
    /// only against these; a rotation that retires one needs a new build.
    public static let publicReceiptKeys: [String: String] = [
        "hosting-p256-3": """
            -----BEGIN PUBLIC KEY-----
            MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEPdit310B8pw+xxeTiqOPM76YlHOX
            zXP+Zxh3h/KxCeTdlylilfnaQpXNHfgKCVI0uWfXScU/9/mpDjGUD/T1uA==
            -----END PUBLIC KEY-----
            """,
        "hosting-p256-4": """
            -----BEGIN PUBLIC KEY-----
            MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAElJ3BkP0ni2phxxtqjJHNH+MYJ76o
            yCN2l22FrBK/vB7AROx75knkyJiAlAWogJNjsZuY+VNyjRcq1Olbp0cTMQ==
            -----END PUBLIC KEY-----
            """,
    ]

    /// `LEVERAGE_HOSTING_KEYS` for the local API in a public build: the
    /// `publicReceiptKeys` as one compact JSON line, keys sorted, the same
    /// bytes the managed installer's `receipt-keys.json` holds without its
    /// final line feed. Nil in any other build, whose `.env` keeps what the
    /// developer set.
    public static func receiptKeysEnvironment(publicRelease: Bool = isPublicRelease) -> String? {
        guard publicRelease else { return nil }
        let object = publicReceiptKeys.mapValues { $0 + "\n" }
        guard let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The region of the hosting service in a public build, the one in
    /// `publicHostingOrigin`'s host. Its apps account's Amazon ECR registry
    /// in this region is the only registry a public build pushes to.
    public static let publicRegistryRegion = "us-east-1"

    /// Whether `host` is the hosting service's image registry for a public
    /// build: `<12-digit account>.dkr.ecr.<publicRegistryRegion>.amazonaws.com`,
    /// with no port, scheme, path or credentials. The registry client reaches
    /// such a host only over HTTPS; a loopback, `.local`, private-address or
    /// ported host, to which it may fall back to plain HTTP, is never one.
    /// The account is not compiled in: the grant that names it comes over
    /// HTTPS from `publicHostingOrigin`.
    public static func isPublicRegistry(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count == 6, labels[0].count == 12, labels[0].utf8.allSatisfy({ (48...57).contains($0) }) else {
            return false
        }
        return labels[1...].joined(separator: ".") == "dkr.ecr.\(publicRegistryRegion).amazonaws.com"
    }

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
