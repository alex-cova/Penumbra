import EditorIntelligence
import JavaIntelligence
import XCTest
@testable import SpringIntelligence

/// Opt-in real-project check on spring-petclinic: set `SPRING_PETCLINIC_MODEL` to its saved
/// Gradle model JSON (and optionally `SPRING_PETCLINIC_PROJECT` to the project folder).
final class SpringPetclinicTests: XCTestCase {
    func testBeansEndpointsAndPropertiesInPetclinic() async throws {
        guard let modelPath = ProcessInfo.processInfo.environment["SPRING_PETCLINIC_MODEL"],
              let rootPath = ProcessInfo.processInfo.environment["SPRING_PETCLINIC_PROJECT"] ?? modelPath.split(separator: "/").dropLast().joined(separator: "/") as String? else {
            throw XCTSkip("set SPRING_PETCLINIC_MODEL to the petclinic Gradle model JSON")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: modelPath))
        let model = try JSONDecoder().decode(JavaGradleProjectModel.self, from: data)
        let indexer = SpringWorkspaceIndexer()
        await indexer.configure(model: model)
        await indexer.waitForScan()
        let root = URL(fileURLWithPath: rootPath).standardizedFileURL

        // Beans: the controllers and repositories are indexed from the real sources, and the
        // constructor injection points resolve (or are honestly uncertain when a library bean).
        let spring = await indexer.store.model()
        let beanNames = Set(spring.beans.map(\.name))
        XCTAssertTrue(beanNames.contains("ownerController"), "\(beanNames.sorted())")
        XCTAssertTrue(beanNames.contains("vetController"), "\(beanNames.sorted())")
        XCTAssertTrue(beanNames.contains("visitController"), "\(beanNames.sorted())")
        XCTAssertTrue(beanNames.contains("petController"), "\(beanNames.sorted())")
        XCTAssertTrue(spring.diagnostics.filter { $0.severity == .error }.isEmpty, "\(spring.diagnostics.map(\.message))")

        // Endpoints: real request mappings, including path variables.
        let endpoints = await indexer.store.endpointIndexes().flatMap(\.endpoints)
        let routes = Set(endpoints.map(\.route))
        XCTAssertTrue(routes.contains("/owners"), "\(routes.sorted())")
        XCTAssertTrue(routes.contains("/owners/new"), "\(routes.sorted())")
        XCTAssertTrue(routes.contains("/owners/{ownerId}/edit"), "\(routes.sorted())")
        XCTAssertTrue(routes.contains("/vets"), "\(routes.sorted())")
        XCTAssertTrue(endpoints.contains { $0.route == "/owners/{ownerId}" && $0.conditions.methods.contains("GET") })

        // Properties: Spring Boot metadata from the classpath jars gives hover and completion in
        // petclinic's application.properties, and the project's keys are recognised.
        let propertiesURL = root.appendingPathComponent("src/main/resources/application.properties")
        let text = try String(contentsOf: propertiesURL, encoding: .utf8)
        let marker = "spring.jpa.hibernate.ddl-auto"
        let utf16 = (text as NSString).range(of: marker).location + "spring.jpa.hibernate.ddl-".count + 2
        let prefix = (text as NSString).substring(to: utf16)
        let line = prefix.filter { $0 == "\n" }.count
        let column = prefix.split(separator: "\n", omittingEmptySubsequences: false).last.map { $0.utf16.count } ?? 0
        let position = TextPosition(line: line, column: column, utf16Offset: utf16)
        let document = Document(
            url: propertiesURL, displayName: "application.properties",
            contentSnapshot: TextSnapshot(version: 0, text: text),
            selection: Selection(range: TextRange(start: position, end: position)), cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100), languageIdentifier: "properties"
        )
        let hover = await SpringConfigHoverProvider(indexer: indexer).provide(context: HoverContext(
            document: document, cursor: Cursor(position: position), selection: document.selection, trigger: .manual
        ))
        let contents = try XCTUnwrap(hover?.contents)
        XCTAssertTrue(contents.contains("spring.jpa.hibernate.ddl-auto"), contents)
        XCTAssertTrue(contents.contains("hibernate.ddl-auto"), contents)
        let diagnostics = await SpringConfigDiagnosticProvider(indexer: indexer).diagnostics(for: document)
        XCTAssertTrue(diagnostics.filter { $0.severity == .error }.isEmpty, "\(diagnostics.map(\.message))")
    }
}
