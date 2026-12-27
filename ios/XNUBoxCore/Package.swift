// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "XNUBoxCore",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "CXNUBoxShim",
            targets: ["CXNUBoxShim"]
        ),
        .library(
            name: "XNUBoxCore",
            targets: ["XNUBoxCore"]
        )
    ],
    dependencies: [
        .package(path: "../XNUBoxBackground")
    ],
    targets: [
        .target(
            name: "CXNUBoxShim",
            path: "Sources/CXNUBoxShim",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-Wno-deprecated-declarations"])
            ]
        ),
        .target(
            name: "XNUBoxCore",
            dependencies: [
                "CXNUBoxShim",
                .product(name: "XNUBoxBackground", package: "XNUBoxBackground")
            ],
            path: "Sources/XNUBoxCore",
            linkerSettings: [
                .linkedFramework("CryptoKit"),
                .linkedFramework("Foundation"),
                .linkedFramework("Network"),
                .linkedFramework("Security"),
                .linkedFramework("UIKit"),
                .linkedFramework("WebKit")
            ]
        ),
        .testTarget(
            name: "XNUBoxCoreTests",
            dependencies: ["XNUBoxCore"],
            path: "Tests/XNUBoxCoreTests"
        )
    ]
)
