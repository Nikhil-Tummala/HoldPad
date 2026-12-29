// swift-tools-version: 6.0
import PackageDescription
import Foundation

// The published source snapshot omits the private diagnostic targets.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let includesDiagnostics = FileManager.default.fileExists(atPath: root.appendingPathComponent("Sources/HoldPadDiagnostics").path)

let package = Package(
    name: "HoldPad",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "HoldPadApp", targets: ["HoldPadApp"]),
    ] + (includesDiagnostics ? [.executable(name: "HoldPadDiagnostics", targets: ["HoldPadDiagnostics"])] : []),
    targets: [
        // The ONLY place that touches the private MultitouchSupport framework. Loaded with dlopen/dlsym at runtime:
        // no link-time dependency, so a missing framework/symbol is a reportable condition, not a launch failure.
        .target(name: "CMultitouchShim"),

        // Lock-free state read by a (future) suppression tap callback: deadlines, claim generations, emergency latch.
        // No system calls, no private API. Allocated once and never freed in production.
        .target(name: "CSuppressionState"),

        .target(name: "HoldPadCore"),
        .target(name: "HoldPadRuntime", dependencies: ["HoldPadCore", "CMultitouchShim", "CSuppressionState"]),
        .executableTarget(name: "HoldPadApp", dependencies: ["HoldPadCore", "HoldPadRuntime"]),
        .testTarget(name: "HoldPadCoreTests", dependencies: ["HoldPadCore", "CMultitouchShim"]),
    ] + (includesDiagnostics ? [
        .target(name: "HoldPadExperiments", dependencies: ["HoldPadCore", "CSuppressionState"]),
        .executableTarget(name: "HoldPadDiagnostics", dependencies: ["HoldPadCore", "HoldPadRuntime", "HoldPadExperiments", "CMultitouchShim"]),
        .testTarget(name: "HoldPadDiagnosticsTests", dependencies: ["HoldPadCore", "HoldPadExperiments", "CMultitouchShim", "CSuppressionState"]),
    ] : []),
    swiftLanguageModes: [.v6]
)
