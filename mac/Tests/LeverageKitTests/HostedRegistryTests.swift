import Foundation
import LeverageKit
import Testing

/// The only image registry a public build sends a push credential to.
@Suite("Hosted apps: the registry of a public build")
struct HostedRegistryTests {
    @Test("the hosting service's ECR registry in the control API's region is the public registry")
    func ecrInTheHostingRegion() throws {
        #expect(HostedEndpoints.isPublicRegistry("123456789012.dkr.ecr.us-east-1.amazonaws.com"))
        let host = try #require(HostedEndpoints.publicHostingOrigin.host())
        #expect(host.hasSuffix(".\(HostedEndpoints.publicRegistryRegion).on.aws"),
                "the registry region is the compiled-in control API's region")
    }

    @Test("a host crane could reach over plain HTTP, another region or anything else is not",
          arguments: [
              "127.0.0.1:44123", "localhost:5000", "localhost", "registry.local", "10.0.0.5", "192.168.1.2:443",
              "172.16.0.1", "[::1]:5000", "123456789012.dkr.ecr.us-east-1.amazonaws.com:443",
              "123456789012.dkr.ecr.us-east-1.amazonaws.com:80", "123456789012.dkr.ecr.us-west-2.amazonaws.com",
              "123456789012.dkr.ecr.us-east-1.amazonaws.com.evil.test", "evil.test/123456789012.dkr.ecr.us-east-1.amazonaws.com",
              "http://123456789012.dkr.ecr.us-east-1.amazonaws.com", "user@123456789012.dkr.ecr.us-east-1.amazonaws.com",
              "12345678901.dkr.ecr.us-east-1.amazonaws.com", "1234567890123.dkr.ecr.us-east-1.amazonaws.com",
              "12345678901a.dkr.ecr.us-east-1.amazonaws.com", "123456789012.dkr.ecr.us-east-1.amazonaws.com.",
              "123456789012.DKR.ECR.us-east-1.amazonaws.com", "registry.example.com", "",
          ])
    func refused(_ host: String) {
        #expect(!HostedEndpoints.isPublicRegistry(host))
    }
}
