# Verification notes (Tasks 8, 19–24)

## Task 8 / 13 — false-error sweeps

Scratch copies under `.build-audit/intellij-parity/projects/`:

| Project | Files | Errors | Unchecked |
|---|---:|---:|---:|
| spring-petclinic | 50 | 0 | 0 |
| balatro4j | 121 | 0 | 0 |
| jhipster-sample-app-gradle (after source excludes) | 139 | 0 | 0 |
| repository processor fixture | 21 | 0 | 0 |
| halo (after analysis-server fixes) | 1,522 | 0 | 1 (`api/.../ContentWrapper.java`: the sweep's client timeout fired while root tests ran concurrently; a direct server check reported `analyzed: true`, 0 errors) |

Halo's first sweep exposed 513 errors: `spring-boot-configuration-processor` failed on an empty in-memory
`META-INF` resource, forcing the CLI fallback, and Lombok classes loaded from the sourcepath had no
generated members. The analysis server now throws `FileNotFoundException` for unwritten memory outputs and
compiles Lombok sourcepath types (including their supertype chains) explicitly. `DIAG-014`.

## Task 19 — missing refactorings

- Behavior tests compile and run each program before/after: `JavaPullUpTests`,
  `JavaMemberMoveRefactoringTests`, `JavaRefactor*` suites (110 tests selected across refactoring suites, 0
  failures). Unsafe transformations are refused (private/static dependencies, overrides, `super`, external
  uses, conflicts, existing destinations).
- Probe `pull-up` passes: the editor action reaches preview, applies the plan (Base gains the method,
  Child's buffer loses it), and one Undo restores both files.

## Task 20 — debugging, Gradle, test runs

- Probe `debug-single-file` passes 0 failures, including inline values, execution band, evaluate, step
  over/into/out, **watch `value * 2 = 42`**, and **Set Value `value = 10`** with the watch refreshing to 20
  and inline value `value = 10`.
- Probe `java-test-debug` passes 0 failures: Gradle sync, gutter run/debug menu, line breakpoint,
  `Debug 'probeAdds()'` attaches the JDI adapter to the Gradle test JVM (`--debug-jvm`), stops at the line,
  shows the local, and Stop ends the session.
- Attach to a running JVM is also covered by the existing adapter scenario `debug-surfaces` and the Java
  analysis/debugger suites from the baseline.

## Task 21 — Spring Boot

- `SpringWorkspaceTests`, `SpringModelTests`, `SpringEndpointTests`, `SpringConfigTests`,
  `SpringExplorerTests`, `SpringCrossModuleTests`, `SpringRuntimeParityTests`: 106 tests, 0 failures.
- Opt-in `SpringPetclinicTests` over the saved petclinic Gradle model: beans (`ownerController`,
  `vetController`, `visitController`, `petController`), endpoints (`/owners`, `/owners/new`,
  `/owners/{ownerId}/edit`, `/vets`), and properties hover on `spring.jpa.hibernate.ddl-auto` pass.
- Fixed false “No matching bean candidate” diagnostics for Spring Data repository interfaces
  (`OwnerRepository` → `JpaRepository`, `VetRepository` → `Repository`) by modeling scanned repository
  interfaces as proxy beans (`SPRING-001`).

## Task 22 — Git, database, ACP, LSP

- `Packages/GitIntelligence`: 8 tests pass.
- `Packages/DatabaseKit --skip hanging`: 45 tests pass.
- `Packages/SubprocessKit`: 60 XCTest pass.
- Root LSP suites (`--filter LSP`): 91 tests pass, 1 skipped (live server).
- Umbra ACP/LSP/Git workspace selection (`IDEACPTests`, `IDEACPV2ConversationTests`,
  `LanguageServiceRegistryTests`, `IDEGitWorkspaceTests`): 99 tests pass.
- `GitUntrustedAccessTests`: 9 tests pass.

## Task 23 — editor, performance, memory

See `PERFORMANCE_AFTER.md` (Release PerfHarness measurements, including 1 MB lines and 1,000 carets).

## Task 24 — macOS experience, accessibility, security

- `EditorAccessibilityTests`: 7 tests pass (AX roles, values, selection, multi-caret, composed characters,
  notifications).
- Keyboard/keymap/palette suites: 127 tests pass.
- `GitUntrustedAccessTests`: 9 pass; existing SEC-001 trust gate tests remain green.
- VoiceOver session with a user is **not run** (requires the user to run VoiceOver interactively); this is
  the one remaining manual check for Task 24.
- `Scripts/check-lint.sh 9031fdf6` reports style violations added across the branch (many in older files
  from earlier tasks and in the new refactoring files); no behavioral failures.
