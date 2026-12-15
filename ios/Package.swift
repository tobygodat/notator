// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let vendorDir = "\(packageDir)/Vendor"

let package = Package(
    name: "NotatorApp",
    platforms: [
        .iOS(.v17),
    ],
    products: [
        .library(
            name: "NotatorApp",
            targets: ["NotatorApp"]
        ),
    ],
    targets: [
        .target(
            name: "CNotatorCore",
            path: "Sources/CNotatorCore",
            publicHeadersPath: "include"
        ),
        .target(
            name: "NotatorApp",
            dependencies: ["CNotatorCore"],
            path: "Sources/NotatorApp",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                // The xtool device profile lacks the iCloud capabilities in NotatorApp.entitlements.
                .define("NOTATOR_LOCAL_ONLY"),
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(vendorDir)"]),
                .linkedLibrary("notator_core"),
                .linkedLibrary("sqlite3"),
                .linkedFramework("UIKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("CloudKit"),
            ]
        ),
        .testTarget(
            name: "NotatorAppTests",
            dependencies: ["NotatorApp"],
            path: "Tests/NotatorAppTests"
        ),
    ]
)
