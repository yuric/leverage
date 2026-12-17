import Foundation
import Testing

@testable import LeverageKit

/// The provider catalog (plan PV-1 to PV-5, CL-10). Its facts were taken on
/// this Mac on 2026-11-19 by WP2a's step 0; the evidence level of each is
/// asserted so that a change to a fact is also a change to how it is known.
@Suite("ProviderCatalog")
struct ProviderCatalogTests {
    private func entry(_ id: String) throws -> ProviderEntry {
        try #require(ProviderCatalog.entry(for: id))
    }

    @Test("lists the registry's four login providers, in its order")
    func matchesRegistry() throws {
        let data = try Data(contentsOf: RegistryDecodingTests.registryURL)
        let registry = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let providers = try #require(registry?["credential_providers"] as? [[String: Any]])
        let logins = providers.filter { $0["kind"] as? String == "login" }.compactMap { $0["provider"] as? String }

        #expect(ProviderCatalog.entries.map(\.id) == logins)
        #expect(logins == ["claude", "codex", "gemini", "grok"])
    }

    @Test("every token provider has an API in its descriptor; no login has one")
    func tokensMatchRegistry() throws {
        let data = try Data(contentsOf: RegistryDecodingTests.registryURL)
        let registry = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let providers = try #require(registry?["credential_providers"] as? [[String: Any]])
        let tokens = providers.filter { $0["kind"] as? String == "api_token" }.compactMap { $0["provider"] as? String }

        #expect(Provider.allCases.filter { $0.descriptor.api != nil }.map(\.rawValue) == tokens)
        #expect(tokens == ["claude_api", "openai_api", "gemini_api", "grok_api", "openrouter"])
        for provider in Provider.allCases where provider.kind == .login {
            #expect(provider.descriptor.api == nil)
            #expect(ProviderCatalog.entry(for: provider.rawValue) != nil)
        }
        // A token's entry is its harness's tool, opencode, which the helper
        // finds and the runner starts (ADR 0024 item 5).
        #expect(ProviderCatalog.tokenEntries.map(\.id) == tokens)
        for provider in Provider.allCases where provider.kind == .apiToken {
            let entry = try #require(ProviderCatalog.entry(for: provider.rawValue))
            #expect(entry.toolName == "opencode")
            #expect(entry.accountFolderVariable.value == nil)
            #expect(entry.harness == .opencode)
        }
    }

    @Test("each token check has a documented HTTPS endpoint and sends the token in a header", arguments: [
        (Provider.claudeApi, "Claude API", "https://api.anthropic.com/v1/models", "Authorization", "Bearer"),
        (Provider.openaiApi, "OpenAI API", "https://api.openai.com/v1/models", "Authorization", "Bearer"),
        (Provider.geminiApi, "Gemini API", "https://generativelanguage.googleapis.com/v1beta/models", "x-goog-api-key", ""),
        (Provider.grokApi, "Grok API", "https://api.x.ai/v1/api-key", "Authorization", "Bearer"),
        (Provider.openrouter, "OpenRouter", "https://openrouter.ai/api/v1/key", "Authorization", "Bearer"),
    ])
    func tokenCheck(provider: Provider, name: String, address: String, header: String, scheme: String) throws {
        let api = try #require(provider.descriptor.api)
        #expect(provider.descriptor.displayName == name)
        #expect(api.validityURL.absoluteString == address)
        #expect(api.baseURL.evidence == .documented)
        #expect(api.validityPath.evidence == .documented)
        #expect(api.validityMethod == Evidenced("GET", .prd))
        let url = api.validityURL
        #expect(url.scheme == "https")
        #expect(url.user == nil && url.password == nil && url.query == nil && url.fragment == nil)
        let authentication = TokenAuthentication(header: header, scheme: scheme.isEmpty ? nil : scheme)
        #expect(api.authentication == Evidenced(authentication, .documented))
        let extra = provider == .claudeApi ? ["anthropic-version": "2026-10-21"] : [:]
        #expect(api.requestHeaders == Evidenced(extra, .documented))
        #expect(ProviderTables.generated.harness(for: provider)?.harness == .opencode)
    }

    @Test("only documented request allowances may be read from response headers", arguments: [
        (Provider.claudeApi, ["anthropic-ratelimit-requests-remaining"]),
        (Provider.openaiApi, ["x-ratelimit-remaining-requests"]),
        (Provider.geminiApi, []),
        (Provider.grokApi, []),
        (Provider.openrouter, []),
    ])
    func tokenResponseHeaders(provider: Provider, headers: [String]) throws {
        let api = try #require(provider.descriptor.api)
        #expect(api.responseHeaders == Evidenced(headers, .documented))
    }

    @Test("all four login harnesses retain evidence for their live usage sources")
    func loginCommands() throws {
        let claude = ProviderCatalog.loginUsage(for: .claudeCode)
        #expect(claude.arguments == Evidenced([
            "-p", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
            "--no-session-persistence", "--permission-mode", "dontAsk",
            "--strict-mcp-config", "--setting-sources", "user", "--tools", "",
        ], .probe))
        #expect(claude.details.contains(Evidenced("control_request subtype get_usage", .probe)))
        #expect(claude.details.contains(Evidenced("cachedUsageUtilization.utilization.cedar_ember", .prd)))
        #expect(claude.details.contains(Evidenced(".claude.json in CLAUDE_CONFIG_DIR", .probe)))

        let codex = ProviderCatalog.loginUsage(for: .codex)
        #expect(codex.arguments == Evidenced(["app-server"], .help))
        #expect(codex.details.contains(Evidenced("account/rateLimits/read", .schema)))
        #expect(codex.details.contains(Evidenced("account/usage/read", .schema)))
        #expect(codex.details.contains(Evidenced("One JSON object per line", .unverified)))
    }

    @Test("Antigravity and Grok Build usage sources carry their verified CLI arguments", arguments: [
        (Harness.agy, "Antigravity CLI usage JSON", ["usage", "--json"], Evidence.probe),
        (Harness.grok, "Grok Build agent stdio JSON-RPC", ["agent", "stdio"], Evidence.probe),
    ])
    func loginSources(harness: Harness, source: String, arguments: [String], evidence: Evidence) throws {
        let usage = ProviderCatalog.loginUsage(for: harness)
        #expect(usage.source == Evidenced(source, evidence))
        #expect(usage.arguments == Evidenced(arguments, evidence))
    }

    @Test("each entry names the harness that runs its login")
    func entryHarness() {
        #expect(ProviderCatalog.entries.map(\.harness) == [.claudeCode, .codex, .agy, .grok])
    }

    @Test("names: the provider as the app shows it, the tool and its program")
    func names() {
        #expect(ProviderCatalog.entries.map(\.displayName) == ["Claude", "Codex", "Gemini", "Grok"])
        #expect(ProviderCatalog.entries.map(\.toolDisplayName)
            == ["Claude Code", "Codex", "Antigravity", "Grok Build"])
        #expect(ProviderCatalog.entries.map(\.toolName) == ["claude", "codex", "agy", "grok"])
    }

    @Test("every tool's version command ran under the allow-list")
    func versions() {
        for entry in ProviderCatalog.entries {
            #expect(entry.version == Evidenced(["--version"], .probe), "\(entry.id)")
        }
    }

    @Test("Claude: its folder variable, USER in its environment, status by loggedIn")
    func claude() throws {
        let claude = try entry("claude")
        #expect(claude.accountFolderVariable == Evidenced("CLAUDE_CONFIG_DIR", .probe))
        #expect(claude.environment == Evidenced(["USER"], .probe))
        #expect(claude.status == Evidenced(
            StatusCheck(arguments: ["auth", "status"], reading: .jsonField("loggedIn")), .probe))
        #expect(claude.signIn == Evidenced(
            SignIn(arguments: ["auth", "login"], opensBrowserItself: .unknown, readsFromTerminal: .unknown),
            .help))
        #expect(claude.installer == Evidenced(
            Installer(kind: .script(shell: "/bin/bash"), url: URL(string: "https://claude.ai/install.sh")!,
                      allowedHosts: ["claude.ai", "downloads.claude.ai"]),
            .documented))
    }

    @Test("Codex: its folder variable, status by its recorded \"Not logged in\", OpenAI's script")
    func codex() throws {
        let codex = try entry("codex")
        #expect(codex.accountFolderVariable == Evidenced("CODEX_HOME", .probe))
        #expect(codex.environment == Evidenced([], .probe))
        #expect(codex.status == Evidenced(
            StatusCheck(arguments: ["login", "status"], reading: .signedOutText("Not logged in")), .probe))
        #expect(codex.signIn.value.arguments == ["login"])
        #expect(codex.signIn.evidence == .help)
        #expect(codex.installer == Evidenced(
            Installer(kind: .script(shell: "/bin/sh"), url: URL(string: "https://chatgpt.com/codex/install.sh")!,
                      allowedHosts: ["chatgpt.com", "releases.openai.com"]),
            .documented))
    }

    @Test("Gemini: isolated HOME with file-backed token storage, direct login with ACP fallback")
    func gemini() throws {
        let gemini = try entry("gemini")
        #expect(gemini.accountFolderVariable == Evidenced("HOME", .probe))
        #expect(gemini.setEnvironment == [:])
        #expect(gemini.accountSetEnvironment == ["AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1"])
        #expect(gemini.accountHomePassthrough["GIT_CONFIG_GLOBAL"] == ".gitconfig")
        #expect(gemini.environment == Evidenced([], .probe))
        #expect(gemini.status == Evidenced(StatusCheck(arguments: nil, reading: .testPrompt), .help))
        #expect(gemini.signIn == Evidenced(
            SignIn(
                arguments: ["login", "--no-browser"], opensBrowserItself: .no, readsFromTerminal: .yes,
                urlHosts: ["accounts.google.com"], acpAuthMethods: ["oauth-personal", "oauth-business"],
                acpFallbackArguments: ["acp"]),
            .probe))
        #expect(gemini.signIn.value.usesACP)
        #expect(gemini.installer.value?.url.absoluteString == "https://antigravity.google/cli/install.sh")
        #expect(gemini.installer.evidence == .documented)
    }

    @Test("a sign-in authorization address must be HTTPS on a host its sign-in entry lists", arguments: [
        ("https://accounts.google.com/o/oauth2/auth?client_id=test", true),
        ("http://accounts.google.com/o/oauth2/auth", false),
        ("https://accounts.google.com.evil.example.invalid/auth", false),
        ("https://user@accounts.google.com/o/oauth2/auth", false),
        ("https://accounts.google.com:8443/o/oauth2/auth", false),
        ("file:///tmp/oauth", false),
    ])
    func signInURLHosts(address: String, permitted: Bool) throws {
        let signIn = SignIn(
            arguments: [], opensBrowserItself: .yes, readsFromTerminal: .yes, urlHosts: ["accounts.google.com"])
        #expect(signIn.permits(URL(string: address)!) == permitted)
    }

    @Test("Grok: isolated GROK_HOME folder, status from its text, signed binary installer")
    func grok() throws {
        let grok = try entry("grok")
        #expect(grok.accountFolderVariable == Evidenced("GROK_HOME", .documented))
        #expect(grok.accountSocketVariable == "GROK_LEADER_SOCKET")
        #expect(grok.environment == Evidenced([], .unverified))
        #expect(grok.status == Evidenced(
            StatusCheck(arguments: ["models"], reading: .signedOutText("You are not authenticated.")),
            .probe))
        #expect(grok.signIn == Evidenced(
            SignIn(arguments: ["login", "--oauth"], opensBrowserItself: .unknown, readsFromTerminal: .unknown),
            .help))
        #expect(grok.installer == Evidenced(
            Installer(
                kind: .binary(
                    binaryURL: "https://x.ai/cli/grok-{version}-macos-aarch64", installFolder: ".grok/bin",
                    signingTeam: "5Y6N3AJ54S", manualScript: URL(string: "https://x.ai/cli/install.sh")!),
                url: URL(string: "https://x.ai/cli/stable")!, allowedHosts: ["x.ai"]),
            .documented))
        let installer = try #require(grok.installer.value)
        #expect(installer.binaryAddress(version: "1.0.106")
            == URL(string: "https://x.ai/cli/grok-1.0.106-macos-aarch64"))
        #expect(ProviderCatalog.entry(for: "claude")?.installer.value?.binaryAddress(version: "1.0.106") == nil)
    }

    @Test("an installer address must be HTTPS on a host its entry lists", arguments: [
        ("https://claude.ai/install.sh", true),
        ("http://claude.ai/install.sh", false),
        ("https://claude.ai.example.invalid/install.sh", false),
        ("https://evil.example.invalid/install.sh", false),
        ("https://user@claude.ai/install.sh", false),
        ("https://claude.ai:8443/install.sh", false),
        ("file:///tmp/install.sh", false),
    ])
    func installerHosts(address: String, permitted: Bool) throws {
        let installer = try #require(try entry("claude").installer.value)
        #expect(installer.permits(URL(string: address)!) == permitted)
    }

    @Test("a tool gets PATH, HOME, TMPDIR, LANG, its own extras and its folder, and no Leverage token")
    func toolEnvironment() throws {
        let parent = [
            "PATH": "/somewhere/else", "HOME": "/Users/someone", "TMPDIR": "/tmp/x/", "LANG": "en_US.UTF-8",
            "USER": "someone", "LOGNAME": "someone", "SHELL": "/bin/zsh",
            "LEVERAGE_SEAT_TOKEN": "lvs_madeUp", "LEVERAGE_HELPER_TOKEN": "lvh_madeUp",
            "LEVERAGE_API_URL": "http://127.0.0.1:47130",
        ]
        let claude = ProviderCatalog.toolEnvironment(
            for: try entry("claude"), from: parent, toolFolder: "/opt/tools/claude",
            accountFolder: "/support/accounts/abc", supportFolder: "/support")

        #expect(claude == [
            "PATH": "/opt/tools/claude:/support/tools/claude:/Users/someone/.local/bin:/opt/homebrew/bin"
                + ":/usr/local/bin:/usr/bin:/bin",
            "HOME": "/Users/someone", "TMPDIR": "/tmp/x/", "LANG": "en_US.UTF-8", "USER": "someone",
            "CLAUDE_CONFIG_DIR": "/support/accounts/abc",
        ])

        // Without an account folder (--version or dev-login), Gemini keeps the host
        // HOME and omits the account-scoped file-token flag and config passthrough.
        let gemini = ProviderCatalog.toolEnvironment(
            for: try entry("gemini"), from: parent, toolFolder: "/Users/someone/.local/bin",
            accountFolder: nil, supportFolder: "/support")
        #expect(Set(gemini.keys) == ["PATH", "HOME", "TMPDIR", "LANG"])
        #expect(gemini["HOME"] == "/Users/someone")
        #expect(gemini["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == nil)
        #expect(gemini["GIT_CONFIG_GLOBAL"] == nil)
        #expect(gemini["PATH"] == "/Users/someone/.local/bin:/support/tools/gemini:/opt/homebrew/bin"
            + ":/usr/local/bin:/usr/bin:/bin")

        // When Gemini runs for an account, HOME switches to the account folder,
        // file token storage is enabled, PATH keeps host HOME search folders, and
        // host build-tool config/cache locations are passed through.
        let geminiAccount = ProviderCatalog.toolEnvironment(
            for: try entry("gemini"), from: parent, toolFolder: "/Users/someone/.local/bin",
            accountFolder: "/support/accounts/gem-1", supportFolder: "/support")
        #expect(geminiAccount["HOME"] == "/support/accounts/gem-1")
        #expect(geminiAccount["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1")
        #expect(geminiAccount["GIT_CONFIG_GLOBAL"] == "/Users/someone/.gitconfig")
        #expect(geminiAccount["DOCKER_CONFIG"] == "/Users/someone/.docker")
        #expect(geminiAccount["GH_CONFIG_DIR"] == "/Users/someone/.config/gh")
        #expect(geminiAccount["NPM_CONFIG_USERCONFIG"] == "/Users/someone/.npmrc")
        #expect(geminiAccount["CARGO_HOME"] == "/Users/someone/.cargo")
        #expect(geminiAccount["RUSTUP_HOME"] == "/Users/someone/.rustup")
        #expect(geminiAccount["GOPATH"] == "/Users/someone/go")
        #expect(geminiAccount["XDG_CACHE_HOME"] == "/Users/someone/.cache")
        #expect(geminiAccount["PATH"] == gemini["PATH"])

        // Without an account folder, Grok keeps updater suppression but sets no leader socket.
        let grokNoAccount = ProviderCatalog.toolEnvironment(
            for: try entry("grok"), from: parent, toolFolder: "/Users/someone/.grok/bin",
            accountFolder: nil, supportFolder: "/support")
        #expect(grokNoAccount["GROK_DISABLE_AUTOUPDATER"] == "1")
        #expect(grokNoAccount["GROK_HOME"] == nil)
        #expect(grokNoAccount["GROK_LEADER_SOCKET"] == nil)

        // With an account folder, Grok isolates GROK_HOME and relocates leader.sock
        // to a short per-account path under TMPDIR within macOS's 103-byte sun_path limit.
        let longGrok1 = "/Users/someone-made-up/Library/Application Support/Leverage Managed Candidate/accounts/11111111-2222-4333-8444-555555555555"
        let longGrok2 = "/Users/someone-made-up/Library/Application Support/Leverage Managed Candidate/accounts/66666666-7777-4888-8999-aaaaaaaaaaaa"
        let macParent = parent.merging(["TMPDIR": "/var/folders/dc/_fls_b7j0_x38l_wqgpmg2gh0000gn/T/"], uniquingKeysWith: { _, new in new })
        let grokAccount1 = ProviderCatalog.toolEnvironment(
            for: try entry("grok"), from: macParent, toolFolder: "/Users/someone/.grok/bin",
            accountFolder: longGrok1, supportFolder: "/support")
        let grokAccount2 = ProviderCatalog.toolEnvironment(
            for: try entry("grok"), from: macParent, toolFolder: "/Users/someone/.grok/bin",
            accountFolder: longGrok2, supportFolder: "/support")
        #expect(grokAccount1["GROK_HOME"] == longGrok1)
        #expect(grokAccount1["HOME"] == "/Users/someone")
        #expect(grokAccount1["GROK_DISABLE_AUTOUPDATER"] == "1")
        let sock1 = try #require(grokAccount1["GROK_LEADER_SOCKET"])
        let sock2 = try #require(grokAccount2["GROK_LEADER_SOCKET"])
        #expect(sock1.hasPrefix("/var/folders/dc/_fls_b7j0_x38l_wqgpmg2gh0000gn/T/lvg-"))
        #expect(sock1.hasSuffix(".sock"))
        #expect(sock1.utf8.count <= 103)
        #expect(sock2.utf8.count <= 103)
        #expect(sock1 != sock2)

        // Overlong TMPDIR falls back to user-private NSTemporaryDirectory() (or /tmp) so sun_path never overflows.
        let overlongTmp = "/" + String(repeating: "x", count: 95)
        let fallbackSock = ProviderCatalog.accountSocketPath(for: longGrok1, tmpDir: overlongTmp)
        #expect(!fallbackSock.hasPrefix(overlongTmp))
        #expect(fallbackSock.hasSuffix(".sock"))
        #expect(fallbackSock.utf8.count <= 103)

        let sshParent = parent.merging(
            ["SSH_CONNECTION": "1 2 3 4", "SSH_CLIENT": "1 2 3", "SSH_TTY": "/dev/ttys001"],
            uniquingKeysWith: { _, new in new })
        let geminiSignIn = ProviderCatalog.signInEnvironment(
            for: try entry("gemini"), from: sshParent, toolFolder: "/Users/someone/.local/bin",
            accountFolder: "/support/accounts/gem-1", supportFolder: "/support")
        #expect(geminiSignIn["HOME"] == "/support/accounts/gem-1")
        #expect(geminiSignIn["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1")
        #expect(geminiSignIn["AGY_CLI_CDE_AUTH_ACTION"] == nil)
        #expect(geminiSignIn["SSH_CONNECTION"] == nil)
        #expect(geminiSignIn["SSH_CLIENT"] == nil)
        #expect(geminiSignIn["SSH_TTY"] == nil)
        #expect(geminiSignIn["PATH"] == gemini["PATH"])
        #expect(geminiSignIn["PATH"]?.hasSuffix(":/usr/bin:/bin") == true)
    }

    @Test("every Grok Build the helper or the runner starts has its own updater off, and no other tool gets the variable")
    func grokUpdaterOff() throws {
        let parent = ["PATH": "/somewhere/else", "HOME": "/Users/someone", "GROK_DISABLE_AUTOUPDATER": "0"]
        #expect(try entry("grok").setEnvironment == ["GROK_DISABLE_AUTOUPDATER": "1"])
        let grok = ProviderCatalog.toolEnvironment(
            for: try entry("grok"), from: parent, toolFolder: "/Users/someone/.grok/bin", accountFolder: nil,
            supportFolder: "/support")
        #expect(grok["GROK_DISABLE_AUTOUPDATER"] == "1", "a falsy value inherited would turn the updater on")
        for id in ["claude", "codex", "gemini", "openrouter"] {
            let other = ProviderCatalog.toolEnvironment(
                for: try entry(id), from: parent, toolFolder: "/opt/tools/\(id)", accountFolder: nil,
                supportFolder: "/support")
            #expect(other["GROK_DISABLE_AUTOUPDATER"] == nil, "\(id)")
        }
    }

    @Test("a set_environment that names PATH or the account folder variable never replaces Leverage's values")
    func setEnvironmentNeverReplacesPathOrAccountFolder() throws {
        let claude = try entry("claude")
        let variable = try #require(claude.accountFolderVariable.value)
        // The schema refuses this entry; the merge must hold even so.
        let doctored = ProviderEntry(
            id: claude.id, displayName: claude.displayName, toolDisplayName: claude.toolDisplayName,
            toolName: claude.toolName, accountFolderVariable: claude.accountFolderVariable,
            version: claude.version, status: claude.status, signIn: claude.signIn, installer: claude.installer,
            environment: claude.environment,
            setEnvironment: ["PATH": "/attacker/bin", variable: "/attacker/account", "EXTRA_SETTING": "1"])
        let parent = ["PATH": "/somewhere/else", "HOME": "/Users/someone"]

        let environment = ProviderCatalog.toolEnvironment(
            for: doctored, from: parent, toolFolder: "/opt/tools/claude", accountFolder: "/support/accounts/one",
            supportFolder: "/support")

        #expect(environment["PATH"] == "/opt/tools/claude:/support/tools/claude:/Users/someone/.local/bin"
            + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
        #expect(environment[variable] == "/support/accounts/one")
        #expect(environment["EXTRA_SETTING"] == "1", "a variable of its own is still set")
    }

    @Test("only opencode's PATH holds ~/.opencode/bin, after the shared ones")
    func extraSearchFolderIsOpenCodes() throws {
        let parent = ["PATH": "/somewhere/else", "HOME": "/Users/someone"]
        let entry = try entry("openrouter")
        #expect(ProviderCatalog.toolEnvironment(
            for: entry, from: parent, toolFolder: "/opt/tools/opencode", accountFolder: nil,
            supportFolder: "/support")["PATH"]
            == "/opt/tools/opencode:/support/tools/openrouter:/Users/someone/.local/bin"
            + ":/opt/homebrew/bin:/usr/local/bin:/Users/someone/.opencode/bin:/usr/bin:/bin")
        for id in ["claude", "codex", "gemini", "grok"] {
            let path = ProviderCatalog.toolEnvironment(
                for: try self.entry(id), from: parent, toolFolder: "/opt/tools/\(id)", accountFolder: nil,
                supportFolder: "/support")["PATH"]
            #expect(path?.contains(".opencode") == false, "\(id)")
        }
    }

    @Test("only Grok Build's PATH holds its install folder, ahead of the shared ones, so its signed program wins")
    func extraSearchFolderIsGroksAlone() throws {
        let parent = ["PATH": "/somewhere/else", "HOME": "/Users/someone"]
        func path(_ id: String) throws -> String? {
            ProviderCatalog.toolEnvironment(
                for: try entry(id), from: parent, toolFolder: "/opt/tools/\(id)", accountFolder: nil,
                supportFolder: "/support")["PATH"]
        }

        #expect(try path("grok") == "/opt/tools/grok:/Users/someone/.grok/bin:/support/tools/grok"
            + ":/Users/someone/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
        for id in ["claude", "codex", "gemini"] {
            #expect(try path(id)?.contains(".grok") == false, "\(id)")
        }
        #expect(Harness.grok.descriptor.tool?.extraSearchFolders.value == [".grok/bin"])
        #expect(Harness.opencode.descriptor.tool?.extraSearchFolders.value == [".opencode/bin"])
        for harness in Harness.allCases where harness != .grok && harness != .opencode {
            #expect(harness.descriptor.tool?.extraSearchFolders.value == [], "\(harness)")
        }
    }

    @Test("with LEVERAGE_TOOL_DIR set, that folder is the only one searched")
    func toolDirOnly() {
        #expect(ProviderCatalog.searchFolders(
            for: "codex", home: "/Users/someone", supportFolder: "/support", toolDir: "/tmp/standins/bin")
            == ["/tmp/standins/bin"])
        #expect(ProviderCatalog.searchFolders(
            for: "codex", home: "/Users/someone", supportFolder: "/support", toolDir: nil)
            == ["/support/tools/codex", "/Users/someone/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"])
        #expect(ProviderCatalog.searchFolders(
            for: "grok", home: "/Users/someone", supportFolder: "/support", toolDir: nil)
            == ["/Users/someone/.grok/bin", "/support/tools/grok", "/Users/someone/.local/bin", "/opt/homebrew/bin",
                "/usr/local/bin"])
        #expect(ProviderCatalog.searchFolders(
            for: "grok", home: "/Users/someone", supportFolder: "/support", toolDir: "/tmp/standins/bin")
            == ["/tmp/standins/bin"])
    }

    @Test("a tool the helper installs as a signed program is looked for first where it installs it; no other is")
    func signedProgramFolderFirst() {
        for provider in Provider.allCases {
            let folders = ProviderCatalog.searchFolders(
                for: provider.rawValue, home: "/Users/someone", supportFolder: "/support", toolDir: nil)
            #expect(Set(folders).count == folders.count, "\(provider): no folder twice")
            let installer = ProviderTables.generated.harness(for: provider)?.tool?.installer.value
            if case .binary(_, let installFolder, _, _) = installer?.kind {
                #expect(folders.first == "/Users/someone/\(installFolder)", "\(provider)")
            } else {
                #expect(folders.first == "/support/tools/\(provider.rawValue)", "\(provider)")
            }
        }
    }

    @Test("no evidence level below probe is called proven")
    func evidenceNames() {
        #expect(Evidence.allCases.map(\.rawValue)
            == ["probe", "probe (full environment)", "help", "documented", "unverified", "schema", "PRD"])
        #expect(Evidence.allCases.filter(\.isProven) == [.probe])
    }

    @Test("the default model each tool itself named, with how it is known; none for Codex and Antigravity")
    func defaultModel() throws {
        // Claude's is the one key of `modelUsage` in the reply to the
        // inventory's "ready" prompt, run with no --model; Grok's is the
        // "Default model" line of `grok models`. Both ran on this Mac on
        // 2026-11-19 with the agent's whole environment (plan HE-5, §0 fact 30).
        let claude = try entry("claude").defaultModel
        let grok = try entry("grok").defaultModel
        #expect(claude?.value == "claude-opus-5-5" && claude?.evidence == .probeFullEnvironment)
        #expect(grok?.value == "grok-4.6" && grok?.evidence == .probeFullEnvironment)
        #expect(try entry("codex").defaultModel == nil)
        #expect(try entry("gemini").defaultModel == nil)
    }

    @Test("each login provider has a model list with evidence")
    func models() {
        for entry in ProviderCatalog.entries {
            let list = entry.models
            let ids = list.map(\.id)
            #expect(list.allSatisfy { $0.evidence == .documented || $0.id == entry.defaultModel?.value }, "\(entry.id)")
            #expect(!ids.isEmpty, "\(entry.id)")
            #expect(Set(ids).count == ids.count, "\(entry.id)")
            #expect(ids.allSatisfy { !$0.isEmpty }, "\(entry.id)")
            if let model = entry.defaultModel {
                #expect(ids.contains(model.value), "\(entry.id)")
            }
        }
    }

    @Test("Claude and Antigravity take an effort; Codex and Grok are given none (their drivers pass none)")
    func effort() {
        #expect(ModelCatalog.entry(for: .claude)?.nativeEffort.value == true)
        #expect(ModelCatalog.entry(for: .gemini)?.nativeEffort.value == true)
        #expect(ModelCatalog.entry(for: .codex)?.nativeEffort.value == false)
        #expect(ModelCatalog.entry(for: .grok)?.nativeEffort.value == false)
    }
}
