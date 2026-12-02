import Foundation
import Testing
@testable import LeverageKit

@Suite("Configuration")
struct ConfigurationTests {
    @Test("defaults the API base URL to the loopback port compose publishes")
    func defaultBaseURL() {
        let configuration = Configuration(environment: [:])
        #expect(configuration.apiBaseURL.absoluteString == "http://127.0.0.1:3000")
    }

    @Test("reads the API base URL from LEVERAGE_API_URL")
    func environmentBaseURL() {
        let configuration = Configuration(
            environment: ["LEVERAGE_API_URL": "http://example.test:8080"])
        #expect(configuration.apiBaseURL.absoluteString == "http://example.test:8080")
    }

    @Test("falls back to the default when LEVERAGE_API_URL is not an http URL")
    func invalidBaseURL() {
        let configuration = Configuration(environment: ["LEVERAGE_API_URL": "not a url"])
        #expect(configuration.apiBaseURL.absoluteString == "http://127.0.0.1:3000")
    }
}
