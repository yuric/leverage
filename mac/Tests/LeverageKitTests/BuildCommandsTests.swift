import Foundation
import LeverageKit
import Testing

@Suite("Build commands and run summaries (FR-216, FR-218)")
struct BuildCommandsTests {
    @Test("Older briefings give no commands or permission to write summaries")
    func briefing() throws {
        let old = """
            {"hash":"sample","versions":{"rule_version_ids":[],"brief_version":0,"role_file_version":null,
            "contract_version":1},"rules":[],"brief":[],"role_file":null,
            "contract":{"contract_version":1,"title":"Test","criteria":[],"actions":[]},"answers":[]}
            """
        let decoder = LeverageJSON.decoder()
        let legacy = try decoder.decode(Briefing.self, from: Data(old.utf8))
        #expect(!legacy.buildCommandsEnabled)
        #expect(legacy.buildCommands.isEmpty)
        let current = old.dropLast() + #","build_commands":["make test","pytest"],"build_commands_enabled":true}"#
        let briefing = try decoder.decode(Briefing.self, from: Data(current.utf8))
        #expect(briefing.buildCommandsEnabled)
        #expect(briefing.buildCommands == ["make test", "pytest"])
        #expect(try decoder.decode(Briefing.self, from: JSONEncoder().encode(briefing)) == briefing)
    }

    @Test("The project read distinguishes unavailable commands from an empty list")
    func project() throws {
        let project = Project(id: UUID(), name: "Project", goal: "", briefVersion: 1)
        let data = try JSONEncoder().encode(project)
        let decoder = LeverageJSON.decoder()
        #expect(try decoder.decode(Project.self, from: data).buildCommands == nil)
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields["build_commands"] = []
        let enabled = try JSONSerialization.data(withJSONObject: fields)
        #expect(try decoder.decode(Project.self, from: enabled).buildCommands == [])
    }

    @Test("Only a complete, prefixed note decodes as a ready to commit summary")
    func summary() throws {
        let summary = ReadyToCommit(
            added: ["file\nname", "test\u{202E}\u{E0001}"], changed: ["sub/file"], removed: ["old"], incomplete: ["Time limit"],
            checks: [.init(command: "make", line: "make test", exitStatus: 0),
                     .init(command: "pytest", line: nil, exitStatus: nil)],
            evidence: ["Checked the output"], message: "Title\n\nTask")
        let note = try #require(summary.note())
        #expect(note.hasPrefix("Ready to commit\n"))
        #expect(!note.contains("file\nname"))
        #expect(!note.contains("\u{202E}"))
        #expect(!note.contains("\u{E0001}"))
        #expect(note.contains("ignored files"))
        #expect(note.contains("tool reported"))
        #expect(ReadyToCommit.parse(note) == summary)
        #expect(ReadyToCommit.parse(note + String(repeating: " ", count: TranscriptEntry.maximumTextLength)) == nil)
        #expect(ReadyToCommit.parse(String(note.dropLast())) == nil)
        #expect(ReadyToCommit.parse("Earlier entry\n" + note) == nil)
        #expect(ReadyToCommit.parse(nil) == nil)
    }
}
