// swift-tools-version: 6.0
// seafile-provider: SeafileCore is the platform-neutral core of a native macOS File Provider client for Seafile
// (see docs/ARCHITECTURE.md). Foundation + zlib only, so it builds and tests on
// Linux as well as macOS. The Mac app and File Provider extension depend on this package.
import PackageDescription

let package = Package(
    name: "SeafileCore",
    platforms: [.macOS("26.0"), .iOS("26.0")], // macOS/iOS 26+; 27 APIs (namespace policy) are gated with @available
    products: [
        .library(name: "SeafileCore", targets: ["SeafileCore"]),
    ],
    targets: [
        .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite"),
        .target(
            name: "SeafileCore",
            dependencies: ["CZlib", "CSQLite"],
            swiftSettings: [.enableUpcomingFeature("ExistentialAny")]
        ),
        .testTarget(
            name: "SeafileCoreTests",
            dependencies: ["SeafileCore", "CZlib"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)

// Linux only: type-check the Apple-side sources (Apple/) against AppleStubs, signature-only stand-ins
// for the Apple frameworks they use. This proves the code compiles under Swift 6 against our reading of
// Apple's APIs, not that it matches the SDK; the Xcode build on a Mac is the real check. The Mac build
// uses Apple/project.yml and never sees these targets.
#if os(Linux)
package.targets += [
    .target(name: "AppleStubs", path: "Apple/Stubs", exclude: ["README.md", "APPLE-DECLARATIONS.md", "apple-symbols.txt", "Sparkle"]),
    // Sparkle 2 (the app's updater; a SwiftPM package on the Mac) stands in as its own module, so
    // `import Sparkle` reads the same on both platforms.
    .target(name: "Sparkle", path: "Apple/Stubs/Sparkle"),
    .target(name: "ProviderShared", dependencies: ["SeafileCore", "AppleStubs"], path: "Apple/Shared"),
    .target(name: "ProviderExtension", dependencies: ["ProviderShared"], path: "Apple/Extension",
            exclude: ["Info.plist", "Info-iOS.plist", "Extension.entitlements", "Extension-iOS.entitlements"]),
    .target(name: "ProviderUI", dependencies: ["ProviderShared"], path: "Apple/FileProviderUI",
            exclude: ["Info.plist", "Info-iOS.plist", "FileProviderUI.entitlements", "FileProviderUI-iOS.entitlements"]),
    .executableTarget(name: "ProviderApp", dependencies: ["ProviderShared", "Sparkle"], path: "Apple/App",
                      exclude: ["Info.plist", "Info-iOS.plist", "App.entitlements", "App-iOS.entitlements", "Assets.xcassets", "LaunchAgents", "iOS"]),
    .testTarget(name: "ProviderSharedTests", dependencies: ["ProviderShared"], path: "Apple/Tests/ProviderSharedTests"),
]
#endif
