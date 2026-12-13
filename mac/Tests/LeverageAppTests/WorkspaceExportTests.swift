import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

@Suite("Workspace export")
struct WorkspaceExportTests {
    static let bearer = "lvo_made-up-export-bearer"

    static let sample = WorkspaceExport(
        exportedAt: "2026-11-30T14:05:00Z", asOfSeq: 12,
        projects: [
            ExportProject(
                id: "00000000-0000-4000-8000-000000000901", name: "Made-up garden project", goal: "Grow made-up beans.",
                imaginarium: false, createdAt: "2026-01-01T00:00:00Z",
                brief: [ExportBriefEntry(kind: "rule", text: "Keep the made-up pages plain.")],
                buildCommands: ["swift test", "npm run lint"])
        ],
        tasks: [
            ExportTask(
                id: "00000000-0000-4000-8000-000000000902", projectID: "00000000-0000-4000-8000-000000000901",
                title: "Plant made-up beans", details: "Dig a made-up trench.", workReference: "~/work/made-up",
                state: "in_review", priority: "high", round: 1, imaginariumEntryID: nil,
                createdAt: "2026-01-01T00:00:00Z", updatedAt: "2026-01-02T00:00:00Z",
                criteria: [
                    ExportCriterion(
                        position: 1, kind: "build", text: "The made-up trench is dug.", state: "passed",
                        passedAt: "2026-01-02T00:00:00Z",
                        evidence: [ExportEvidence(kind: "note", value: "Trench measured.", createdAt: "2026-01-02T00:00:00Z")])
                ],
                actions: [ExportAction(position: 1, kind: "publish", description: "Post a made-up photo.", state: "contracted")],
                questions: [
                    ExportQuestion(
                        text: "Which made-up bean?", assumption: nil, blocking: true, outcome: "answered",
                        answer: "Runner beans.", basis: "owner", askedBy: "Made-up builder",
                        askedAt: "2026-01-01T01:00:00Z", answeredAt: "2026-01-01T02:00:00Z")
                ],
                comments: [
                    ExportComment(
                        authorKind: "owner", author: "Owner", text: "Mind the made-up frost.",
                        createdAt: "2026-01-01T03:00:00Z")
                ],
                reviews: [
                    ExportReview(
                        round: 1, handoffNote: "Trench is ready for the made-up review.", reviewer: "Made-up reviewer",
                        verdict: "passed", notes: "Looks right.", createdAt: "2026-01-02T01:00:00Z")
                ],
                timeline: [ExportEvent(seq: 1, at: "2026-01-01T00:00:00Z", type: "task.created", actorKind: "owner", actor: "Owner")]),
            ExportTask(
                id: "00000000-0000-4000-8000-000000000903", projectID: nil, title: "Loose made-up errand",
                details: "", workReference: nil, state: "ideas", priority: "low", round: 0, imaginariumEntryID: nil,
                createdAt: "2026-01-01T00:00:00Z", updatedAt: "2026-01-01T00:00:00Z", criteria: [], actions: [],
                questions: [], comments: [], reviews: [], timeline: []),
        ],
        deletedProjects: 1, deletedTasks: 2)

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "export-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? Int ?? -1) & 0o777
    }

    private let date = Date(timeIntervalSince1970: 1_796_047_500)
    private let utc = TimeZone(identifier: "UTC")!

    @Test("the writer makes a private folder with two private files")
    func writesPrivateFolder() throws {
        let parent = try scratch()
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = try WorkspaceExportWriter.write(Self.sample, into: parent, at: date, timeZone: utc)
        #expect(folder.lastPathComponent == "Leverage export 2026-11-30 1405")
        #expect(try permissions(folder) == 0o700)
        for name in ["workspace.json", "workspace.md"] {
            #expect(try permissions(folder.appending(path: name)) == 0o600)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        #expect(names == ["Leverage export 2026-11-30 1405"])
    }

    @Test("workspace.json round-trips, with exactly the contract's keys, and keeps null fields")
    func jsonRoundTrips() throws {
        let parent = try scratch()
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = try WorkspaceExportWriter.write(Self.sample, into: parent, at: date, timeZone: utc)
        let data = try Data(contentsOf: folder.appending(path: "workspace.json"))
        #expect(try JSONDecoder().decode(WorkspaceExport.self, from: data) == Self.sample)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == Set(WorkspaceExport.contractKeys))
        #expect(object["exported_at"] as? String == "2026-11-30T14:05:00Z")
        let tasks = try #require(object["tasks"] as? [[String: Any]])
        #expect(tasks[1]["project_id"] is NSNull)
        #expect(tasks[1]["work_reference"] is NSNull)
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(text.contains("\"work_reference\" : \"~/work/made-up\""))
    }

    @Test("Run summaries survive JSON export and cannot add Markdown through file names or evidence")
    func commitSummaries() throws {
        let summary = ReadyToCommit(
            added: ["bad\n# heading", "![untrusted](file)"], changed: [], removed: [], incomplete: ["Stopped early"],
            checks: [.init(command: "pytest", line: nil, exitStatus: nil)],
            evidence: ["A claim\n```\n# injected"], message: "Suggested\n\nTask")
        let note = try #require(summary.note())
        var fields = try #require(JSONSerialization.jsonObject(with: WorkspaceExportWriter.jsonData(Self.sample))
            as? [String: Any])
        var tasks = try #require(fields["tasks"] as? [[String: Any]])
        tasks[0]["commit_summaries"] = [note]
        fields["tasks"] = tasks
        let export = try LeverageJSON.decoder().decode(WorkspaceExport.self, from: JSONSerialization.data(withJSONObject: fields))
        let data = try WorkspaceExportWriter.jsonData(export)
        let encoded = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let written = try #require(encoded["tasks"] as? [[String: Any]])
        #expect(written[0]["commit_summaries"] as? [String] == [note])
        #expect(written[1]["commit_summaries"] == nil)
        let markdown = WorkspaceExportMarkdown.render(export)
        #expect(markdown.contains(#"bad\u000A# heading"#))
        #expect(markdown.contains("\n    Added  ![untrusted](file)"))
        #expect(markdown.contains("\n    # injected"))
        #expect(markdown.contains("Stopped early"))
        #expect(markdown.contains("pytest · not shown"))
        #expect(markdown.contains("Suggested"))
        #expect(!markdown.contains("\n# injected"))
    }

    @Test func aLegacyVersionOneExportKeepsItsOriginalShape() throws {
        let original = Data("""
        {"format":"leverage-workspace-export","format_version":1,"exported_at":"2026-01-01T00:00:00Z","as_of_seq":3,
         "projects":[],"tasks":[{"id":"task","title":"A legacy task","details":"Earlier work","state":"done",
         "priority":"normal","round":1,"created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:00:00Z",
         "criteria":[],"actions":[],"questions":[],"comments":[],"reviews":[],"timeline":[],
         "project_id":null,"work_reference":null,"imaginarium_entry_id":null}],
         "deleted_projects":0,"deleted_tasks":0}
        """.utf8)
        let export = try LeverageJSON.decoder().decode(WorkspaceExport.self, from: original)
        #expect(export.formatVersion == 1)
        let decoder = JSONDecoder()
        let expected = try decoder.decode(JSONValue.self, from: original)
        let written = try decoder.decode(JSONValue.self, from: WorkspaceExportWriter.jsonData(export))
        #expect(expected == written)
        #expect(WorkspaceExportMarkdown.render(export).contains("A legacy task"))
    }

    @Test("a hosted app's address and grant reach workspace.json and workspace.md, and other actions write null")
    func hostedAppAddressAndGrant() throws {
        let address = "https://made-up-garden-7k2q.apps.example"
        let grant = "grant_abcdefghijklmnopqrstuvwxyz"
        let base = Self.sample.tasks[0]
        let task = ExportTask(
            id: base.id, projectID: base.projectID, title: base.title, details: base.details,
            workReference: base.workReference, state: "done", priority: base.priority, round: base.round,
            imaginariumEntryID: nil, createdAt: base.createdAt, updatedAt: base.updatedAt, criteria: [],
            actions: [
                ExportAction(
                    position: 1, kind: "deploy", description: "Deploy the made-up garden app.", state: "done",
                    appAddress: address, grantID: grant),
                ExportAction(position: 2, kind: "publish", description: "Post a made-up photo.", state: "contracted"),
            ],
            questions: [], comments: [], reviews: [], timeline: [])
        let export = WorkspaceExport(
            exportedAt: Self.sample.exportedAt, asOfSeq: 2, projects: Self.sample.projects, tasks: [task],
            deletedProjects: 0, deletedTasks: 0)

        let data = try WorkspaceExportWriter.jsonData(export)
        #expect(try LeverageJSON.decoder().decode(WorkspaceExport.self, from: data) == export)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["format_version"] as? Int == 3)
        let tasks = try #require(object["tasks"] as? [[String: Any]])
        let actions = try #require(tasks.first?["actions"] as? [[String: Any]])
        #expect(actions[0]["app_address"] as? String == address)
        #expect(actions[0]["grant_id"] as? String == grant)
        #expect(actions[1]["app_address"] is NSNull)
        #expect(actions[1]["grant_id"] is NSNull)
        #expect(Set(actions[0].keys) == ["position", "kind", "description", "state", "app_address", "grant_id"])

        let markdown = WorkspaceExportMarkdown.render(export)
        #expect(markdown.contains(
            "- Deploy: Deploy the made-up garden app. (Done)\n    - App address: \(address)\n    - Push grant: \(grant)"))
        #expect(markdown.contains("- Publish: Post a made-up photo. (Contracted)\n"))
    }

    @Test func aVersionTwoExportKeepsItsActionsOriginalShape() throws {
        let original = Data("""
        {"format":"leverage-workspace-export","format_version":2,"exported_at":"2026-01-01T00:00:00Z","as_of_seq":3,
         "projects":[],"tasks":[{"id":"task","title":"A version two task","details":"Earlier work","state":"done",
         "priority":"normal","round":1,"created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:00:00Z",
         "criteria":[],"actions":[{"position":1,"kind":"deploy","description":"Deploy a made-up app.","state":"done"}],
         "questions":[],"comments":[],"reviews":[],"timeline":[],
         "project_id":null,"work_reference":null,"imaginarium_entry_id":null,"delegate_seat_id":null,
         "delegate_name":null,"tags":[],"label_ids":[]}],
         "labels":[],"views":[],"chat":[],"deleted_projects":0,"deleted_tasks":0}
        """.utf8)
        let export = try LeverageJSON.decoder().decode(WorkspaceExport.self, from: original)
        #expect(export.formatVersion == 2)
        #expect(export.tasks.first?.actions.first?.appAddress == nil)
        let decoder = JSONDecoder()
        let expected = try decoder.decode(JSONValue.self, from: original)
        let written = try decoder.decode(JSONValue.self, from: WorkspaceExportWriter.jsonData(export))
        #expect(expected == written)
        #expect(!WorkspaceExportMarkdown.render(export).contains("App address"))
    }

    @Test func aVersionThreeExportWhoseActionLacksTheHostedFieldsIsRefused() throws {
        var object = try #require(
            JSONSerialization.jsonObject(with: WorkspaceExportWriter.jsonData(Self.sample)) as? [String: Any])
        var tasks = try #require(object["tasks"] as? [[String: Any]])
        var actions = try #require(tasks[0]["actions"] as? [[String: Any]])
        #expect(actions[0]["grant_id"] is NSNull)
        actions[0].removeValue(forKey: "app_address")
        actions[0].removeValue(forKey: "grant_id")
        tasks[0]["actions"] = actions
        object["tasks"] = tasks
        let wire = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: DecodingError.self) { try LeverageJSON.decoder().decode(WorkspaceExport.self, from: wire) }
    }

    @Test("JSON and Markdown preserve active labels, view settings, tag evidence, delegation and retained chat")
    func directingContent() throws {
        var object = try #require(JSONSerialization.jsonObject(with: WorkspaceExportWriter.jsonData(Self.sample)) as? [String: Any])
        var tasks = try #require(object["tasks"] as? [[String: Any]])
        let id = try #require(tasks.first?["id"] as? String)
        let stamp = "2026-10-01T13:25:42.123456Z"
        let label = "ab000000-0000-4000-8000-000000000021"
        let agent = "00000000-0000-4000-8000-000000000022"
        let silentAgent = "00000000-0000-4000-8000-000000000024"
        let removedLabel = "ab000000-0000-4000-8000-000000000025"
        tasks[0]["delegate_seat_id"] = agent
        tasks[0]["label_ids"] = [label]
        tasks[0]["tags"] = [[
            "id": "00000000-0000-4000-8000-000000000023", "task_id": id, "kind": "warning",
            "target_task_id": NSNull(), "statement": "Check the orchard", "state": "resolved", "revision": 2,
            "resolution_source": "holder", "resolution_evidence": ["kind": "note", "value": "Orchard checked"],
            "resolution_event_id": NSNull(), "downgrade_reason": NSNull(), "added_by_kind": "owner",
            "added_by_seat_id": NSNull(), "added_at": stamp,
        ]]
        object["tasks"] = tasks
        object["labels"] = [["id": label, "name": "Orchard", "colour": "green"]]
        object["views"] = [[
            "id": UUID().uuidString, "name": "Orchard work", "position": 4,
            "filters": ["label_ids": [label, removedLabel], "agent_ids": [silentAgent],
                        "delegate_seat_ids": [silentAgent, NSNull()]],
            "layout": "list", "grouping": "label", "sorting": "spend", "default_key": NSNull(),
            "missing_label_ids": [removedLabel], "filter_agents": [["id": silentAgent, "name": "Silent grower"]],
        ]]
        object["chat"] = [[
            "id": UUID().uuidString, "author_kind": "seat", "author_seat_id": agent, "author_name": "Made-up grower",
            "created_at": stamp, "text": "Keep this orchard message", "task_id": id,
        ]]
        let wire = try JSONSerialization.data(withJSONObject: object)
        let export = try LeverageJSON.decoder().decode(WorkspaceExport.self, from: wire)
        let json = try #require(JSONSerialization.jsonObject(with: WorkspaceExportWriter.jsonData(export)) as? [String: Any])
        let rows = try #require(json["tasks"] as? [[String: Any]])
        let labels = try #require(json["labels"] as? [[String: Any]])
        #expect(json["format_version"] as? Int == 3)
        let views = try #require(json["views"] as? [[String: Any]])
        #expect(views.first?["missing_label_ids"] as? [String] == [removedLabel])
        #expect(views.first?["filter_agents"] as? [[String: String]] == [["id": silentAgent, "name": "Silent grower"]])
        #expect(labels.first?["id"] as? String == label)
        #expect(rows[0]["label_ids"] as? [String] == [label])
        let tags = try #require(rows[0]["tags"] as? [[String: Any]])
        #expect(tags[0]["added_at"] as? String == stamp)
        #expect(tags[0]["target_task_id"] is NSNull)
        #expect(rows[0]["delegate_seat_id"] as? String == agent)
        #expect(rows[0]["delegate_name"] as? String == agent)
        #expect(rows[1]["delegate_name"] is NSNull)
        let markdown = WorkspaceExportMarkdown.render(export)
        #expect(markdown.contains("Agents: Silent grower"))
        #expect(markdown.contains("Delegate: Silent grower, No delegate"))
        #expect(markdown.contains("Removed labels: \(removedLabel)"))
        #expect(!markdown.contains(silentAgent))
        for value in ["Orchard", "green", "Orchard work", "Check the orchard", "Orchard checked",
                      "Made-up grower", "Keep this orchard message", agent, stamp] {
            #expect(markdown.localizedCaseInsensitiveContains(value))
        }
    }

    @Test("a second export in the same minute gets its own folder")
    func distinctFolders() throws {
        let parent = try scratch()
        defer { try? FileManager.default.removeItem(at: parent) }
        let first = try WorkspaceExportWriter.write(Self.sample, into: parent, at: date, timeZone: utc)
        let second = try WorkspaceExportWriter.write(Self.sample, into: parent, at: date, timeZone: utc)
        let third = try WorkspaceExportWriter.write(Self.sample, into: parent, at: date, timeZone: utc)
        #expect(second.lastPathComponent == first.lastPathComponent + " 2")
        #expect(third.lastPathComponent == first.lastPathComponent + " 3")
    }

    @Test("a failed write leaves nothing behind")
    func failureCleansUp() throws {
        let parent = try scratch()
        defer { try? FileManager.default.removeItem(at: parent) }
        let missing = parent.appending(path: "not-here")
        #expect(throws: (any Error).self) {
            try WorkspaceExportWriter.write(Self.sample, into: missing, at: date, timeZone: utc)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
    }

    @Test("the Markdown names the work in plain words and carries the privacy paragraph")
    func markdownContent() {
        let text = WorkspaceExportMarkdown.render(Self.sample)
        for expected in [
            "Made-up garden project", "Grow made-up beans.", "Keep the made-up pages plain.", "Plant made-up beans",
            "Dig a made-up trench.", "State: In review", "- [x] The made-up trench is dug.", "Trench measured.",
            "Post a made-up photo.", "Which made-up bean?", "Runner beans.", "Mind the made-up frost.",
            "Trench is ready for the made-up review.", "Looks right.", "Task created", "Loose made-up errand",
            "Build commands", "swift test", "npm run lint",
            "Tasks with no project", ExportCopy.keepPrivate.text, ExportCopy.leftOutProjects.text + ": 1",
            ExportCopy.leftOutTasks.text + ": 2", "2026-11-30T14:05:00Z",
        ] {
            #expect(text.contains(expected), "\(expected)")
        }
        #expect(!text.contains("in_review"))
    }

    @Test("the Markdown has no left-out lines when nothing was left out, and no secrets outside the privacy sentence")
    func markdownHoldsNoSecrets() {
        let clean = WorkspaceExport(
            exportedAt: Self.sample.exportedAt, asOfSeq: 1, projects: Self.sample.projects, tasks: Self.sample.tasks,
            deletedProjects: 0, deletedTasks: 0)
        let text = WorkspaceExportMarkdown.render(clean)
        #expect(!text.contains(ExportCopy.leftOutProjects.text))
        #expect(!text.contains(ExportCopy.leftOutTasks.text))
        #expect(!text.contains(Self.bearer))
        let rest = text.replacingOccurrences(of: ExportCopy.keepPrivate.text, with: "")
        for word in ["token", "password", "Keychain"] {
            #expect(!rest.localizedCaseInsensitiveContains(word), "\(word)")
        }
    }

    @Test("the job reads the export through the owner API and writes it")
    func jobWrites() async throws {
        let parent = try scratch()
        defer { try? FileManager.default.removeItem(at: parent) }
        let fake = FakeOwnerAPI()
        fake.script { $0.workspaceExport = { Self.sample } }
        let when = date
        let folder = try await WorkspaceExportJob(api: fake, now: { when }).run(into: parent)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "workspace.json").path))
        #expect(fake.calls == [FakeCall(.getWorkspaceExport)])
    }

    @Test("the job passes an owner API error on and writes nothing")
    func jobFails() async throws {
        let parent = try scratch()
        defer { try? FileManager.default.removeItem(at: parent) }
        let fake = FakeOwnerAPI()
        let error = TransportError(code: .unauthenticated, message: "made up")
        fake.script { $0.workspaceExport = { throw error } }
        await #expect(throws: error) { _ = try await WorkspaceExportJob(api: fake).run(into: parent) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
    }
}
