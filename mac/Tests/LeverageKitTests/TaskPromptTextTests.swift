import Foundation
import LeverageKit
import Testing

@Suite("TaskPromptText")
struct TaskPromptTextTests {
    @Test("blank prompts and whitespace normalize to empty title and details")
    func blankPrompts() {
        #expect(TaskPromptText.resolve(prompt: "", customTitle: "") == ("", ""))
        #expect(TaskPromptText.resolve(prompt: "  \r\n\t  ", customTitle: " \r ") == ("", ""))
    }

    @Test("a single short line becomes the title and leaves details empty to avoid duplication")
    func singleShortLineAvoidsDuplicateDetails() {
        let resolved = TaskPromptText.resolve(prompt: "  Fix invoice rounding \r\n")
        #expect(resolved.title == "Fix invoice rounding")
        #expect(resolved.details.isEmpty)
    }

    @Test("multi-line prompts derive title from the first non-empty line and keep the full normalized prompt in details")
    func multiLinePrompt() {
        let resolved = TaskPromptText.resolve(prompt: "\r\n\r\n  Update the pricing page  \r\nAdd the Pro tier and annual toggle.\r\n")
        #expect(resolved.title == "Update the pricing page")
        #expect(resolved.details == "Update the pricing page  \nAdd the Pro tier and annual toggle.")
    }

    @Test("strips one leading Markdown heading, bullet, quote or numbered prefix when text remains")
    func stripsOneMarkdownPrefix() {
        #expect(TaskPromptText.resolve(prompt: "## Add billing export\nCSV and JSON").title == "Add billing export")
        #expect(TaskPromptText.resolve(prompt: "- Ship dark mode\nTest both themes").title == "Ship dark mode")
        #expect(TaskPromptText.resolve(prompt: "*   Check   extra   spaces\nMore context").title == "Check extra spaces")
        #expect(TaskPromptText.resolve(prompt: "> Quote prefix\nRest").title == "Quote prefix")
        #expect(TaskPromptText.resolve(prompt: "1. First step\nSecond step").title == "First step")
        #expect(TaskPromptText.resolve(prompt: "## > Nested\nLine").title == "> Nested")
        #expect(TaskPromptText.resolve(prompt: "#").title == "#")
    }

    @Test("long first lines cap cleanly at a sentence or word boundary within 100 Unicode scalars")
    func capsAutoTitleCleanly() {
        let withSentence = "Update our pricing page with the new Pro tier. Double-check that the annual toggle calculates twenty percent off across all plans."
        let sentenceResolved = TaskPromptText.resolve(prompt: withSentence)
        #expect(sentenceResolved.title == "Update our pricing page with the new Pro tier.")
        #expect(sentenceResolved.title.unicodeScalars.count <= 100)
        #expect(sentenceResolved.details == withSentence)

        let oneLongSentence = "Update our pricing page with the new Pro tier and double-check that the annual toggle calculates twenty percent off everywhere"
        let wordResolved = TaskPromptText.resolve(prompt: oneLongSentence)
        #expect(wordResolved.title.hasSuffix("…"))
        #expect(wordResolved.title.unicodeScalars.count <= 100)
        #expect(!wordResolved.title.dropLast().hasSuffix(" "))
        #expect(wordResolved.details == oneLongSentence)

        let unspaced = String(repeating: "a", count: 140)
        let unspacedResolved = TaskPromptText.resolve(prompt: unspaced)
        #expect(unspacedResolved.title.unicodeScalars.count == 100)
        #expect(unspacedResolved.title.hasSuffix("…"))
    }

    @Test("custom title overrides auto-titling, collapses whitespace, caps to 300 Unicode scalars, and preserves trimmed prompt as details")
    func customTitleOverrides() {
        let resolved = TaskPromptText.resolve(prompt: "  Fix it\r\nDetails here  ", customTitle: "  Custom\n  Board   Title  ")
        #expect(resolved.title == "Custom Board Title")
        #expect(resolved.details == "Fix it\nDetails here")

        let titleOnly = TaskPromptText.resolve(prompt: "  \n ", customTitle: "Short title")
        #expect(titleOnly.title == "Short title")
        #expect(titleOnly.details.isEmpty)

        let hugeWords = Array(repeating: "word", count: 90).joined(separator: " ")
        let capped = TaskPromptText.resolve(prompt: "Details", customTitle: hugeWords)
        #expect(capped.title.unicodeScalars.count <= 300)
        #expect(!capped.title.hasSuffix(" "))
        #expect(capped.details == "Details")
    }

    @Test("strips NUL bytes, caps details at 24002 Unicode scalars, and slices on Character boundaries without splitting grapheme clusters")
    func stripsNulCapsDetailsAndRespectsGraphemeBoundaries() {
        let withNul = TaskPromptText.resolve(
            prompt: "Update\0 pricing\0 page\nKeep\0 20% off", customTitle: "Custom\0 Title")
        #expect(withNul.title == "Custom Title")
        #expect(withNul.details == "Update pricing page\nKeep 20% off")
        #expect(!withNul.title.contains("\0") && !withNul.details.contains("\0"))

        let family = "👨‍👩‍👧‍👦"
        #expect(family.unicodeScalars.count == 7)
        let prefix = String(repeating: "a", count: 95)
        let emojiPrompt = prefix + family + "\nSecond line"
        let resolvedEmoji = TaskPromptText.resolve(prompt: emojiPrompt)
        #expect(resolvedEmoji.title.unicodeScalars.count <= TaskPromptText.autoTitleLimit)
        #expect(resolvedEmoji.title.hasSuffix("…"))
        #expect(resolvedEmoji.title == prefix + "…")

        let hugePrompt = String(repeating: family + " ", count: 4000)
        let hugeResolved = TaskPromptText.resolve(prompt: hugePrompt)
        #expect(hugeResolved.details.unicodeScalars.count <= TaskPromptText.detailsLimit)
        #expect(hugeResolved.details.hasSuffix("…"))
        for ch in hugeResolved.details where ch != " " && ch != "…" {
            #expect(String(ch) == family)
        }
    }
}
