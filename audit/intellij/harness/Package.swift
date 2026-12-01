// swift-tools-version: 6.0
// Drives JavaIntelligence against audit/intellij/fixture-project. Not part of the product.
import PackageDescription

let package = Package(
    name: "AuditIntelliJ",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(name: "Penumbra", path: "../../..")
    ],
    targets: [
        .executableTarget(
            name: "AuditIntelliJ",
            dependencies: [
                .product(name: "EditorIntelligence", package: "Penumbra"),
                .product(name: "JavaIntelligence", package: "Penumbra"),
                .product(name: "GitIntelligence", package: "Penumbra")
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
