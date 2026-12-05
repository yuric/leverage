import Foundation
import LeverageKit
import Testing

#if canImport(CryptoKit)
import CryptoKit

/// The receipt public keys a public build compiles in (FR-178) and hands the
/// local API as `LEVERAGE_HOSTING_KEYS`.
@Suite("Hosted apps: the receipt keys of a public build (FR-178)")
struct HostedReceiptKeysTests {
    @Test("only a public build names receipt keys; any other build leaves the API's setting to the developer")
    func onlyPublicBuilds() {
        #expect(HostedEndpoints.receiptKeysEnvironment(publicRelease: false) == nil)
        #expect(HostedEndpoints.receiptKeysEnvironment(publicRelease: true) != nil)
    }

    @Test("each compiled key is a P-256 public key named as the contract names receipt keys")
    func keysAreP256() throws {
        #expect(HostedEndpoints.publicReceiptKeys.count == 2, "the current key and the next")
        for (id, pem) in HostedEndpoints.publicReceiptKeys {
            #expect(id.wholeMatch(of: /hosting-p256-[1-9][0-9]{0,8}/) != nil, "\(id)")
            _ = try P256.Signing.PublicKey(pemRepresentation: pem)
        }
    }

    @Test("the value is one JSON line of key ID to PEM, the same bytes the managed installer pins")
    func sameBytesAsTheManagedInstaller() throws {
        let value = try #require(HostedEndpoints.receiptKeysEnvironment(publicRelease: true))
        #expect(!value.contains("\n") && !value.contains("\r"), "one line in .env")
        let parsed = try #require(try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: String])
        #expect(Set(parsed.keys) == Set(HostedEndpoints.publicReceiptKeys.keys))
        // The managed installer's packager pins the SHA-256 of its
        // receipt-keys.json (receipt-keys.py's output: this line and a line feed).
        let packager = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/runtime-prototype/native/package.py")
        let source = try String(contentsOf: packager, encoding: .utf8)
        let pinned = try #require(source.firstMatch(of: /KEY_SHA = "([0-9a-f]{64})"/)).output.1
        let digest = SHA256.hash(data: Data((value + "\n").utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(digest == String(pinned))
    }

    @Test("a receipt the deployed hosting service signed checks with the compiled current key")
    func aLiveReceiptChecks() throws {
        // From the verification deployment of 5 December 2026: a made-up app
        // of a made-up account. The signed bytes are the RFC 8785 form of
        // every field but the signature (hosting-api.md, The receipt).
        let canonical = #"{"action_id":"7cec3b65-ae83-4b16-867a-1cf7af0108f4","address":"https://verify-todo-a-8l5l.ageoflever.com","grant_id":"grant_wnavhhybwlzfbytia5gqwzc6kw","image_digest":"091ff4de1d1ed10e30ac11926bd1391374316c666080861ae974b142860b1342","key_id":"hosting-p256-3","signed_at":"2026-12-05T03:04:13.756Z","task_id":"d6f0c049-59c9-4354-a327-204760eec95c","workspace_id":"0412a610-b85c-4457-8020-7b73bf24a192"}"#
        let signature = try #require(Data(base64Encoded:
            "MEQCIAEdlhUCRmPBceEMZUe7mq/K6WAOYgrVSr0hmvx8azw+AiB+iysEufPW9E4/rTNtMYqVKagHiKjDOYVVYRKHs5Gh/A=="))
        let key = try P256.Signing.PublicKey(pemRepresentation: try #require(HostedEndpoints.publicReceiptKeys["hosting-p256-3"]))
        let parsed = try P256.Signing.ECDSASignature(derRepresentation: signature)
        #expect(key.isValidSignature(parsed, for: Data(canonical.utf8)))
        #expect(!key.isValidSignature(parsed, for: Data(canonical.replacingOccurrences(of: "091ff4de", with: "091ff4df").utf8)))
    }
}
#endif
