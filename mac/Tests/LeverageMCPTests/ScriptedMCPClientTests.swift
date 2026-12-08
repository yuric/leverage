import Foundation
import LeverageTestSupport
import Testing

struct ScriptedMCPClientTests {
    @Test("call skips queued server notifications and returns the matching reply")
    func callSkipsServerNotifications() throws {
        let input = Pipe()
        let output = Pipe()
        let client = ScriptedMCPClient(
            input: input.fileHandleForWriting, output: output.fileHandleForReading)
        defer {
            try? input.fileHandleForWriting.close()
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }

        try writeLines([
            #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"ok"}],"isError":false}}"#,
        ], to: output.fileHandleForWriting)

        let result = try client.call(name: "get_next", arguments: ["wait": 0])
        #expect(result["isError"] as? Bool == false)
        let content = try #require(result["content"] as? [[String: Any]])
        #expect(content.first?["text"] as? String == "ok")

        // Notifications arriving after a reply remain readable via receive().
        try writeLines([
            #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#,
        ], to: output.fileHandleForWriting)
        let notice = try #require(try client.receive() as? [String: Any])
        #expect(notice["method"] as? String == "notifications/tools/list_changed")
        #expect(notice["id"] == nil)
    }

    @Test("call throws unexpectedReply on mismatched id or malformed messages", arguments: [
        #"{"jsonrpc":"2.0","id":99,"result":{}}"#,
        #"{"jsonrpc":"2.0","id":null,"method":"notifications/tools/list_changed"}"#,
        #"{"jsonrpc":"1.0","method":"notifications/tools/list_changed"}"#,
        #"{"jsonrpc":"2.0","method":42}"#,
        #"{"jsonrpc":"2.0"}"#,
        #"[]"#,
    ])
    func callRejectsMismatchedIDOrMalformedMessage(_ line: String) throws {
        let input = Pipe()
        let output = Pipe()
        let client = ScriptedMCPClient(
            input: input.fileHandleForWriting, output: output.fileHandleForReading)
        defer {
            try? input.fileHandleForWriting.close()
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }

        try writeLines([line], to: output.fileHandleForWriting)

        #expect(throws: ScriptedMCPClient.Failure.unexpectedReply) {
            _ = try client.call(name: "get_next")
        }
    }

    private func writeLines(_ lines: [String], to handle: FileHandle) throws {
        let payload = lines.map { $0 + "\n" }.joined()
        try handle.write(contentsOf: Data(payload.utf8))
    }
}
