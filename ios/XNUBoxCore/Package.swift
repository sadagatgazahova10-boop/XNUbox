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
            name: "XNUBoxIPC",
            targets: ["XNUBoxIPC"]
        ),
        .library(
            name: "XNUBoxCore",
            targets: ["XNUBoxCore"]
        )
    ],
    dependencies: [
        .package(path: "../XNUBoxBackground"),
        .package(url: "https://github.com/tsolomko/SWCompression.git", from: "4.9.0"),
        .package(url: "https://github.com/facebook/zstd.git", exact: "1.5.7")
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
            name: "XNUBoxIPC",
            path: "Sources/XNUBoxIPC"
        ),
        .target(
            name: "XNUBoxCore",
            dependencies: [
                "CXNUBoxShim",
                "XNUBoxIPC",
                .product(name: "XNUBoxBackground", package: "XNUBoxBackground"),
                .product(name: "SWCompression", package: "SWCompression"),
                .product(name: "libzstd", package: "zstd")
            ],
            path: "Sources/XNUBoxCore",
            linkerSettings: [
                .linkedFramework("CryptoKit"),
                .linkedFramework("Foundation"),
                .linkedFramework("Network"),
                .linkedFramework("Security"),
                .linkedFramework("UIKit"),
                .linkedFramework("WebKit"),
                .linkedLibrary("z")
            ]
        ),
        .testTarget(
            name: "XNUBoxCoreTests",
            dependencies: ["XNUBoxCore"],
            path: "Tests/XNUBoxCoreTests"
        )
    ]
)
