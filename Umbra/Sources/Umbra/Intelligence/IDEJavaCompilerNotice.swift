import Foundation
import JavaIntelligence

/// The one notice shown above a Java tab when `javac` cannot be trusted to check it: unresolved
/// dependencies (an unsynced project or a dependency Gradle could not resolve) or generated code
/// whose processor project has not been built yet. Pure so its priority and wording are testable.
struct IDEJavaCompilerNotice: Equatable {
    enum Kind: Equatable {
        case unresolvedDependencies
        case unbuiltGeneratedCode
    }

    let kind: Kind
    let message: String
    let actionTitle: String

    /// Resolves the single notice from the project model and compiler state. Unresolved
    /// dependencies win over unbuilt generated code when both apply.
    static func make(
        model: JavaGradleProjectModel?,
        compilerState: JavaCompilerState,
        isJavaBuildActive: Bool,
        fileExists: (URL) -> Bool
    ) -> IDEJavaCompilerNotice? {
        if isJavaBuildActive {
            guard let model else {
                guard compilerState == .waitingForModel else { return nil }
                return IDEJavaCompilerNotice(
                    kind: .unresolvedDependencies,
                    message: "Unresolved dependencies: sync the project so compiler errors can be checked.",
                    actionTitle: "Sync Project"
                )
            }
            if let unresolved = model.unresolved.first {
                let more = model.unresolved.count > 1 ? " and \(model.unresolved.count - 1) more" : ""
                return IDEJavaCompilerNotice(
                    kind: .unresolvedDependencies,
                    message: "Unresolved dependencies: \(unresolved)\(more). Compiler errors may be incomplete.",
                    actionTitle: "Sync Project"
                )
            }
            if missingProcessorOutput(model, fileExists: fileExists) {
                return IDEJavaCompilerNotice(
                    kind: .unbuiltGeneratedCode,
                    message: "Generated code is not built yet: build the project so annotation processors run before compiling.",
                    actionTitle: "Build"
                )
            }
        }
        return nil
    }

    /// Whether a source set uses an annotation processor project whose output directories have not
    /// been built. Processor jars from a repository are unaffected; only the project's own modules
    /// need their classes built before `javac` can load them.
    private static func missingProcessorOutput(
        _ model: JavaGradleProjectModel, fileExists: (URL) -> Bool
    ) -> Bool {
        for subproject in model.subprojects {
            for sourceSet in subproject.sourceSets where !sourceSet.annotationProcessorProjects.isEmpty {
                for dependency in sourceSet.annotationProcessorProjects {
                    guard let target = model.subprojects.first(where: { $0.path == dependency.projectPath }),
                          let targetSet = target.sourceSets.first(where: { $0.name == dependency.sourceSetName }),
                          !targetSet.outputDirs.isEmpty else { continue }
                    if !targetSet.outputDirs.contains(where: fileExists) { return true }
                }
            }
        }
        return false
    }
}

extension IDEJavaSupport {
    /// The notice the editor shows for the open project, if any.
    var compilerNotice: IDEJavaCompilerNotice? {
        IDEJavaCompilerNotice.make(
            model: projectModel,
            compilerState: compilerState,
            isJavaBuildActive: isJavaBuildActive,
            fileExists: { FileManager.default.fileExists(atPath: $0.path) }
        )
    }
}
