import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@Suite("OwnerClient workspace export")
struct OwnerClientWorkspaceExportTests {
    static let json = """
        {"format":"leverage-workspace-export","format_version":1,"exported_at":"2026-01-01T00:00:00Z","as_of_seq":12,
         "projects":[{"id":"00000000-0000-4000-8000-000000000901","name":"Made-up project","goal":"","imaginarium":false,
           "created_at":"2026-01-01T00:00:00Z","brief":[{"kind":"rule","text":"Keep the made-up pages plain."}]}],
         "tasks":[{"id":"00000000-0000-4000-8000-000000000902","project_id":"00000000-0000-4000-8000-000000000901",
           "title":"Made-up task","details":"Build a made-up page.","work_reference":"~/work/made-up","state":"done",
           "priority":"normal","round":1,"imaginarium_entry_id":null,"created_at":"2026-01-01T00:00:00Z",
           "updated_at":"2026-01-01T00:00:00Z",
           "criteria":[{"position":1,"kind":"build","text":"The made-up page opens.","state":"passed",
             "passed_at":"2026-01-01T00:00:00Z",
             "evidence":[{"kind":"note","value":"The made-up page opens.","created_at":"2026-01-01T00:00:00Z"}]}],
           "actions":[{"position":1,"kind":"publish","description":"Publish the made-up page.","state":"contracted"}],
           "questions":[{"text":"Which made-up colour?","assumption":null,"blocking":true,"outcome":"answered",
             "answer":"Blue.","basis":"owner","asked_by":"Made-up builder","asked_at":"2026-01-01T00:00:00Z",
             "answered_at":"2026-01-01T00:00:00Z"}],
           "comments":[{"author_kind":"owner","author":"Owner","text":"A made-up comment.",
             "created_at":"2026-01-01T00:00:00Z"}],
           "reviews":[{"round":1,"handoff_note":"Made-up page built.","reviewer":"Made-up reviewer","verdict":"passed",
             "notes":"Looks right.","created_at":"2026-01-01T00:00:00Z"}],
           "timeline":[{"seq":1,"at":"2026-01-01T00:00:00Z","type":"task.created","actor_kind":"owner",
             "actor":"Owner"}]}],
         "deleted_projects":0,"deleted_tasks":1}
        """

    @Test("the owner fetches the export and every field decodes")
    func fetchExport() async throws {
        let host = "export.test"
        let client = OwnerClient(
            baseURL: try #require(URL(string: "http://\(host):3000")),
            sessionToken: "lvo_made-up-export-token",
            session: StubURLProtocol.session(host: host, answers: [.init(status: 200, json: Self.json)]))

        let export = try await client.workspaceExport()
        #expect(export.format == "leverage-workspace-export")
        #expect(export.formatVersion == 1)
        #expect(export.asOfSeq == 12)
        #expect(export.deletedTasks == 1)
        #expect(export.projects.first?.brief == [.init(kind: "rule", text: "Keep the made-up pages plain.")])
        let task = try #require(export.tasks.first)
        #expect(task.projectID == export.projects.first?.id)
        #expect(task.imaginariumEntryID == nil)
        #expect(task.workReference == "~/work/made-up")
        #expect(task.criteria.first?.evidence.first?.kind == "note")
        #expect(task.questions.first?.answer == "Blue.")
        #expect(task.comments.first?.author == "Owner")
        #expect(task.reviews.first?.verdict == "passed")
        #expect(task.timeline.first?.type == "task.created")

        let request = try #require(StubURLProtocol.requests(host: host).first)
        #expect(request.method == "GET")
        #expect(request.url?.path == "/v1/owner/export")
        #expect(request.header("Authorization") == "Bearer lvo_made-up-export-token")
        #expect(request.header("Idempotency-Key") == nil)
    }
}
