#if LEVERAGE_NATIVE_CANDIDATE && os(macOS)
import Foundation
import Testing
@testable import LeverageAppServices

@Suite("Installed beta host files")
struct InstalledBetaHostFilesTests {
    @Test("A frozen login keeps its private settings and safe relative links; the runtime never receives them")
    func copyKnownLogin() throws {
        let fm = FileManager.default, root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("old"), support = root.appendingPathComponent("candidate")
        let login = BetaLogin(id: UUID(), workspace_id: UUID()), id = login.id.uuidString.lowercased()
        let accounts = source.appendingPathComponent("accounts"), old = accounts.appendingPathComponent(id)
        let selected = InstalledBetaImport(source: source, directory: support.appendingPathComponent("runtime-import"))
        let generation = String(repeating: "a", count: 64)
        try fm.createDirectory(at: selected.directory, withIntermediateDirectories: true)
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        try fm.createDirectory(at: accounts.appendingPathComponent(UUID().uuidString.lowercased()), withIntermediateDirectories: true)
        try Data(login.workspace_id.uuidString.lowercased().utf8).write(to: old.appendingPathComponent(".leverage-workspace"))
        let bytes = Data("disposable login settings".utf8)
        try bytes.write(to: old.appendingPathComponent("settings"))
        try fm.createSymbolicLink(atPath: old.appendingPathComponent("alias").path, withDestinationPath: "/private/outside")
        let host = InstalledBetaHostFiles(selected, generation: generation)
        #expect(throws: ImportFailure.self) { try host.stage(logins: [login]) }
        try fm.removeItem(at: old.appendingPathComponent("alias"))
        try fm.createSymbolicLink(atPath: old.appendingPathComponent("alias").path, withDestinationPath: "missing")
        #expect(throws: ImportFailure.self) { try host.stage(logins: [login]) }
        try fm.removeItem(at: old.appendingPathComponent("alias"))
        try fm.createSymbolicLink(atPath: old.appendingPathComponent("alias").path, withDestinationPath: "settings")
        try host.stage(logins: [login])
        #expect(!fm.fileExists(atPath: support.appendingPathComponent("accounts").path))
        let staged = selected.directory.appendingPathComponent("host-" + generation + "/accounts")
        let held = root.appendingPathComponent("held")
        try fm.moveItem(at: staged, to: held)
        #expect(throws: ImportFailure.self) { try host.install() }
        try fm.moveItem(at: held, to: staged)

        try host.install()
        try host.install()
        let installed = support.appendingPathComponent("accounts/" + id)
        #expect(try Data(contentsOf: installed.appendingPathComponent("alias")) == bytes)
        #expect(try fm.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path).filter { !$0.hasPrefix(".") } == [id])
        #expect(!fm.fileExists(atPath: selected.input.appendingPathComponent("accounts").path))
        try Data("new settings".utf8).write(to: installed.appendingPathComponent("settings"))
        #expect(try Data(contentsOf: old.appendingPathComponent("settings")) == bytes)
    }
}
#endif
