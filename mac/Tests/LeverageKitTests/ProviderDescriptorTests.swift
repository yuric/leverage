import Foundation
import Testing

@testable import LeverageKit

/// The generated provider and harness descriptors (ADR 0022, PRD FR-059,
/// FR-062) state today's facts, and `ProviderCatalog`'s login entries are
/// read from them: each entry's facts are its harness's tool, evidence
/// included.
@Suite("Provider and harness descriptors")
struct ProviderDescriptorTests {
    private func harness(for provider: Provider) throws -> HarnessDescriptor {
        let accepting = Harness.allCases.map(\.descriptor).filter { $0.acceptedLogins.contains(provider) }
        try #require(accepting.count == 1, "\(provider) runs on \(accepting.count) harnesses")
        return accepting[0]
    }

    @Test("every provider and harness has its own descriptor")
    func descriptorsNameThemselves() {
        for provider in Provider.allCases { #expect(provider.descriptor.provider == provider) }
        for harness in Harness.allCases { #expect(harness.descriptor.harness == harness) }
    }

    @Test("a provider runs on exactly one command-line harness, a token on opencode; all but OpenRouter carry out work (FR-071, FR-075)")
    func runsWork() throws {
        for provider in Provider.allCases {
            let descriptor = provider.descriptor
            #expect(descriptor.runsWork == (provider != .openrouter), "\(provider)")
            #expect((descriptor.api == nil) == (provider.kind == .login), "\(provider)")
            if provider.kind == .login {
                #expect(try harness(for: provider).runtime == .cliTool)
            } else {
                let opencode = ProviderTables.generated.harness(for: provider)
                #expect(opencode?.harness == .opencode && opencode?.runtime == .cliTool, "\(provider)")
            }
        }
    }

    // ADR 0024 item 5: every token provider names its OpenAI-compatible chat
    // endpoint, on the host allow-list, and the rules that judge it.
    // opencode alone accepts the family and names a key, which its commands
    // can read (ADR 0024 items 1 and 9).
    @Test("every token provider speaks openai_chat at a chat base address on its own host; opencode runs it")
    func tokenChatEndpoints() throws {
        for provider in Provider.allCases where provider.kind == .apiToken {
            let api = try #require(provider.descriptor.api)
            #expect(api.wireFamilies?.value == [.openaiChat], "\(provider)")
            let chat = try #require(api.chatBaseURL?.value)
            #expect(chat.scheme == "https" && chat.host == api.baseURL.value.host, "\(provider)")
            #expect(api.httpOutcomes?.value.isEmpty == false, "\(provider)")
        }
        for harness in Harness.allCases.map(\.descriptor) {
            let runsTokens = harness.harness == .opencode
            #expect(harness.acceptedTokenWireFamilies == (runsTokens ? [.openaiChat] : []), "\(harness.harness)")
            #expect((harness.tool?.keyVariable != nil) == runsTokens, "\(harness.harness)")
            #expect((harness.keyHiddenFromCommands != nil) == runsTokens, "\(harness.harness)")
        }
        let opencode = Harness.opencode.descriptor
        #expect(opencode.acceptedLogins.isEmpty)
        #expect(opencode.runtime == .cliTool)
        #expect(opencode.keyHiddenFromCommands == Evidenced(false, .unverified))
        #expect(opencode.tool?.keyVariable == Evidenced("LEVERAGE_OPENCODE_API_KEY", .unverified))
        #expect(opencode.tool?.status.value.arguments == nil)
        #expect(opencode.tool?.accountFolderVariable.value == nil)
    }

    @Test("a login's ProviderCatalog entry is its harness tool")
    func loginToolsMatchTheCatalog() throws {
        for entry in ProviderCatalog.entries {
            let provider = try #require(Provider(rawValue: entry.id))
            let harness = try harness(for: provider)
            let tool = try #require(harness.tool)
            #expect(provider.descriptor.displayName == entry.displayName)
            #expect(harness.displayName == entry.toolDisplayName)
            #expect(tool.name == entry.toolName)
            #expect(tool.accountFolderVariable == entry.accountFolderVariable)
            #expect(tool.version == entry.version)
            #expect(tool.status == entry.status)
            #expect(tool.signIn == entry.signIn)
            #expect(tool.installer == entry.installer)
            #expect(tool.environment == entry.environment)
        }
    }

    @Test("a single login is a tool with one sign-in for the Mac")
    func singleLogin() throws {
        for entry in ProviderCatalog.entries {
            let provider = try #require(Provider(rawValue: entry.id))
            #expect(provider.descriptor.singleLogin == (entry.accountFolderVariable.value == nil), "\(provider)")
        }
    }
}
