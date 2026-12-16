// swift-tools-version: 6.2
// 6.2 is the Swift in Xcode 26.0, the oldest Xcode on GitHub's macos-26
// runner image, so every Xcode that runner offers can build this package.

import PackageDescription

// Build subsets. LEVERAGE_ONLY names one lane, and only that lane's targets
// are declared, so a half-written file in one lane never stops another lane
// compiling. Unset, macOS declares everything and Linux declares the `e2e`
// lane, the default there (no SwiftUI, no Keychain). The `kit` and `runner`
// lanes also build and test on Linux, which the end-to-end job runs.
//
//   kit       LeverageKit and its tests
//   runner    the reference runner and its tests
//   helper    the helper and its tests
//   services  the app services and their tests
//   app       the app without LeverageAppServices (Live.swift then returns
//             UnavailableRuntime) and its tests
//   mcp       the MCP server and its tests
//   e2e       the runner, the helper, the MCP server and the end-to-end tests
#if os(Linux)
let defaultLane = "e2e"
#else
let defaultLane = "all"
#endif
let lane = Context.environment["LEVERAGE_ONLY"].flatMap { $0.isEmpty ? nil : $0 } ?? defaultLane
let lanes = ["kit", "runner", "helper", "services", "app", "mcp", "e2e", "all"]
precondition(lanes.contains(lane), "LEVERAGE_ONLY must be one of \(lanes.dropLast().joined(separator: ", ")), or unset")
#if os(Linux)
let publicRelease = false
#else
let publicRelease = Context.environment["LEVERAGE_PUBLIC_RELEASE"] == "1"
#endif

func when(_ names: String...) -> Bool { lane == "all" || names.contains(lane) }

let kit = Target.Dependency(stringLiteral: "LeverageKit")
let support = Target.Dependency(stringLiteral: "LeverageTestSupport")

var products: [Product] = [.library(name: "LeverageKit", targets: ["LeverageKit"])]
var targets: [Target] = [
    .target(name: "LeverageKit"),
    .target(name: "LeverageTestSupport", dependencies: [kit], path: "Tests/LeverageTestSupport"),
]

if when("kit") {
    targets.append(.testTarget(name: "LeverageKitTests", dependencies: [kit, support]))
}
if when("runner", "e2e") {
    products.append(.executable(name: "LeverageRunner", targets: ["LeverageRunner"]))
    // Harnesses/ holds the harness translations (ADR 0022) beside their README.
    targets.append(.executableTarget(
        name: "LeverageRunner", dependencies: [kit], exclude: ["Harnesses/README.md"]))
}
if when("runner") {
    targets.append(.testTarget(
        name: "LeverageRunnerTests", dependencies: [kit, "LeverageRunner", support]))
}
if when("helper", "e2e") {
    products.append(.executable(name: "LeverageHelper", targets: ["LeverageHelper"]))
    targets.append(.executableTarget(name: "LeverageHelper", dependencies: [kit]))
}
if when("helper") {
    targets.append(.testTarget(
        name: "LeverageHelperTests", dependencies: [kit, "LeverageHelper", support]))
}
if when("services") {
    products.append(.library(name: "LeverageAppServices", targets: ["LeverageAppServices"]))
    targets.append(.target(name: "LeverageAppServices", dependencies: [kit]))
    targets.append(.testTarget(
        name: "LeverageAppServicesTests", dependencies: [kit, "LeverageAppServices", support]))
}
if when("app") {
    // In the `app` lane the services are not built: Live.swift checks
    // canImport(LeverageAppServices).
    var appDependencies: [Target.Dependency] = lane == "all" ? [kit, "LeverageAppServices"] : [kit]
    let interactions = Target.Dependency.product(name: "MacInteractionKit", package: "MacInteractionKit")
    appDependencies.append(interactions)
    if publicRelease {
        appDependencies.append(.product(name: "Sparkle", package: "Sparkle"))
    }
    products.append(.executable(name: "LeverageApp", targets: ["LeverageApp"]))
    targets.append(.executableTarget(
        name: "LeverageApp",
        dependencies: appDependencies,
        resources: [.copy("Themes")],
        linkerSettings: publicRelease ? [
            .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
        ] : []))
    targets.append(.testTarget(
        name: "LeverageAppTests", dependencies: [kit, "LeverageApp", support, interactions]))
}
if when("mcp", "e2e") {
    products.append(.executable(name: "LeverageMCP", targets: ["LeverageMCP"]))
    targets.append(.executableTarget(name: "LeverageMCP", dependencies: [kit]))
}
if when("mcp") {
    targets.append(.testTarget(name: "LeverageMCPTests", dependencies: [kit, "LeverageMCP", support]))
}
if when("e2e") {
    targets.append(.testTarget(name: "LeverageEndToEndTests", dependencies: [kit, support]))
}

let package = Package(
    name: "Leverage",
    platforms: [
        .macOS(.v14)
    ],
    products: products,
    dependencies: (when("app") ? [
        .package(url: "https://github.com/yuric/MacInteractionKit.git",
                 revision: "53cb8bbc97f482c0701c3a76d8d4623c5a5e9110") // 1.0.1
    ] : []) + (publicRelease ? [
        // Pin the audited Sparkle release by immutable source revision. SwiftPM's resolved file
        // is conditional on this environment flag, so it is intentionally ignored per-package.
        .package(url: "https://github.com/sparkle-project/Sparkle",
                 revision: "79bc9e872948e47877e76f194cb0c8e0412b0b90") // 2.9.5
    ] : []),
    targets: targets
)
