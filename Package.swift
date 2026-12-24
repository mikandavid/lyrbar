// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "lyrbar",
    platforms: [
        .macOS(.v13)
    ],
    targets: [
        .executableTarget(
            name: "lyrbar",
            path: "Sources/lyrbar",
            swiftSettings: [
                // Relax to Swift 5 concurrency model: this is a single-process,
                // main-actor-driven menu bar app and full strict-concurrency
                // checking adds noise without real safety benefit here.
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                // The text macOS shows when auto-sync first asks to listen.
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
                              "-Xlinker", "__info_plist",
                              "-Xlinker", Context.packageDirectory + "/Support/Info.plist"])
            ]
        ),
        .testTarget(
            name: "lyrbarTests",
            dependencies: ["lyrbar"],
            path: "Tests/lyrbarTests"
        ),
    ]
)
