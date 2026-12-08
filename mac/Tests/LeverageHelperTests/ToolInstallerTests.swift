import Foundation
import LeverageKit
import LeverageTestSupport
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import LeverageHelper

/// Installing a provider's tool with no terminal (L603, L715, PV-5). No test
/// runs a real installer or downloads anything: the download is a parameter,
/// and the tests hand over the stand-in installer and the stand-in archive.
@Suite("Tool installer", .timeLimit(.minutes(Patience.minutes(1))))
struct ToolInstallerTests {
    private let claude = ProviderCatalog.entry(for: "claude")!

    /// A download that records the address it was asked for and hands over
    /// a local file instead.
    final class Downloads: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [URL] = []
        let file: URL
        init(file: URL) { self.file = file }
        var addresses: [URL] { lock.withLock { asked } }
        var fetch: ToolInstaller.Fetch {
            { [self] address, _ in
                lock.withLock { asked.append(address) }
                return file
            }
        }
    }

    @Test("a script installer is fetched from its catalog address and run with its shell")
    func installsFromScript() async throws {
        let rig = try HelperRig()
        let downloads = Downloads(file: rig.tools.installer)
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings, fetch: downloads.fetch)

        try await installer.install(claude, from: claude.installer.value!)

        #expect(downloads.addresses == [URL(string: "https://claude.ai/install.sh")!])
        let installed = rig.home.appendingPathComponent(".local/bin/claude")
        #expect(FileManager.default.isExecutableFile(atPath: installed.path))
        let log = try String(contentsOf: rig.tools.state.appendingPathComponent("installer.log"), encoding: .utf8)
        #expect(log.contains("installed claude"))
    }

    @Test("an archive is unpacked into the support folder, where the tool is then found")
    func installsFromArchive() async throws {
        let rig = try HelperRig()
        let downloads = Downloads(file: rig.tools.archive)
        let archive = Installer(
            kind: .archive(program: "standin-tool"),
            url: URL(string: "https://downloads.example.test/standin-tool.tar.gz")!,
            allowedHosts: ["downloads.example.test"])
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings, fetch: downloads.fetch)

        try await installer.install(claude, from: archive)

        let tool = rig.support.appendingPathComponent("tools/claude/claude")
        #expect(FileManager.default.isExecutableFile(atPath: tool.path))
        var settings = rig.settings
        settings.toolDir = nil
        settings.environment["PATH"] = "/usr/bin:/bin"
        settings.environment["HOME"] = rig.home.path
        let locator = ToolLocator(settings: settings, timings: fastTimings)
        #expect(locator.searchFolders(for: claude).first == rig.support.appendingPathComponent("tools/claude").path)
        let found = await locator.locate(claude)
        #expect(found?.path == tool.path)
        #expect(found?.version == "standin-tool 0.0.1 (from an archive)")
    }

    @Test(
        "an address that is not HTTPS on a host the catalog lists is refused, and nothing is fetched",
        arguments: [
            "http://claude.ai/install.sh", "https://claude.ai.example.test/install.sh",
            "https://user@claude.ai/install.sh", "https://claude.ai:8443/install.sh", "file:///tmp/install.sh",
        ])
    func refusesAddress(address: String) async throws {
        let rig = try HelperRig()
        let downloads = Downloads(file: rig.tools.installer)
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings, fetch: downloads.fetch)
        let wrong = Installer(
            kind: .script(shell: "/bin/bash"), url: URL(string: address)!, allowedHosts: ["claude.ai"])

        await #expect(throws: ToolInstaller.Failure.refusedAddress) {
            try await installer.install(claude, from: wrong)
        }
        #expect(downloads.addresses.isEmpty)
    }

    @Test("the installer script gets an allow-listed environment: no Leverage token")
    func scriptEnvironment() throws {
        let rig = try HelperRig()
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings)

        let request = installer.scriptRequest(shell: "/bin/bash", script: rig.tools.installer)

        #expect(request.executable == "/bin/bash")
        #expect(request.arguments == [rig.tools.installer.path])
        #expect(Set(request.environment.keys).isSubset(of: ["PATH", "HOME", "TMPDIR", "LANG", "USER"]))
        #expect(request.environment["HOME"] == rig.home.path)
        #expect(!request.environment.values.contains { $0.contains("lv") && $0.contains("_madeUp") })
        #expect(request.timeLimit == fastTimings.installLimit)
    }

    @Test("an installer script that calls sudo by name finds a refusing sudo first on PATH (the guard is PATH-only: it does not block /usr/bin/sudo)")
    func refusesSudo() async throws {
        let rig = try HelperRig()
        let script = rig.folder.path("sudo-installer.sh")
        // Records which sudo the script would run and what it said, so that
        // the test does not rest on the Mac's own sudo refusing `-n`.
        try Data("""
            #!/bin/bash
            command -v sudo > "$HOME/which-sudo"
            sudo -n /usr/bin/true 2> "$HOME/sudo-said" || exit 9
            touch "$HOME/escalated"

            """.utf8).write(to: script)
        let installer = ToolInstaller(
            settings: rig.settings, timings: fastTimings, fetch: Downloads(file: script).fetch)

        await #expect(throws: ToolInstaller.Failure.failed) {
            try await installer.install(claude, from: claude.installer.value!)
        }
        #expect(!FileManager.default.fileExists(atPath: rig.home.appendingPathComponent("escalated").path))
        let which = try String(contentsOf: rig.home.appendingPathComponent("which-sudo"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(which.hasPrefix(rig.support.appendingPathComponent("downloads").path) && which.hasSuffix("/guard/sudo"),
                "install() puts its refusing sudo first on PATH, not /usr/bin/sudo: \(which)")
        #expect(try String(contentsOf: rig.home.appendingPathComponent("sudo-said"), encoding: .utf8)
            .contains("Leverage installs tools without administrator rights."))

        let guarded = try rig.folder.folder("guard")
        let request = installer.scriptRequest(shell: "/bin/bash", script: script, guardFolder: guarded)
        let path = try #require(request.environment["PATH"])
        #expect(path == "\(guarded.path):/usr/bin:/bin:/usr/sbin:/sbin")
    }

    /// Answers each address with the bytes given, written into the
    /// download folder, and records the addresses asked for.
    final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [URL] = []
        let bodies: [String: String]
        init(_ bodies: [String: String]) { self.bodies = bodies }
        var addresses: [String] { lock.withLock { asked.map(\.absoluteString) } }
        var fetch: ToolInstaller.Fetch {
            { [self] address, folder in
                lock.withLock { asked.append(address) }
                guard let body = bodies[address.absoluteString] else { throw ToolInstaller.Failure.unreachable }
                let file = folder.appendingPathComponent(address.lastPathComponent)
                try Data(body.utf8).write(to: file)
                return file
            }
        }
    }

    /// A Grok install on a rig whose tools are looked for in ~/.grok/bin.
    struct GrokInstall {
        static let stable = "https://x.ai/cli/stable"
        static let program = "https://x.ai/cli/grok-1.0.106-macos-aarch64"
        let rig: HelperRig
        let bin: URL
        /// Written by the program each time it runs, with the value of
        /// GROK_DISABLE_AUTOUPDATER it was given.
        let ran: URL

        init() throws {
            rig = try HelperRig(emptyToolDir: true)
            bin = rig.home.appendingPathComponent(".grok/bin")
            rig.settings.toolDir = bin.path
            ran = rig.home.appendingPathComponent("program-ran")
        }

        func program(reporting version: String) -> String {
            "#!/bin/sh\nprintf '%s' \"$GROK_DISABLE_AUTOUPDATER\" > '\(ran.path)'\necho 'grok \(version)'\n"
        }

        func installer(_ answers: Answers, signed: Bool, checked: Locked<[String]>, log: Log = quietLog)
            -> ToolInstaller {
            ToolInstaller(
                settings: rig.settings, timings: fastTimings, fetch: answers.fetch,
                verifySignature: { [ran] program, team in
                    let hasRun = FileManager.default.fileExists(atPath: ran.path)
                    checked.update { $0.append("\(program.lastPathComponent) \(team) ran:\(hasRun)") }
                    return signed
                }, log: log)
        }
    }

    @Test("Grok is installed from x.ai: the stable version, its signed program checked before it runs, one rename")
    func grokBinary() async throws {
        let grok = try GrokInstall()
        // An earlier install by xAI's script left a link of that name.
        let old = grok.rig.home.appendingPathComponent(".grok/downloads/grok-macos-aarch64")
        try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: grok.bin, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: old)
        try FileManager.default.createSymbolicLink(
            at: grok.bin.appendingPathComponent("grok"), withDestinationURL: old)
        // Stale staging entries an interrupted earlier install left behind.
        let staleTime = Date().addingTimeInterval(-(ToolInstaller.staleStageAge + 60))
        let staleLegacy = grok.bin.appendingPathComponent(".grok.\(UUID().uuidString)")
        try Data("partial".utf8).write(to: staleLegacy)
        try FileManager.default.setAttributes([.modificationDate: staleTime], ofItemAtPath: staleLegacy.path)
        let staleStage = grok.bin.appendingPathComponent(".grok-stage.\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: staleStage, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: staleTime], ofItemAtPath: staleStage.path)
        let answers = Answers([GrokInstall.stable: "1.0.106\n", GrokInstall.program: grok.program(reporting: "1.0.106")])
        let checked = Locked([String]())
        let captured = CapturedLog()

        let result = await grok.installer(answers, signed: true, checked: checked, log: captured.log)
            .handle(helperRequest(.installTool, params: .init(provider: .grok)))

        #expect(result.outcome == .finished)
        #expect(result.toolVersion == "grok 1.0.106")
        #expect(try String(contentsOf: grok.ran, encoding: .utf8) == "1", "its version check runs with the updater off")
        #expect(answers.addresses == [GrokInstall.stable, GrokInstall.program])
        #expect(checked.value == ["grok-1.0.106-macos-aarch64 5Y6N3AJ54S ran:false"])
        let tool = grok.bin.appendingPathComponent("grok")
        let attributes = try FileManager.default.attributesOfItem(atPath: tool.path)
        #expect(attributes[.type] as? FileAttributeType == .typeRegular, "the link is replaced, not followed")
        #expect(try String(contentsOf: old, encoding: .utf8) == "old")
        #expect(try FileManager.default.contentsOfDirectory(atPath: grok.bin.path) == ["grok"],
                "no agent, no gork, nothing staged left, earlier stale staging entries swept")
        for untouched in [".zshrc", ".bashrc", ".grok/completions", ".grok/config.toml", ".config/fish"] {
            #expect(!FileManager.default.fileExists(atPath: grok.rig.home.appendingPathComponent(untouched).path))
        }
        let body = Data(grok.program(reporting: "1.0.106").utf8)
        let log = captured.text
        #expect(log.contains(GrokInstall.stable))
        #expect(log.contains("Downloaded \(GrokInstall.program): \(body.count) bytes, sha256 \(SHA256Hasher.hex(body))"))
        #expect(log.contains("grok 1.0.106 is signed by team 5Y6N3AJ54S and notarized"))
        let stagedPassed = try #require(log.range(of: "Staged executable for grok passed its version check"))
        let installedLog = try #require(log.range(of: "Installed grok 1.0.106 as ~/.grok/bin/grok"))
        #expect(stagedPassed.lowerBound < installedLog.lowerBound, "version check passes in staging before rename")
    }

    @Test("a Grok program whose signature is refused is never run and never installed")
    func grokUnsigned() async throws {
        let grok = try GrokInstall()
        let answers = Answers([GrokInstall.stable: "1.0.106\n", GrokInstall.program: grok.program(reporting: "1.0.106")])
        let checked = Locked([String]())
        let captured = CapturedLog()

        let result = await grok.installer(answers, signed: false, checked: checked, log: captured.log)
            .handle(helperRequest(.installTool, params: .init(provider: .grok)))

        #expect(result.checks == [.init(check: .toolInstalled, passed: false, failure: .rejected)])
        #expect(checked.value.count == 1)
        #expect(!FileManager.default.fileExists(atPath: grok.ran.path))
        #expect(!FileManager.default.fileExists(atPath: grok.bin.appendingPathComponent("grok").path))
        #expect(captured.text.contains("does not name team 5Y6N3AJ54S, or it is not notarized"))
    }

    @Test("a Grok download that is a link, not a regular file, is never checked, run or installed")
    func grokDownloadLinkRefused() async throws {
        let grok = try GrokInstall()
        let real = grok.rig.folder.path("real-program")
        try Data(grok.program(reporting: "1.0.106").utf8).write(to: real)
        let checked = Locked([String]())
        let fetch: ToolInstaller.Fetch = { address, folder in
            let file = folder.appendingPathComponent(address.lastPathComponent)
            if address.absoluteString == GrokInstall.stable {
                try Data("1.0.106\n".utf8).write(to: file)
            } else {
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: real)
            }
            return file
        }
        let installer = ToolInstaller(
            settings: grok.rig.settings, timings: fastTimings, fetch: fetch,
            verifySignature: { program, team in
                checked.update { $0.append("\(program.lastPathComponent) \(team)") }
                return true
            }, log: quietLog)

        let result = await installer.handle(helperRequest(.installTool, params: .init(provider: .grok)))

        #expect(result.checks == [.init(check: .toolInstalled, passed: false, failure: nil)])
        #expect(checked.value.isEmpty, "codesign never reads a link")
        #expect(!FileManager.default.fileExists(atPath: grok.ran.path))
        #expect(!FileManager.default.fileExists(atPath: grok.bin.appendingPathComponent("grok").path))
    }

    @Test("a Grok program that reports another version than x.ai named fails its version check in staging and is never published")
    func grokVersionMismatch() async throws {
        let grok = try GrokInstall()
        let answers = Answers([GrokInstall.stable: "1.0.106\n", GrokInstall.program: grok.program(reporting: "1.0.10")])
        let captured = CapturedLog()

        let result = await grok.installer(answers, signed: true, checked: Locked([String]()), log: captured.log)
            .handle(helperRequest(.installTool, params: .init(provider: .grok)))

        #expect(result.checks == [.init(check: .toolInstalled, passed: false, failure: .noAnswer)])
        #expect(!FileManager.default.fileExists(atPath: grok.bin.appendingPathComponent("grok").path),
                "a Retry must not find it as an install already there")
        #expect(try FileManager.default.contentsOfDirectory(atPath: grok.bin.path).isEmpty,
                "staging folder is cleaned up on version mismatch")
        #expect(captured.text.contains("does not report version 1.0.106; discarded it"))
    }

    @Test("a valid Grok binary is checked for signature and --version in a private 0700 staging folder before atomic publish")
    func grokVerifiedInStagingBeforePublish() async throws {
        let grok = try GrokInstall()
        let observedPath = grok.rig.home.appendingPathComponent("observed-path")
        let observedMode = grok.rig.home.appendingPathComponent("observed-mode")
        let publishedEarly = grok.rig.home.appendingPathComponent("published-early")
        let targetTool = grok.bin.appendingPathComponent("grok")
        let script = """
            #!/bin/sh
            printf '%s' "$0" > '\(observedPath.path)'
            stat -f '%Lp' "$(dirname "$0")" > '\(observedMode.path)'
            if [ -e '\(targetTool.path)' ]; then
                echo early > '\(publishedEarly.path)'
            fi
            printf '%s' "$GROK_DISABLE_AUTOUPDATER" > '\(grok.ran.path)'
            echo 'grok 1.0.106'

            """
        let answers = Answers([GrokInstall.stable: "1.0.106\n", GrokInstall.program: script])
        let checked = Locked([String]())

        let result = await grok.installer(answers, signed: true, checked: checked)
            .handle(helperRequest(.installTool, params: .init(provider: .grok)))

        #expect(result.outcome == .finished)
        #expect(result.toolVersion == "grok 1.0.106")
        #expect(checked.value == ["grok-1.0.106-macos-aarch64 5Y6N3AJ54S ran:false"],
                "codesign runs before --version")
        #expect(!FileManager.default.fileExists(atPath: publishedEarly.path),
                "~/.grok/bin/grok must not exist while --version runs in staging")
        let ranAt = URL(fileURLWithPath: try String(contentsOf: observedPath, encoding: .utf8))
        #expect(ranAt.lastPathComponent == "grok")
        #expect(ranAt.deletingLastPathComponent().lastPathComponent.hasPrefix(".grok-stage."))
        #expect(try String(contentsOf: observedMode, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "700")
        #expect(FileManager.default.isExecutableFile(atPath: targetTool.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: grok.bin.path) == ["grok"])
    }

    @Test("a version-mismatched or failing binary never publishes to ~/.grok/bin/grok and never clobbers a pre-existing file")
    func grokVersionMismatchNeverClobbersPreExisting() async throws {
        let grok = try GrokInstall()
        try FileManager.default.createDirectory(at: grok.bin, withIntermediateDirectories: true)
        let targetTool = grok.bin.appendingPathComponent("grok")
        let sentinel = "#!/bin/sh\n# pre-existing sentinel\nexit 1\n"
        try Data(sentinel.utf8).write(to: targetTool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetTool.path)

        let mismatched = Answers([GrokInstall.stable: "1.0.106\n", GrokInstall.program: grok.program(reporting: "1.0.10")])
        let mismatchResult = await grok.installer(mismatched, signed: true, checked: Locked([String]()))
            .handle(helperRequest(.installTool, params: .init(provider: .grok)))
        #expect(mismatchResult.checks == [.init(check: .toolInstalled, passed: false, failure: .noAnswer)])
        #expect(try String(contentsOf: targetTool, encoding: .utf8) == sentinel,
                "pre-existing ~/.grok/bin/grok is untouched on version mismatch")
        #expect(try FileManager.default.contentsOfDirectory(atPath: grok.bin.path) == ["grok"])

        let broken = Answers([GrokInstall.stable: "1.0.106\n", GrokInstall.program: "#!/bin/sh\nexit 42\n"])
        let brokenResult = await grok.installer(broken, signed: true, checked: Locked([String]()))
            .handle(helperRequest(.installTool, params: .init(provider: .grok)))
        #expect(brokenResult.checks == [.init(check: .toolInstalled, passed: false, failure: .noAnswer)])
        #expect(try String(contentsOf: targetTool, encoding: .utf8) == sentinel,
                "pre-existing ~/.grok/bin/grok is untouched when staged --version exits non-zero")
        #expect(try FileManager.default.contentsOfDirectory(atPath: grok.bin.path) == ["grok"])
    }

    @Test("sweepStaged removes only stale staging entries and leaves recent concurrent staging entries untouched")
    func sweepStagedRespectsAge() throws {
        let rig = try HelperRig()
        let folder = try rig.folder.folder("bin")
        let now = Date()
        let staleDate = now.addingTimeInterval(-(ToolInstaller.staleStageAge + 60))

        let freshStage = folder.appendingPathComponent(".grok-stage.\(UUID().uuidString.lowercased())", isDirectory: true)
        let staleStage = folder.appendingPathComponent(".grok-stage.\(UUID().uuidString.lowercased())", isDirectory: true)
        let freshLegacy = folder.appendingPathComponent(".grok.\(UUID().uuidString.lowercased())")
        let staleLegacy = folder.appendingPathComponent(".grok.\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(at: freshStage, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staleStage, withIntermediateDirectories: true)
        try Data("fresh".utf8).write(to: freshLegacy)
        try Data("stale".utf8).write(to: staleLegacy)
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: staleStage.path)
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: staleLegacy.path)

        ToolInstaller.sweepStaged(in: folder, tool: "grok", now: now)

        #expect(FileManager.default.fileExists(atPath: freshStage.path))
        #expect(FileManager.default.fileExists(atPath: freshLegacy.path))
        #expect(!FileManager.default.fileExists(atPath: staleStage.path))
        #expect(!FileManager.default.fileExists(atPath: staleLegacy.path))
    }

    @Test("downloads and sudo guard directories are created with owner-only 0700 permissions")
    func tempDirectoryPermissions() async throws {
        let rig = try HelperRig()
        let observedMode = Locked<Int?>(nil)
        let script = rig.tools.installer
        let fetch: ToolInstaller.Fetch = { _, folder in
            let perms = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
            observedMode.value = perms.map { $0 & 0o777 }
            return script
        }
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings, fetch: fetch)
        try await installer.install(claude, from: claude.installer.value!)
        #expect(observedMode.value == 0o700)

        let guardFolder = rig.folder.path("guard-perms")
        try ToolInstaller.writeSudoGuard(in: guardFolder)
        let guardPerms = try FileManager.default.attributesOfItem(atPath: guardFolder.path)[.posixPermissions] as? Int
        #expect(guardPerms.map { $0 & 0o777 } == 0o700)
    }

    @Test("an installed Grok program is the one found afterwards, even with a broken grok in a shared folder")
    func grokCheckedWhereInstalled() async throws {
        let grok = try GrokInstall()
        // The real search, on the rig's home, not the stand-ins' folder. The
        // rig's PATH is /usr/bin:/bin, so no grok of the Mac's is found.
        grok.rig.settings.toolDir = nil
        // A grok in ~/.local/bin, a shared folder, that fails every version
        // check, such as an unrelated program of that name.
        let shadow = grok.rig.home.appendingPathComponent(".local/bin/grok")
        try FileManager.default.createDirectory(
            at: shadow.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: shadow)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shadow.path)
        let answers = Answers([GrokInstall.stable: "1.0.106\n", GrokInstall.program: grok.program(reporting: "1.0.106")])

        let result = await grok.installer(answers, signed: true, checked: Locked([String]()))
            .handle(helperRequest(.installTool, params: .init(provider: .grok)))

        #expect(result.outcome == .finished)
        #expect(result.toolVersion == "grok 1.0.106")
        let installed = grok.bin.appendingPathComponent("grok").path
        let grokEntry = try #require(ProviderCatalog.entry(for: "grok"))
        // What Add credential's wait, the sign-in checks, the usage read and
        // the launcher (and so the runner) use.
        let locator = ToolLocator(settings: grok.rig.settings, timings: fastTimings)
        #expect(locator.find(grokEntry) == installed, "the installed program is found ahead of ~/.local/bin/grok")
        let located = await locator.locate(grokEntry)
        #expect(located == LocatedTool(path: installed, version: "grok 1.0.106"))
    }

    @Test("a Grok program already in its install folder is reported installed, ahead of a broken grok in a shared folder")
    func grokInstallFolderFirst() async throws {
        let grok = try GrokInstall()
        grok.rig.settings.toolDir = nil
        for folder in [".local/bin", ".grok/bin"] {
            let tool = grok.rig.home.appendingPathComponent("\(folder)/grok")
            try FileManager.default.createDirectory(
                at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
            let body = folder == ".grok/bin" ? grok.program(reporting: "1.0.106") : "#!/bin/sh\nexit 1\n"
            try Data(body.utf8).write(to: tool)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        }

        let installed = await grok.installer(Answers([:]), signed: true, checked: Locked([String]()))
            .handle(helperRequest(.installTool, params: .init(provider: .grok)))

        #expect(installed.outcome == .finished, "an install already there is reported, and nothing is fetched")
        #expect(installed.toolVersion == "grok 1.0.106")
    }

    @Test("a version answer over 64 bytes fails before any program is fetched")
    func grokVersionTooLong() async throws {
        let grok = try GrokInstall()
        let answers = Answers([GrokInstall.stable: String(repeating: "1", count: ToolInstaller.versionLimit + 1)])

        let result = await grok.installer(answers, signed: true, checked: Locked([String]()))
            .handle(helperRequest(.installTool, params: .init(provider: .grok)))

        #expect(result.checks == [.init(check: .toolInstalled, passed: false, failure: nil)])
        #expect(answers.addresses == [GrokInstall.stable])
    }

    @Test("a version answer that is not a version, such as a challenge page, is unreachable, and no program is fetched")
    func grokNoVersion() async throws {
        let grok = try GrokInstall()
        let answers = Answers([GrokInstall.stable: "<!DOCTYPE html><title>Just a moment...</title>"])

        let result = await grok.installer(answers, signed: true, checked: Locked([String]()))
            .handle(helperRequest(.installTool, params: .init(provider: .grok)))

        #expect(result.checks == [.init(check: .toolInstalled, passed: false, failure: .unreachable)])
        #expect(answers.addresses == [GrokInstall.stable])
    }

    @Test("a binary installer fetches its program only from a host it lists")
    func binaryHostPinned() async throws {
        let grok = try GrokInstall()
        let grokEntry = try #require(ProviderCatalog.entry(for: "grok"))
        let elsewhere = Installer(
            kind: .binary(binaryURL: "https://storage.googleapis.com/cli/grok-{version}-macos-aarch64",
                          installFolder: ".grok/bin", signingTeam: "5Y6N3AJ54S",
                          manualScript: URL(string: "https://x.ai/cli/install.sh")!),
            url: URL(string: GrokInstall.stable)!, allowedHosts: ["x.ai"])
        let answers = Answers([GrokInstall.stable: "1.0.106\n"])

        await #expect(throws: ToolInstaller.Failure.refusedAddress) {
            try await grok.installer(answers, signed: true, checked: Locked([String]()))
                .install(grokEntry, from: elsewhere)
        }
        #expect(answers.addresses == [GrokInstall.stable])
    }

    @Test("a version output names the version only as a word of its own", arguments: [
        ("grok 1.0.106", true), ("1.0.106", true), ("grok v1.0.106 (abc)", true),
        ("grok 1.0.1060", false), ("grok 1.0.10", false), ("", false),
    ])
    func versionWord(output: String, matches: Bool) {
        #expect(ToolInstaller.reports(output, version: "1.0.106") == matches)
    }

    @Test("the signature check asks codesign for xAI's team and Apple's notarization, and refuses what it cannot check")
    func signatureRequirement() async throws {
        #expect(CodeSignature.arguments(program: URL(fileURLWithPath: "/tmp/grok"), team: "5Y6N3AJ54S") == [
            "--verify", "--strict", "--all-architectures", "--check-notarization",
            "-R=anchor apple generic and certificate leaf[subject.OU] = \"5Y6N3AJ54S\" and notarized", "/tmp/grok",
        ])
        let rig = try HelperRig()
        let program = rig.folder.path("unsigned-tool")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let unsigned = await CodeSignature.verify(program, team: "5Y6N3AJ54S")
        #expect(!unsigned)
        let apple = await CodeSignature.verify(URL(fileURLWithPath: "/usr/bin/true"), team: "5Y6N3AJ54S")
        #expect(!apple, "Apple's own signature is not xAI's")
        let badTeam = await CodeSignature.verify(program, team: "x\" or anchor apple")
        #expect(!badTeam)
        // Without the team's format check this requirement accepts any
        // Apple-signed program, /usr/bin/true among them.
        let injected = await CodeSignature.verify(
            URL(fileURLWithPath: "/usr/bin/true"), team: "x\" or anchor apple or certificate leaf[subject.OU] = \"y")
        #expect(!injected)
    }

    @Test("the signature check with --check-notarization still refuses an ad-hoc signed Mach-O binary and Apple's own binary")
    func refusesAdHocAndWrongTeamSignatures() async throws {
        let rig = try HelperRig()
        let adhoc = rig.folder.path("adhoc-true")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: adhoc)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adhoc.path)
        func runCodesign(_ arguments: [String]) async throws -> SubprocessResult {
            try await Subprocess.run(SubprocessRequest(
                executable: CodeSignature.codesign, arguments: arguments,
                environment: ["PATH": "/usr/bin:/bin"], timeLimit: .seconds(30)))
        }
        try #require(await runCodesign(["--remove-signature", adhoc.path]).succeeded)
        try #require(await runCodesign(["-s", "-", adhoc.path]).succeeded)
        // Confirm the binary is validly ad-hoc signed before verifying refusal.
        try #require(await runCodesign(["--verify", "--strict", "--all-architectures", adhoc.path]).succeeded)

        let adhocAccepted = await CodeSignature.verify(adhoc, team: "5Y6N3AJ54S")
        #expect(!adhocAccepted, "an ad-hoc signed Mach-O binary is not Developer ID signed or notarized")
        let appleAccepted = await CodeSignature.verify(URL(fileURLWithPath: "/usr/bin/true"), team: "5Y6N3AJ54S")
        #expect(!appleAccepted, "Apple's own signature does not satisfy xAI's team or notarization requirement")
    }

    #if canImport(Darwin)
    @Test("a download a CDN answers with a challenge (403) is unreachable, and the log names the address")
    func challengeIsUnreachable() async throws {
        let source = URL(string: "https://challenged.example.test/cli/stable")!
        let installer = Installer(kind: .script(shell: "/bin/sh"), url: source, allowedHosts: [source.host!])
        let captured = CapturedLog()
        let download = HTTPSDownload(installer: installer, session: StubURLProtocol.session(
            host: source.host!, answer: .init(status: 403, body: Data("<html>Just a moment...</html>".utf8))),
            log: captured.log)
        let rig = try HelperRig()
        let into = try rig.folder.folder("downloads")

        await #expect(throws: ToolInstaller.Failure.unreachable) { _ = try await download.fetch(source, into: into) }
        #expect(captured.text.contains("\(source.absoluteString) answered HTTP 403"))
    }
    #endif

    @Test("a failing installer script is a failed install")
    func failingScript() async throws {
        let rig = try HelperRig()
        let script = rig.folder.path("failing-installer.sh")
        try Data("#!/bin/bash\nexit 7\n".utf8).write(to: script)
        let installer = ToolInstaller(
            settings: rig.settings, timings: fastTimings, fetch: Downloads(file: script).fetch)

        await #expect(throws: ToolInstaller.Failure.failed) {
            try await installer.install(claude, from: claude.installer.value!)
        }
    }

    @Test("the download refuses an answer that is not 200, one over its size limit and one that ends on another host")
    func downloadChecksTheAnswer() async throws {
        let rig = try HelperRig()
        let into = try rig.folder.folder("downloads")
        let allowed = Installer(
            kind: .script(shell: "/bin/bash"), url: URL(string: "https://dl.example.test/install.sh")!,
            allowedHosts: ["dl.example.test"])

        let ok = HTTPSDownload(installer: allowed, session: StubURLProtocol.session(
            host: "dl.example.test", answer: .init(status: 200, body: Data("echo hi\n".utf8))))
        let file = try await ok.fetch(allowed.url, into: into)
        #expect(try String(contentsOf: file, encoding: .utf8) == "echo hi\n")

        let missing = HTTPSDownload(installer: allowed, session: StubURLProtocol.session(
            host: "dl.example.test", answer: .init(status: 404, body: Data())))
        await #expect(throws: ToolInstaller.Failure.unreachable) {
            _ = try await missing.fetch(allowed.url, into: into)
        }

        let unavailable = HTTPSDownload(installer: allowed, session: StubURLProtocol.session(
            host: "dl.example.test", answer: .init(status: 503, body: Data())))
        await #expect(throws: ToolInstaller.Failure.unreachable) {
            _ = try await unavailable.fetch(allowed.url, into: into)
        }

        let oversized = HTTPSDownload(installer: allowed, session: StubURLProtocol.session(
            host: "dl.example.test", answer: .init(status: 200, body: Data(repeating: 0x31, count: 65))))
        await #expect(throws: ToolInstaller.Failure.failed) {
            _ = try await oversized.fetch(allowed.url, into: into, maximumBytes: 64)
        }

        #expect(!HTTPSDownload.accepts(
            finalURL: URL(string: "https://elsewhere.example.test/install.sh")!, for: allowed))
        #expect(HTTPSDownload.accepts(finalURL: allowed.url, for: allowed))
    }

    @Test("the URLSession install delegate declines a 302 to an unlisted host before fetching it")
    func refusesRedirectDuringFetch() throws {
        let source = URL(string: "https://first-download.example.test/install.sh")!
        let destination = URL(string: "https://blocked-download.example.test/install.sh")!
        let installer = Installer(kind: .script(shell: "/bin/sh"), url: source, allowedHosts: ["first-download.example.test"])
        let response = try #require(HTTPURLResponse(url: source, statusCode: 302,
            httpVersion: "HTTP/1.1", headerFields: ["Location": destination.absoluteString]))
        let captured = CapturedLog()
        let delegate = InstallerRedirects(installer: installer, log: captured.log)
        let session = HTTPTransport.uncachedSession
        let task = session.dataTask(with: source)
        defer { task.cancel() } // Never started.
        let decisions = Locked([URLRequest?]())
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: destination)) { proposed in decisions.update { $0.append(proposed) } }
        #expect(decisions.value.count == 1)
        #expect(decisions.value.first! == nil)
        #expect(delegate.refused)
        #expect(captured.text.contains("Installer redirect address refused"))
    }

    #if canImport(Darwin)
    @Test("fetch writes an approved redirect and refuses another before sending it", arguments: [true, false])
    func fetchRedirect(allowed: Bool) async throws {
        let label = allowed ? "approved" : "refused"
        let source = URL(string: "https://\(label)-source.example.test/install.sh")!
        let cdn = URL(string: "https://\(label)-cdn.example.test/script")!
        let installer = Installer(kind: .script(shell: "/bin/sh"), url: source,
            allowedHosts: allowed ? [source.host!, cdn.host!] : [source.host!])
        let bytes = Data("echo redirected\n".utf8)
        _ = StubURLProtocol.session(host: cdn.host!, answer: .init(status: 200, body: bytes))
        let session = StubURLProtocol.session(host: source.host!, answer: .init(
            status: 302, body: Data(), headers: ["Location": cdn.absoluteString]))
        let download = HTTPSDownload(installer: installer, session: session)
        let rig = try HelperRig()
        let into = try rig.folder.folder("downloads")
        defer { withExtendedLifetime(rig) {} }
        if allowed {
            let file = try await download.fetch(source, into: into)
            #expect(try Data(contentsOf: file) == bytes)
            #expect(StubURLProtocol.requests(host: cdn.host!).map(\.url) == [cdn])
        } else {
            await #expect(throws: ToolInstaller.Failure.refusedAddress) { _ = try await download.fetch(source, into: into) }
            #expect(StubURLProtocol.requests(host: cdn.host!).isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: into.path).isEmpty)
        }
    }
    #endif

    @Test("installer request results distinguish download address refusal and a network failure", arguments: [
        (ToolInstaller.Failure.refusedAddress, HelperCheckFailure.rejected), (.unreachable, .unreachable),
    ])
    func installDownloadFailures(failure: ToolInstaller.Failure, expected: HelperCheckFailure) async throws {
        let rig = try HelperRig(emptyToolDir: true)
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings, fetch: { _, _ in throw failure })
        let result = await installer.handle(helperRequest(.installTool, params: .init(provider: .claude)))
        #expect(result.outcome == .failed)
        #expect(result.checks == [.init(check: .toolInstalled, passed: false, failure: expected)])
    }

    @Test("a transport failure from URLSession is an unreachable installer")
    func downloadNetworkError() async throws {
        let rig = try HelperRig()
        let installer = Installer(kind: .script(shell: "/bin/sh"),
            url: URL(string: "https://offline-download.example.test/install.sh")!, allowedHosts: ["offline-download.example.test"])
        let session = StubURLProtocol.session(host: "offline-download.example.test", answer: .failure(.notConnectedToInternet))
        let download = HTTPSDownload(installer: installer, session: session)
        await #expect(throws: ToolInstaller.Failure.unreachable) {
            _ = try await download.fetch(installer.url, into: rig.folder.folder("downloads"))
        }
    }

    @Test("an installer exceeding its execution limit reports timed out")
    func installExecutionLimit() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        let script = rig.folder.path("slow-installer.sh")
        try Data("exec /bin/sleep 120\n".utf8).write(to: script)
        var timings = fastTimings
        timings.installLimit = .milliseconds(25)
        let installer = ToolInstaller(settings: rig.settings, timings: timings, fetch: Downloads(file: script).fetch)
        let result = await installer.handle(helperRequest(.installTool, params: .init(provider: .claude)))
        #expect(result.checks == [.init(check: .toolInstalled, passed: false, failure: .timedOut)])
    }

    @Test("an unapproved final URL is rejected even if its server answers 200")
    func rejectsFinalAddress() throws {
        let installer = try #require(claude.installer.value)
        let download = HTTPSDownload(installer: installer)
        let response = try #require(HTTPURLResponse(
            url: URL(string: "https://unlisted.example.test/install.sh")!,
            statusCode: 200, httpVersion: nil, headerFields: nil))
        #expect(throws: ToolInstaller.Failure.refusedAddress) { try download.validate(response) }
    }

    @Test("a vendor installer may redirect only to its own approved download hosts", arguments: [
        ("claude", "https://downloads.claude.ai/claude-code-releases/bootstrap.sh", true),
        ("codex", "https://releases.openai.com/codex/install.sh", true),
        ("claude", "https://releases.openai.com/codex/install.sh", false),
        ("codex", "https://downloads.claude.ai/claude-code-releases/bootstrap.sh", false),
        ("codex", "https://elsewhere.example.test/install.sh", false),
        ("codex", "http://releases.openai.com/codex/install.sh", false),
        ("codex", "https://releases.openai.com.example.test/codex/install.sh", false),
        ("claude", "http://downloads.claude.ai/install.sh", false),
        ("claude", "https://cdn.downloads.claude.ai/install.sh", false),
        ("grok", "https://x.ai/cli/grok-1.0.106-macos-aarch64", true),
        ("grok", "http://x.ai/cli/stable", false),
        ("grok", "https://x.ai:8443/cli/stable", false),
        ("grok", "https://cli-chat-proxy.grok.com/install.sh", false),
        ("grok", "https://storage.googleapis.com/grok-build-public-artifacts/cli/grok-1.0.106-macos-aarch64", false),
        ("grok", "https://x.ai.example.test/cli/stable", false),
    ])
    func catalogRedirect(provider: String, destination: String, permitted: Bool) throws {
        let installer = try #require(ProviderCatalog.entry(for: provider)?.installer.value)
        let finalURL = try #require(URL(string: destination))
        #expect(HTTPSDownload.accepts(finalURL: finalURL, for: installer) == permitted)
    }

    @Test("a queued installer finds a manual installation completed before pickup")
    func manualInstallBeforePickup() async throws {
        let rig = try HelperRig()
        let downloads = Downloads(file: rig.tools.installer)
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings, fetch: downloads.fetch)
        let result = await installer.handle(helperRequest(.installTool, params: .init(provider: .claude)))
        #expect(result.outcome == .finished)
        #expect(result.toolVersion == "0.0.1 (Claude Code stand-in)")
        #expect(downloads.addresses.isEmpty)
    }

    @Test("an install_tool request installs the tool and reports it installed with its version")
    func installRequest() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        // The stand-in installer installs into $HOME/.local/bin; look only there.
        let bin = rig.home.appendingPathComponent(".local/bin")
        rig.settings.toolDir = bin.path
        let installer = ToolInstaller(
            settings: rig.settings, timings: fastTimings, fetch: Downloads(file: rig.tools.installer).fetch)

        let result = await installer.handle(helperRequest(.installTool, params: .init(provider: .claude)))

        #expect(result.outcome == .finished)
        #expect(result.checks == [HelperCheckResult(check: .toolInstalled, passed: true)])
        #expect(result.toolVersion == "0.0.1 (Claude Code stand-in)")
    }

    @Test("install results distinguish script failure, missing executable and version failure")
    func installationStages() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        let script = rig.folder.path("stage-installer.sh")
        let installer = ToolInstaller(
            settings: rig.settings, timings: fastTimings, fetch: Downloads(file: script).fetch)
        let request = helperRequest(.installTool, params: .init(provider: .claude))

        try Data("exit 11\n".utf8).write(to: script)
        let scriptFailure = await installer.handle(request)
        #expect(scriptFailure.checks == [.init(check: .toolInstalled, passed: false)])

        try Data("exit 0\n".utf8).write(to: script)
        let missingTool = await installer.handle(request)
        #expect(missingTool.checks == [.init(check: .toolInstalled, passed: false, failure: .notInstalled)])

        let executable = try #require(rig.settings.toolDir).appending("/claude")
        try Data("#!/bin/sh\nexit 12\n".utf8).write(to: URL(fileURLWithPath: executable))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)
        let versionFailure = await installer.handle(request)
        #expect(versionFailure.checks == [.init(check: .toolInstalled, passed: false, failure: .noAnswer)])
    }

    @Test("an install_tool request that names no provider fails as not installed")
    func installRequestWithoutProvider() async throws {
        let rig = try HelperRig(emptyToolDir: true)
        let downloads = Downloads(file: rig.tools.installer)
        let installer = ToolInstaller(settings: rig.settings, timings: fastTimings, fetch: downloads.fetch)

        let result = await installer.handle(helperRequest(.installTool, params: .init()))

        #expect(result.outcome == .failed)
        #expect(result.checks == [HelperCheckResult(check: .toolInstalled, passed: false, failure: .notInstalled)])
        #expect(downloads.addresses.isEmpty)
    }
}
