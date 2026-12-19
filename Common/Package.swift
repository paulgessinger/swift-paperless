// swift-tools-version: 6.0
// The swift-tools-version declares the minimum version of Swift required to build this package.

import CompilerPluginSupport
import Foundation
import PackageDescription

// The macro tests link swift-syntax into a non-macro target. With such a target
// in the package graph the prebuilt swift-syntax is not used and every build of
// the app compiles it from source, so the tests are only declared on request:
// `SWP_MACRO_TESTS=1 swift test --package-path Common`.
let macroTests = ProcessInfo.processInfo.environment["SWP_MACRO_TESTS"] == "1"

// The prebuilt is published per swift-syntax version and compiler build. Check
// that one exists for the new compiler when changing this pin or .xcode-version.
let package = Package(
  name: "Common",
  platforms: [
    .iOS("17.2"),
    .macOS(.v14),
  ],
  products: [
    .library(
      name: "Common",
      targets: ["Common"]
    ),
    // Helpers for the packages' test targets; nothing in the app links it.
    .library(
      name: "CommonTestSupport",
      targets: ["CommonTestSupport"]
    ),
  ],
  dependencies: [
    .package(url: "https://github.com/swiftlang/swift-syntax", exact: "604.0.0")
  ]
    + (macroTests
      ? [.package(url: "https://github.com/pointfreeco/swift-macro-testing", from: "0.6.4")]
      : []),
  targets: [
    .macro(
      name: "CommonMacros",
      dependencies: [
        .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
        .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
        .product(name: "SwiftBasicFormat", package: "swift-syntax"),
      ]
    ),
    .target(
      name: "Common",
      dependencies: [
        "CommonMacros"
      ],
      swiftSettings: [
        .swiftLanguageMode(.v6),
        .enableExperimentalFeature("StrictConcurrency"),
      ]
    ),
    .target(
      name: "CommonTestSupport",
      swiftSettings: [
        .swiftLanguageMode(.v6),
        .enableExperimentalFeature("StrictConcurrency"),
      ]
    ),
    .testTarget(
      name: "CommonTests",
      dependencies: ["Common", "CommonTestSupport"]
    ),
  ]
    + (macroTests
      ? [
        .testTarget(
          name: "CommonMacrosTests",
          dependencies: [
            "Common",
            "CommonMacros",
            .product(name: "MacroTesting", package: "swift-macro-testing"),
            .product(name: "SwiftSyntaxMacrosTestSupport", package: "swift-syntax"),
          ]
        )
      ]
      : [])
)
