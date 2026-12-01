import Foundation
import Testing

@testable import LeverageKit

/// The generated provider and harness descriptors (ADR 0022, PRD FR-059)
/// state today's facts. Until the app, helper and runner read them, the
/// hand-written `ProviderCatalog` still holds the same facts, so each one is
/// held equal here, evidence included: a change to one home without the
/// other fails.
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

    @Test("a login carries out work on exactly one command-line harness; a token does neither")
    func runsWork() throws {
        for provider in Provider.allCases {
            let descriptor = provider.descriptor
            #expect(descriptor.runsWork == (provider.kind == .login), "\(provider)")
            #expect((descriptor.api == nil) == (provider.kind == .login), "\(provider)")
            if provider.kind == .login {
                #expect(try harness(for: provider).runtime == .cliTool)
            }
        }
        #expect(Harness.allCases.allSatisfy { $0.descriptor.acceptedTokenWireFamilies.isEmpty })
    }

    @Test("a login's harness tool is its ProviderCatalog entry")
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

    @Test("a token's API is its ProviderCatalog token entry")
    func tokenAPIsMatchTheCatalog() throws {
        for entry in ProviderCatalog.tokenEntries {
            let descriptor = entry.provider.descriptor
            let api = try #require(descriptor.api)
            #expect(descriptor.displayName == entry.displayName)
            #expect(api.validityURL == entry.url.value)
            #expect(api.baseURL.evidence == entry.url.evidence)
            #expect(api.validityPath.evidence == entry.url.evidence)
            #expect(api.validityMethod == entry.method)
            #expect(api.authentication == entry.authentication)
            #expect(api.requestHeaders == entry.extraHeaders)
            #expect(api.responseHeaders == entry.responseHeaders)
        }
        #expect(ProviderCatalog.tokenEntries.map(\.provider) == Provider.allCases.filter { $0.kind == .apiToken })
    }
}
