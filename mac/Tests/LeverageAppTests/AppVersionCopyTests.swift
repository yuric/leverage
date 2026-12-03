import Testing

@testable import LeverageApp

@Suite("App version line")
struct AppVersionCopyTests {
    @Test("a build number that differs from the version follows it in brackets")
    func differentBuild() {
        let info: [String: Any] = ["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "138"]
        #expect(AppVersionCopy.line(from: info) == "Version 0.1.0 (138)")
        #expect(AppVersionCopy.spokenLine(from: info) == "Version 0.1.0, build 138")
    }

    @Test("a build equal to the version or missing shows the version alone")
    func sameOrMissingBuild() {
        let same: [String: Any] = ["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "0.1.0"]
        let blank: [String: Any] = ["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": " "]
        let missing: [String: Any] = ["CFBundleShortVersionString": "0.1.0"]
        #expect(AppVersionCopy.line(from: same) == "Version 0.1.0")
        #expect(AppVersionCopy.line(from: blank) == "Version 0.1.0")
        #expect(AppVersionCopy.line(from: missing) == "Version 0.1.0")
        #expect(AppVersionCopy.spokenLine(from: missing) == "Version 0.1.0")
    }

    @Test("without a version there is no line")
    func noVersion() {
        let buildOnly: [String: Any] = ["CFBundleVersion": "138"]
        #expect(AppVersionCopy.line(from: nil) == nil)
        #expect(AppVersionCopy.line(from: [:]) == nil)
        #expect(AppVersionCopy.line(from: buildOnly) == nil)
        #expect(AppVersionCopy.spokenLine(from: buildOnly) == nil)
    }
}
