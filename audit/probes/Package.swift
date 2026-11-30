// swift-tools-version: 6.0
// Audit probes: runtime checks and micro-benchmarks against the public Penumbra API.
// Not part of the product; lives under audit/ so no source file in the repo changes.
import PackageDescription

let package = Package(
    name: "AuditProbes",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(name: "Penumbra", path: "../..")
    ],
    targets: [
        .testTarget(
            name: "AuditProbes",
            dependencies: [
                .product(name: "Penumbra", package: "Penumbra"),
                .product(name: "PenumbraLanguages", package: "Penumbra")
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
