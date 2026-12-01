import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@Suite("OwnerClient Imaginarium")
struct OwnerClientImaginariumTests {
    @Test("the owner fetches the versioned catalog and decodes each entry's image")
    func fetchCatalog() async throws {
        let host = "imaginarium.test"
        let answer = StubURLProtocol.Answer(status: 200, json: """
            {"version":7,"categories":[{"id":"apps","name":"Apps"}],"entries":[{
              "id":"pocket-to-do","category":"apps","title":"Pocket to-do","description":"A calm to-do app.",
              "minutes":40,"fills":[{"key":"look","label":"Look","default":"paper"}],
              "prompt":"Build a to-do app styled like {look}.","done_when":["It opens","Tasks are kept"],
              "needs":["image_tool"],"image":"/9j/2Q=="
            }]}
            """)
        let client = OwnerClient(
            baseURL: try #require(URL(string: "http://\(host):3000")),
            sessionToken: "lvo_made-up-imaginarium-token",
            session: StubURLProtocol.session(host: host, answers: [answer]))

        let catalog = try await client.imaginariumCatalog()
        let entry = try #require(catalog.entries.first)
        #expect(catalog.version == 7)
        #expect(catalog.categories == [.init(id: "apps", name: "Apps")])
        #expect(entry.id == "pocket-to-do")
        #expect(entry.fills.first?.defaultValue == "paper")
        #expect(entry.doneWhen == ["It opens", "Tasks are kept"])
        #expect(entry.needs == [.imageTool])
        #expect(entry.image == Data([0xff, 0xd8, 0xff, 0xd9]))

        let request = try #require(StubURLProtocol.requests(host: host).first)
        #expect(request.method == "GET")
        #expect(request.url?.path == "/v1/owner/imaginarium/catalog")
        #expect(request.header("Authorization") == "Bearer lvo_made-up-imaginarium-token")
        #expect(request.header("Idempotency-Key") == nil)
    }
}
