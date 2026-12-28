// swift-tools-version: 6.0
// HoldPad proof of concept (Phase 4). Throw-away-able; proven pieces graduate into production targets later.
// Simplest viable SwiftPM structure, per Gate 1 amendment Q-3.

import PackageDescription

let package = Package(
    name: "HoldPadPoC",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "poc-touches", targets: ["poc-touches"]),
    ],
    targets: [
        // The ONLY place that touches the private MultitouchSupport framework. Loaded with dlopen/dlsym at runtime:
        // no link-time dependency, so a missing framework/symbol is a reportable condition, not a launch failure.
        .target(name: "CMultitouchShim"),

        // Lock-free state read by a (future) suppression tap callback: deadlines, claim generations, emergency latch.
        // No system calls, no private API. Allocated once and never freed in production.
        .target(name: "CSuppressionState"),

        // Pure logic (decoder, tracker, acceptance evaluation). No system side effects. Unit-tested.
        .target(name: "PoCCore", dependencies: ["CSuppressionState"]),

        // Read-only diagnostic CLI: probe | capture | guided.
        .executableTarget(
            name: "poc-touches",
            dependencies: ["CMultitouchShim", "PoCCore"]
        ),

        .testTarget(
            name: "PoCCoreTests",
            dependencies: ["PoCCore", "CMultitouchShim", "CSuppressionState"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
