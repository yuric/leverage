import Foundation
import LeverageKit
import Testing

/// Moved with `isBundled` from the helper's `TokenVaultsTests` (ADR 0022
/// step 10), unchanged.
@Suite("Bundled program")
struct BundledProgramTests {
    private let bundleExecutable = URL(fileURLWithPath: "/Example/Leverage.app/Contents/MacOS/LeverageHelper")

    @Test("the app-bundle guard identifies the bundle's executable directory")
    func bundleGuard() {
        #expect(BundledProgram.isBundled(executableURL: bundleExecutable))
        let executableNamedLikeABundle = URL(fileURLWithPath: "/Example/Leverage.app")
        #expect(!BundledProgram.isBundled(executableURL: executableNamedLikeABundle))
        let nonBundle = URL(fileURLWithPath: "/Example/Leverage.app-copy/Contents/MacOS/LeverageHelper")
        #expect(!BundledProgram.isBundled(executableURL: nonBundle))
        let testRunner = URL(fileURLWithPath: "/Example/Xcode.app/Contents/Developer/bin/swiftpm-testing-helper")
        #expect(!BundledProgram.isBundled(executableURL: testRunner))
    }
}
