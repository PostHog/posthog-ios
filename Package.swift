// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "PostHog",
    platforms: [
        .macOS(.v12), .iOS(.v15), .tvOS(.v15), .watchOS(.v10), .visionOS(.v1),
    ],
    products: [
        // Products define the executables and libraries a package produces, and make them visible to other packages.
        .library(
            name: "PostHog",
            targets: ["PostHog"]
        ),
        // AI observability for Apple Foundation Models. Needs Xcode 27 (Swift 6.4) and iOS 27+ at
        // runtime; with older toolchains the module builds empty.
        .library(
            name: "PostHogAI",
            targets: ["PostHogAI"]
        ),
    ],
    traits: [
        .trait(
            name: "SessionReplay",
            description: "Session replay on iOS, including the vendored libwebp. When disabled, session replay is not available."
        ),
        .trait(
            name: "CrashReporting",
            description: "Captures crashes and uncaught exceptions using the vendored PLCrashReporter. When disabled, only manual captures are sent."
        ),
        .trait(
            name: "Surveys",
            description: "Shows mobile surveys on iOS. When disabled, surveys are not loaded or shown."
        ),
        .default(enabledTraits: ["SessionReplay", "CrashReporting", "Surveys"]),
    ],
    dependencies: [
        // Dependencies declare other packages that this package depends on.
        .package(url: "https://github.com/AliSoftware/OHHTTPStubs.git", from: "9.0.0"),
    ],
    targets: [
        // Targets are the basic building blocks of a package. A target can define a module or a test suite.
        // Targets can depend on other targets in this package, and on products in packages this package depends on.
        .target(
            name: "PostHog",
            dependencies: [
                "PostHogObjCExceptionSupport",
                .target(name: "phlibwebp", condition: .when(traits: ["SessionReplay"])),
                .target(name: "PHPLCrashReporter", condition: .when(platforms: [.iOS, .macOS, .macCatalyst, .tvOS], traits: ["CrashReporting"])),
            ],
            path: "PostHog",
            exclude: [
                "ObjCExceptionSupport",
            ],
            resources: [
                .copy("Resources/PrivacyInfo.xcprivacy"),
            ]
        ),
        .target(
            name: "PostHogAI",
            dependencies: ["PostHog"],
            path: "PostHogAI"
        ),
        .target(
            name: "PostHogObjCExceptionSupport",
            path: "PostHog/ObjCExceptionSupport",
            publicHeadersPath: "."
        ),
        .target(
            name: "PostHogTestsObjC",
            path: "PostHogTestsObjC",
            publicHeadersPath: "."
        ),
        .target(
            name: "phlibwebp",
            path: "vendor/libwebp",
            publicHeadersPath: ".",
            cSettings: [
                .define("PLCR_PRIVATE"),
                .headerSearchPath("."),
            ]
        ),
        .target(
            name: "PHPLCrashReporter",
            path: "vendor/PHPLCrashReporter",
            exclude: [
                "Source/dwarf_opstream.hpp",
                "Source/dwarf_stack.hpp",
                "Source/PLCrashAsyncDwarfCFAState.hpp",
                "Source/PLCrashAsyncDwarfCIE.hpp",
                "Source/PLCrashAsyncDwarfEncoding.hpp",
                "Source/PLCrashAsyncDwarfExpression.hpp",
                "Source/PLCrashAsyncDwarfFDE.hpp",
                "Source/PLCrashAsyncDwarfPrimitives.hpp",
                "Source/PLCrashAsyncLinkedList.hpp",
                "Source/PLCrashReport.proto",
                "Dependencies/protobuf-c/generate-pb-c.sh",
                "LICENSE",
            ],
            sources: [
                "Source",
            ],
            resources: [.process("Resources/PrivacyInfo.xcprivacy")],
            publicHeadersPath: "include",
            cSettings: [
                .define("PLCR_PRIVATE"),
                .define("PLCF_RELEASE_BUILD"),
                .define("PLCRASHREPORTER_PREFIX", to: "PH"),
                .define("SWIFT_PACKAGE"),
                .headerSearchPath("Source"),
            ],
            linkerSettings: [
                .linkedFramework("Foundation"),
            ]
        ),
        .testTarget(
            name: "PostHogTests",
            dependencies: [
                "PostHog",
                "PostHogTestsObjC",
                "OHHTTPStubs",
                .product(name: "OHHTTPStubsSwift", package: "OHHTTPStubs"),
                // The crash-report processor tests import this directly to build a PHPLCrashReport.
                .target(name: "PHPLCrashReporter", condition: .when(platforms: [.iOS, .macOS, .macCatalyst, .tvOS], traits: ["CrashReporting"])),
            ],
            path: "PostHogTests",
            resources: [
                .process("Resources"),
            ]
        ),
        .testTarget(
            name: "PostHogAITests",
            dependencies: [
                "PostHogAI",
                "OHHTTPStubs",
                .product(name: "OHHTTPStubsSwift", package: "OHHTTPStubs"),
            ],
            path: "PostHogAITests"
        ),
        // Compiles in Swift 6 language mode to check the public API the way a Swift 6 app sees it.
        .testTarget(
            name: "PostHogSwift6Tests",
            dependencies: ["PostHog"],
            path: "PostHogSwift6Tests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
