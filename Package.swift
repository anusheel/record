// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Record",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Record", targets: ["Record"]),
    ],
    dependencies: [
        .package(url: "https://github.com/BradleyFarquharson/cohere-metal", revision: "e7611bee7006809b59dbf3233b163e1f16e95718"),
    ],
    targets: [
        .executableTarget(
            name: "Record",
            dependencies: [
                .product(name: "CohereMetal", package: "cohere-metal"),
            ]
        ),
    ]
)
