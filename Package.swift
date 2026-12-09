// swift-tools-version: 6.4
import PackageDescription

// Warnings are errors in our Swift code. The vendored C++ (Clibopenmpt) is
// left alone: its warnings are upstream's to fix.
let strictSwift: [SwiftSetting] = [.treatAllWarnings(as: .error)]

let package = Package(
    name: "OpenMPTKit",
    platforms: [.macOS(.v27), .iOS(.v27)],
    products: [
        .library(name: "OpenMPTKit", targets: ["OpenMPTKit"]),
        .executable(name: "mptinfo", targets: ["mptinfo"]),
    ],
    targets: [
        .target(
            name: "Clibopenmpt",
            path: "Sources/Clibopenmpt",
            exclude: [
                "soundlib/plugins/dmo",
                "libopenmpt/xmp-openmpt",
                "libopenmpt/in_openmpt",
                "libopenmpt/plugin-common",
                "libopenmpt/libopenmpt_test",
                "libopenmpt/libopenmpt_version.rc",
                "libopenmpt/libopenmpt_version.mk",
                "libopenmpt/libopenmpt.pc.in",
                "libopenmpt/Doxyfile",
                "libopenmpt/.clang-format",
                "libopenmpt/bindings",
            ],
            sources: [
                "common",
                "src/openmpt/base",
                "src/openmpt/logging",
                "src/openmpt/random",
                "src/openmpt/fileformat_base",
                "src/openmpt/soundbase",
                "src/openmpt/soundfile_data",
                "soundlib",
                "soundlib/plugins",
                "sounddsp",
                "libopenmpt",
            ],
            publicHeadersPath: "swift",
            cxxSettings: [
                .define("LIBOPENMPT_BUILD"),
                .headerSearchPath("."),
                .headerSearchPath("common"),
                .headerSearchPath("src"),
                .headerSearchPath("include"),
            ],
            linkerSettings: [
                .linkedLibrary("c++", .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .visionOS])),
            ]
        ),
        .target(
            name: "OpenMPTKit",
            dependencies: ["Clibopenmpt"],
            path: "Sources/OpenMPTKit",
            swiftSettings: strictSwift
        ),
        .executableTarget(
            name: "mptinfo",
            dependencies: ["OpenMPTKit"],
            path: "Sources/mptinfo",
            swiftSettings: strictSwift
        ),
        .testTarget(
            name: "OpenMPTKitTests",
            dependencies: ["OpenMPTKit"],
            path: "Tests/OpenMPTKitTests",
            swiftSettings: strictSwift
        ),
    ],
    swiftLanguageModes: [.v6],
    cxxLanguageStandard: .cxx17
)

// mptplay uses AVFoundation, so it is only built on Apple platforms. The
// library, mptinfo and the tests build on Linux too.
#if canImport(Darwin)
package.products.append(.executable(name: "mptplay", targets: ["mptplay"]))
package.targets.append(
    .executableTarget(
        name: "mptplay",
        dependencies: ["OpenMPTKit"],
        path: "Sources/mptplay",
        swiftSettings: strictSwift
    )
)
#endif
