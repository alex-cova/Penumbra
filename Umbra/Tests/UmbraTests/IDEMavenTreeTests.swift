import Foundation
import JavaIntelligence
@testable import Umbra
import XCTest

/// The Maven tool window's rows: what a click runs, and what a filter leaves on screen.
final class IDEMavenTreeTests: XCTestCase {
    private func module(_ path: String, _ artifact: String, plugins: [MavenPlugin] = [], dependencies: [MavenDependencyNode] = []) -> MavenModule {
        let directory = URL(fileURLWithPath: "/work/\(artifact)")
        return MavenModule(
            path: path, directory: directory, groupId: "shop", artifactId: artifact, version: "1", plugins: plugins,
            dependencyTree: dependencies, outputDirectory: directory.appendingPathComponent("target/classes"),
            testOutputDirectory: directory.appendingPathComponent("target/test-classes")
        )
    }

    private func plugin(_ artifact: String, goals: [String] = []) -> MavenPlugin {
        MavenPlugin(groupId: "org.example", artifactId: artifact, version: "1", goals: goals)
    }

    private func dependency(
        _ artifact: String, missing: Bool = false, omitted: Bool = false, children: [MavenDependencyNode] = []
    ) -> MavenDependencyNode {
        MavenDependencyNode(
            groupId: "org", artifactId: artifact, version: "1", scope: "compile",
            omitted: omitted, missing: missing, children: children
        )
    }

    private func tree(_ modules: [MavenModule]) -> [IDEMavenTree.Node] {
        IDEMavenTree.build(MavenProjectModel(modules: modules, profiles: [], repositories: [], missing: [], unresolved: []))
    }

    private func all(_ nodes: [IDEMavenTree.Node]) -> [IDEMavenTree.Node] { nodes.flatMap { [$0] + all($0.children) } }

    func testEveryGoalRunsOnItsOwnModule() {
        let nodes = tree([module(":", "shop"), module("web", "shop-web")])
        XCTAssertEqual(nodes.map(\.title), ["shop", "web"], "The root is named after its artifact.")
        for (node, selector) in zip(nodes, ["shop:shop", "shop:shop-web"]) {
            let goals = all([node]).filter { $0.kind == .goal }
            XCTAssertEqual(goals.map(\.goal), IDEMavenTree.lifecycleGoals)
            XCTAssertEqual(Set(goals.map(\.moduleSelector)), [selector])
        }
    }

    func testAPluginsGoalsUseItsPrefixAndAreNotRepeated() {
        let nodes = tree([module(":", "shop", plugins: [
            plugin("maven-compiler-plugin", goals: ["testCompile", "help"]),
            plugin("spring-boot-maven-plugin"),
            plugin("unknown-thing")
        ])])
        let goals = all(nodes).filter { $0.kind == .goal && $0.id.contains("/plugin/") }.map(\.goal)
        XCTAssertEqual(goals, ["compiler:testCompile", "compiler:help", "compiler:compile", "spring-boot:run", "spring-boot:repackage"])
    }

    /// `maven-plugin` has nothing between the prefix and the suffix, and must not become an empty name.
    func testPluginPrefixes() {
        XCTAssertEqual(IDEMavenTree.pluginPrefix("maven-surefire-plugin"), "surefire")
        XCTAssertEqual(IDEMavenTree.pluginPrefix("jacoco-maven-plugin"), "jacoco")
        XCTAssertEqual(IDEMavenTree.pluginPrefix("maven--plugin"), "maven--plugin")
        XCTAssertEqual(IDEMavenTree.pluginPrefix("maven-plugin"), "maven-plugin")
        XCTAssertEqual(IDEMavenTree.pluginPrefix("flyway"), "flyway")
    }

    /// The list redraws by identity: the same library reached twice must be two rows.
    func testALibraryReachedTwiceHasTwoIdentities() {
        let twice = [dependency("a", children: [dependency("log")]), dependency("b", children: [dependency("log")]), dependency("log")]
        let nodes = all(tree([
            module(":", "shop", dependencies: twice), module("web", "web", dependencies: twice)
        ]))
        XCTAssertEqual(nodes.filter { $0.title == "org:log:1" }.count, 6)
        XCTAssertEqual(Set(nodes.map(\.id)).count, nodes.count)
    }

    func testMissingAndOmittedLibrariesSaySo() {
        let nodes = all(tree([
            module(":", "shop", dependencies: [dependency("gone", missing: true), dependency("dup", omitted: true)])
        ]))
        XCTAssertEqual(nodes.first { $0.title == "org:gone:1" }?.detail, "compile · missing")
        XCTAssertEqual(nodes.first { $0.title == "org:dup:1" }?.detail, "compile · omitted")
    }

    func testOnlyOpenRowsAreListed() {
        let nodes = tree([module(":", "shop")])
        XCTAssertEqual(IDEMavenTree.flatten(nodes, expanded: [], filter: "").map(\.node.title), ["shop"])
        // An open group inside a closed module stays out of sight.
        XCTAssertEqual(IDEMavenTree.flatten(nodes, expanded: [":/lifecycle"], filter: "").map(\.node.title), ["shop"])
        let open = IDEMavenTree.flatten(nodes, expanded: ["module::", ":/lifecycle"], filter: "")
        XCTAssertEqual(open.map(\.depth), [0, 1] + Array(repeating: 2, count: IDEMavenTree.lifecycleGoals.count))
    }

    func testAFilterShowsAMatchInClosedRowsWithTheRowsAboveIt() {
        let nodes = tree([
            module(":", "shop", dependencies: [dependency("a", children: [dependency("slf4j")]), dependency("b")]), module("web", "web")
        ])
        let rows = IDEMavenTree.flatten(nodes, expanded: [], filter: "  SLF4J ")
        XCTAssertEqual(rows.map(\.node.title), ["shop", "Dependencies", "org:a:1", "org:slf4j:1"])
        XCTAssertEqual(rows.map(\.isExpanded), [true, true, true, false])
        XCTAssertEqual(IDEMavenTree.flatten(nodes, expanded: [], filter: "nothing"), [])
    }
}
