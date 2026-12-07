import Foundation
import SubprocessKit
import XCTest
@testable import Umbra

/// The installer against Adoptium's real service: release lookup, a ~200 MB download from a trusted host,
/// the SHA-256 check, extraction and the move into place. Off by default.
///
///     UMBRA_LIVE_JDK_INSTALL=1 swift test --package-path Umbra --filter IDEJDKInstallerLiveTests
///
/// Everything goes under a temporary folder, never `~/Library/Java/JavaVirtualMachines`.
final class IDEJDKInstallerLiveTests: XCTestCase {
    func testInstallsTemurin21FromAdoptiumIntoATemporaryFolder() async throws {
        guard ProcessInfo.processInfo.environment["UMBRA_LIVE_JDK_INSTALL"] == "1" else {
            throw XCTSkip("Set UMBRA_LIVE_JDK_INSTALL=1 to download Temurin 21")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jdk-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let installer = IDEJDKInstaller(
            network: IDEAdoptiumNetwork(),
            installDirectory: root.appendingPathComponent("JavaVirtualMachines", isDirectory: true),
            stagingDirectory: root.appendingPathComponent("staging", isDirectory: true)
        )

        let started = Date()
        let bundle = try await installer.install(featureVersion: 21)
        print("JDK live: installed \(bundle.lastPathComponent) in \(Int(Date().timeIntervalSince(started))) s")

        XCTAssertTrue(bundle.lastPathComponent.hasPrefix("temurin-21"), bundle.lastPathComponent)
        let home = bundle.appendingPathComponent("Contents/Home", isDirectory: true)
        let java = home.appendingPathComponent("bin/java")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: java.path), "bin/java is executable")
        let release = try String(contentsOf: home.appendingPathComponent("release"), encoding: .utf8)
        XCTAssertTrue(release.contains("JAVA_VERSION=\"21"), release)

        let process = Process()
        process.executableURL = java
        process.arguments = ["-version"]
        let output = Pipe()
        process.standardError = output
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, text)
        XCTAssertTrue(text.contains("21."), text)

        // A second install of the same release is refused instead of overwriting.
        do {
            _ = try await installer.install(featureVersion: 21)
            XCTFail("a second install must not overwrite")
        } catch let error as IDEJDKInstallError {
            guard case .alreadyInstalled = error else { return XCTFail("\(error)") }
        }
        let staging = (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("staging").path)) ?? []
        XCTAssertTrue(staging.isEmpty, "staging is cleaned: \(staging)")
    }
}
