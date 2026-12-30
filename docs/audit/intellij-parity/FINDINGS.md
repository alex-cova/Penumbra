# Findings

Severity: P0 data loss, crash, incorrect destructive behavior, serious security, corrupted state. P1 incorrect semantic behavior or broken essential workflow. P2 reliability, gaps, inconsistent UX. P3 polish. P4 optional.

Status: Verified (reproduced by a test or run) / Partially verified / Not verified (from code reading) / Blocked / Unsupported. "Fixed" entries name their regression test.

Paths without a directory are under `Sources/JavaIntelligence/`. "App" paths are under `Umbra/Sources/Umbra/`.

## Refactoring and edit application

| ID | Sev | Expected | Actual and reproduction | Root cause | Fix and test | Status |
|---|---|---|---|---|---|---|
| REF-001 | P0 | A generated static setter assigns the field | Encapsulate `static int count`; `Counter.count = 5` then prints 0 | `Refactoring/JavaEncapsulateField.swift` `accessorMethod` emits `count = count;` | Qualify with the class name. `JavaEncapsulateFieldBehaviorTests` | Verified (red at `9031fdf6`). Fixed. `testAStaticSetterAssignsTheField` |
| REF-002 | P0 | `c.total += 5` adds 5 | Rewritten to `c.setTotal(5)`; `++` likewise | `replacementEntry` treats every write as `=` | Rewrite with the getter, keep the implicit cast, refuse a receiver with effects or a used value | Verified (red at `9031fdf6`). Fixed. `testCompoundAssignmentsAndIncrementsKeepTheirValue`, `testASideEffectingReceiverIsNotEvaluatedTwice` |
| REF-003 | P0 | Inlining keeps every statement | `int next() { hits++; return 7; }` inlines to `(7)` | `JavaInlineMethod.inlineCall` uses only the return expression | Refuse. `JavaInlineMethodBehaviorTests` | Verified (red at `9031fdf6`). Fixed (refused). `testStatementsBeforeTheReturnAreNotDropped` |
| REF-004 | P0 | Inlining keeps control flow | `if (d) reset();` runs the second statement unconditionally; `return;` skips the caller's code | Body text spliced into the statement | Wrap in a block; refuse a mid-body return | Verified (red at `9031fdf6`). Fixed. `testEveryStatementStaysUnderTheCondition`, `testAnEarlyReturnDoesNotSkipTheCallersCode` |
| REF-005 | P0 | An edit applies only to the text it was planned on | A file changed after the preview is edited at stale positions | `WorkspaceEditPlan.workspaceEdit` drops `oldText`; the applier never checks | Edits carry the text they expect (`WorkspaceEdit.preconditions`); the preview also refuses files changed while it was open. `IDEWorkspaceEditAtomicityTests` | Verified (by the tests, not by a run at `9031fdf6`). Fixed |
| REF-006 | P0 | A failed apply changes nothing | Files stay half changed; pressing Apply again re-applies (`identifierentifier`) | App `Workspace/IDEWorkspaceEditApplier.swift` continues after a failure; the preview keeps Apply enabled | Preflight everything, commit, roll back on failure. `IDEWorkspaceEditAtomicityTests`, `testARefusedEditPutsBackTheFilesAlreadyChanged` | Verified (the old test asserted the half-applied result). Fixed |
| REF-007 | P0 | Move Class edits the class's `package` line | Invoked from a reference, the edit is computed on the caret's file and written into the class's file | `JavaMoveClass.plan` passes `source` instead of the declaring file's text | Use the declaring file's text | Verified (red at `9031fdf6`). Fixed. `testMoveFromAReferenceEditsTheDeclaringFilesPackage` |
| REF-008 | P0 | Deleting or moving a second top-level class leaves the file's other types | Safe Delete of `Helper` deletes `Foo.java`; Move Class renames it | `JavaSafeDelete`, `JavaMoveClass` assume one type per file | Delete the declaration; refuse to move | Verified (red at `9031fdf6`). Fixed. `testDeletingASecondClassKeepsTheFile`, `testASecondTopLevelClassIsNotMovedWithItsFile` |
| REF-009 | P0 | Reordering parameters keeps behavior | Lambdas and anonymous classes implementing the method keep the old order | `JavaChangeSignature` rewrites name usages only | Refuse when an implementation can't be rewritten | Not verified |
| REF-010 | P0 | Extract Method keeps writes and jumps | `sum += v` in a loop is passed by value; a nested `return` no longer leaves the caller | `JavaExtractExpression` checks only top-level selected statements | Detect writes and jumps anywhere; refuse | Verified (red at `9031fdf6`). Fixed (refused). `testAWrittenLocalIsReturned`, `testANestedReturnStillLeavesTheCaller` |
| REF-011 | P0 | Extract Variable keeps evaluation | Extracting `it.hasNext()` from `while` evaluates it once | Declaration placed before the statement without checking the position | Refuse repeated, conditional or reordered evaluation | Verified (red at `9031fdf6`). Fixed. `testALoopConditionIsNotEvaluatedOnce`, `testAShortCircuitOperandStaysConditional`, `testABracelessBranchStaysConditional`, `testEvaluationOrderWithinAStatementIsKept` |
| REF-012 | P0 | Renaming a local never captures a field | `n` renamed to `count` turns `count = n` into `count = count` | `JavaRenameProvider` local rename checks only the identifier | Capture and collision checks | Not verified |
| REF-013 | P0 | Inline Variable keeps values | `(a+1)*(b+1)` loses parentheses; `double d = 1` becomes int division; a reassigned input or a call is re-evaluated | `JavaInlineVariable` substitutes text | Safety and type rules. `JavaInlineVariableBehaviorTests` | Verified (red at `9031fdf6`). Fixed. `JavaInlineVariableBehaviorTests` |
| REF-014 | P0 | A rename or signature change never changes which method runs | Creates an override or steals an overload with no warning | `JavaMemberRename` checks only supertypes' identical signature | Check subtypes and overloads | Not verified |
| REF-015 | P0 | Overrides in anonymous classes and enum constants are renamed | They are skipped and stop overriding | `JavaGoToSuperMethod.declaredMethod` returns nil there | Include them or refuse | Not verified |
| REF-016 | P0 | A new parameter name captures nothing | Renaming `max` to the field `limit` returns 0 | `JavaSignatureChange` has no capture check | Refuse | Not verified |
| REF-017 | P0 | Extract Interface never changes dispatch | Retypes a variable whose other overload is then called | `JavaUseInterface` matches by name and arity | Match by resolved signature | Not verified |
| REF-018 | P0 | Inlining evaluates arguments as the call did | `sq(it.next())` calls `next()` twice; `other.peek()` reads `this` | `substituteParameters` is textual | Evaluation-order rules | Verified (red at `9031fdf6`). Fixed. `testASideEffectingArgumentUsedTwiceRunsOnce`, `testArgumentsKeepTheirEvaluationOrder` |
| REF-019 | P0 | Encapsulation keeps accessor behavior and annotations | Uses a copying getter for writes; rewrites `"public_id"` inside an annotation | `generateAccessorsPlan` checks names only; `privatizeEntry` replaces substrings | Require trivial accessors; edit modifier tokens | Verified (red at `9031fdf6`). Fixed (refused). `testAnExistingGetterThatDoesMoreIsNotUsedForReads`, `testAnnotationTextIsNotRewritten` |
| REF-020 | P0 | Extract Field or Constant keeps lifetime | A local list becomes shared state across calls | Field initialized at its declaration | Initialize in place; refuse non-constant constants | Verified (red at `9031fdf6`). Fixed. `testAConstantIsNotSharedState`, `testAFieldIsInitializedWhereItWas`, `testAFieldReadByASuperclassConstructorKeepsItsValue` |
| REF-021 | P0 | Optimize Imports keeps every name's meaning | Collapsing five `q.` imports to `q.*` rebinds `Node` to the file's package (also on save) | `Imports/JavaImportOrganizer.collapsed` checks no conflicts | Keep the single imports for unsafe packages. `JavaImportRebindingTests` | Verified (red at `9031fdf6`). Fixed. `JavaImportRebindingTests` |
| REF-022 | P1 | Safe Delete keeps hooks | Deletes `readResolve`, serialization and framework members | `JavaSafeDelete` looks only at source usages | Refuse hooks, overrides, annotated members | Verified (red at `9031fdf6`). Fixed (refused). `testASerializationHookIsNotDeleted`, `testAnOverrideIsNotDeleted`, `testAFieldWithAnEffectfulInitializerIsNotDropped` |
| REF-023 | P1 | Refactored code compiles | `println(f())` becomes `(7);`; a fully qualified name isn't rewritten on move; no imports added for same-package types | Several | Fixed with REF-003, REF-007 and Task 6 | Verified (red at `9031fdf6`). Fixed. `testAFullyQualifiedUseIsRewritten`, `testUsersInTheOldPackageAndTheMovedFileGetImports`, `testAnInferredTypeIsImported`, `testAVoidCallIsNotReturned`, `testAnExpressionStatementBecomesADeclaration` |
| REF-024 | P1 | Auto-import and quick fixes keep every name's meaning | Adding an import can collapse a package into `p.*` and rebind a name, as Optimize Imports did (REF-021) | `JavaImportOrganizer.editsAdding` collapses without a conflict check | Check conflicts before collapsing (Task 6) | Not verified |
| REF-025 | P1 | Safe Delete deletes an unused field | Field deletion always answered "Could not locate the declaration to delete." | `matchesDeclaration` read a `name` field `field_declaration` doesn't have | Fixed. `testAnUnusedFieldIsStillDeleted` | Verified (red at `9031fdf6`) |
| REF-026 | P3 | Extract Constant and Field keep the method's Javadoc and indentation | The new field took the Javadoc and was indented twice | Inserted at the method's first byte, after its indentation | Fixed. `testANewConstantDoesNotTakeTheMethodsJavadoc` | Verified |

## Diagnostics

| ID | Sev | Expected | Actual and reproduction | Root cause | Fix and test | Status |
|---|---|---|---|---|---|---|
| DIAG-001 | P1 | The warm compiler checks files whose processors generate code | The check fails and falls back to the CLI, losing unsaved buffers and quick-fix keys | `JavaAnalysisServer.DiscardingOutputs` returns objects javac can't read back | Keep generated files in memory (Task 9) | Fixed. `testAProcessorThatWritesASourceFileIsChecked` (shipped jar: "check failed: UnsupportedOperationException") |
| DIAG-002 | P1 | A clean result means the file was checked | A parse error in another open buffer returns no diagnostics, marked fresh | The server never reports whether attribution ran | Report `analyzed` (Task 9) | Server and client fixed: `checkReport` returns `analyzed`. The editor uses it in Task 11. `testABufferThatDoesNotParseDoesNotHideTheFileBeingChecked` |
| DIAG-003 | P1 | Windows don't share classpaths | Module ids like `::main` collide on the shared server | `JavacInvocationBuilder` ids omit the project | Include the project root (Task 9) | Fixed. `testProjectsWithTheSameModuleNamesGetSeparateServerModules` |
| DIAG-004 | P1 | Results refresh when dependencies change | Stale after a build or generated-source change | Cache keyed only by this file's text | Dependency epoch (Task 11) | Not verified |
| DIAG-005 | P1 | `javac` gets the build's inputs | Processor modules, `-A` and `--enable-preview` are dropped | `GradleProjectModelScript` | Task 10 | Not verified |
| DIAG-006 | P1 | A clean `javac` result removes native compile errors | Native findings stay | `JavaDiagnosticsMerger` only removes duplicates | Task 11 | Not verified |
| DIAG-007 | P1 | Java 25 syntax parses | `import module` and statements before `super(...)` are red | Vendored grammar | Task 13 | Not verified |
| DIAG-008 | P1 | Lombok members resolve | No `log`, no `@SuperBuilder`, `toBuilder`, `@Singular`; fully qualified `@lombok.Data` gives a false "cannot resolve method" | `Syntax/JavaLombokMembers.swift` | Task 12 | Not verified |
| DIAG-009 | P1 | `javac` sees Lombok members of every class | A checked file that calls `person.getName()` on a class that isn't open gets "cannot find symbol" | `javac` runs Lombok only on explicit units; sourcepath-loaded classes are not processed | Re-compile with the source of each class named in such an error (Task 10) | Fixed for server checks. `testLombokMembersOfAClassThatIsNotOpenResolve` (needs `PENUMBRA_LOMBOK_JAR`) |

## Completion, navigation and assistance

| ID | Sev | Finding | Where | Task | Status |
|---|---|---|---|---|---|
| COMP-001 | P1 | `extends`, `implements`, `throws`, `permits` are never offered | `Completion/JavaCompletionProvider.swift` keyword lists | 15 | Not verified |
| COMP-002 | P1 | Override stubs may not compile (no imports, no `throws`, bounds dropped, nested names) | `JavaCompletionItemFactory.overrideItem` | 15 | Not verified |
| COMP-003 | P2 | Parameter info shows one overload and hides on a nested `)` | `JavaSignatureHelp`, `EditorIntelligenceController` | 16 | Not verified |
| COMP-004 | P2 | Annotation values, enum `case A, `, and `.` after a newline don't complete | `JavaCompletionContextClassifier` | 15 | Not verified |
| NAV-001 | P2 | Go to Implementation skips libraries, lambdas, method refs | `Navigation/JavaGoToImplementation.swift` | 17 | Not verified |
| NAV-002 | P2 | Find Usages shows nothing until the whole search ends, no read/write grouping | `JavaFindUsagesProvider` | 17 | Not verified |

## Security

| ID | Sev | Finding | Where | Fix | Status |
|---|---|---|---|---|---|
| SEC-001 | P2 | A run configuration committed to a repository (`.umbra/runConfigurations`) launches its VM options and environment without project trust | App `Languages/IDEJavaRunProvider+Pipeline.swift` | Project-file configurations require folder trust (`run-trust.json`), on run, debug, rerun and before-launch. `IDERunConfigurationTrustTests` | Verified (the untrusted case ran the program with the gate disabled). Fixed |
| G-01 | P0 | Repository Git config could run commands on open | `Packages/GitIntelligence` | Already fixed at `HEAD` (`core.fsmonitor=false`, trust gate) | Verified by the baseline tests |
| G-05 | P0 | Diff save corrupted non-UTF-8 files | App `Diff/IDEDiffSession.swift` | Already fixed at `HEAD` (refuses a non-UTF-8 file) | Verified by the baseline tests |
| R-01 | P3 | An edit made while an input method composes is refused with a message; save actions skip silently | `TextEditApplicator` | No data loss: the refusal protects the composition. Closed as UX | Partially verified (existing `IDEWorkspaceEditCompositionTests`) |
