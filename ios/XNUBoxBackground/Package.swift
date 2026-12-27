// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "XNUBoxBackground",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "XNUBoxBackground",
            targets: ["XNUBoxBackground"]
        )
    ],
    targets: [
        .target(
            name: "XNUBoxBackground",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVKit"),
                .linkedFramework("BackgroundTasks"),
                .linkedFramework("CoreLocation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("UIKit"),
                .linkedLibrary("sqlite3")
            ]
        ),
        .testTarget(
            name: "XNUBoxBackgroundTests",
            dependencies: ["XNUBoxBackground"]
        )
    ]
)
