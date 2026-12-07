#!/usr/bin/env python3
"""Exercise the production Gradle test listener using local, pinned fixture jars."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import textwrap
import time
import uuid
import xml.etree.ElementTree as ET

JARS = (
    ("junit", "junit", "4.13.2"),
    ("org.hamcrest", "hamcrest-core", "1.3"),
    ("org.junit.jupiter", "junit-jupiter-api", "5.11.4"),
    ("org.junit.jupiter", "junit-jupiter-engine", "5.11.4"),
    ("org.junit.jupiter", "junit-jupiter-params", "5.11.4"),
    ("org.junit.platform", "junit-platform-launcher", "1.11.4"),
    ("org.junit.platform", "junit-platform-engine", "1.11.4"),
    ("org.junit.platform", "junit-platform-commons", "1.11.4"),
    ("org.opentest4j", "opentest4j", "1.3.0"),
    ("org.apiguardian", "apiguardian-api", "1.1.2"),
)


def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(textwrap.dedent(data).lstrip(), encoding="utf-8")


class Fixture:
    def __init__(self, root, gradle, java_home, jar_cache):
        self.root = root.resolve()
        self.root.mkdir(parents=True)
        self.gradle = gradle.resolve()
        self.environment = dict(os.environ, JAVA_HOME=str(java_home.resolve()),
                                GRADLE_USER_HOME=str(self.root / "gradle-home"))
        self.lib = self.root / "lib"
        self.lib.mkdir()
        for group, name, version in JARS:
            source = next((jar_cache / group / name / version).glob(f"*/{name}-{version}.jar"))
            shutil.copy2(source, self.lib)
        source = (Path(__file__).resolve().parents[1] / "Sources/JavaIntelligence/Testing/GradleTestSidecar.swift").read_text()
        self.listener = self.root / "events.init.gradle"
        write(self.listener, source.split('#"""', 1)[1].split('"""#', 1)[0])
        self.materialize()

    def materialize(self):
        write(self.root / "settings.gradle", """
            rootProject.name = 'fixture'
            include 'alpha', 'beta', 'platform', 'workers', 'crash', 'delay'
            includeBuild('included') { name = 'composite' }
        """)
        write(self.root / "gradle.properties", "org.gradle.workers.max=4\n")
        write(self.root / "included/settings.gradle", "rootProject.name = 'included'\n")
        for module in ("alpha", "beta", "included", "workers", "crash", "delay"):
            write(self.root / module / "build.gradle", """
                plugins { id 'java' }
                dependencies { testImplementation fileTree('../lib') }
                test { maxParallelForks = 2 }
            """)
        write(self.root / "alpha/src/main/java/fixture/Greeter.java", """
            package fixture;
            public class Greeter {
                public static String greet(boolean loud) {
                    if (loud) {
                        return "HELLO";
                    }
                    return "hello";
                }
                public static int unused() { return 42; }
            }
        """)
        for module in ("alpha", "beta", "included"):
            failure = 'fail("unexpected")' if module != "included" else ""
            call = 'fixture.Greeter.greet(false); ' if module == "alpha" else ""
            write(self.root / module / "src/test/java/fixture/SameTest.java", f"""
                package fixture;
                import org.junit.Test;
                import static org.junit.Assert.*;
                public class SameTest {{
                    @Test public void pass() {{ {call}System.out.print("OUTPUT-{module}"); }}
                    @Test public void {module}Only() {{ {failure}; }}
                }}
            """)
        for worker in range(4):
            write(self.root / f"workers/src/test/java/fixture/Worker{worker}Test.java", f"""
                package fixture;
                import org.junit.Test;
                public class Worker{worker}Test {{
                    @Test public void run() {{ System.out.println("WORKER-{worker}"); }}
                }}
            """)
        write(self.root / "crash/src/test/java/fixture/CrashTest.java", """
            package fixture;
            import org.junit.Test;
            public class CrashTest {
                @Test public void exitsWorker() { Runtime.getRuntime().halt(23); }
            }
        """)
        write(self.root / "delay/src/test/java/fixture/LongTest.java", """
            package fixture;
            import org.junit.Test;
            public class LongTest {
                @Test public void stopsAfterCancellation() throws Exception { Thread.sleep(60000); }
            }
        """)
        write(self.root / "platform/build.gradle", """
            plugins { id 'java' }
            testing {
                suites {
                    integrationTest(JvmTestSuite) {
                        useJUnitJupiter('5.11.4')
                        dependencies { implementation fileTree('../lib') }
                    }
                }
            }
            configurations.configureEach {
                exclude group: 'org.junit.jupiter', module: 'junit-jupiter'
                exclude group: 'org.junit.platform', module: 'junit-platform-launcher'
            }
        """)
        write(self.root / "platform/src/integrationTest/java/fixture/PlatformTest.java", """
            package fixture;
            import org.junit.jupiter.api.*;
            import org.junit.jupiter.params.*;
            import org.junit.jupiter.params.provider.*;
            import java.util.List;
            class PlatformTest {
                @ParameterizedTest @ValueSource(ints = {1, 2}) void numbers(int value) {}
                @RepeatedTest(2) void repeated() {}
                @TestFactory List<DynamicTest> dynamic() {
                    return List.of(DynamicTest.dynamicTest("dynamic child", () -> {}));
                }
                @Nested class NestedCase { @Test void nested() {} }
            }
        """)

    def invocation(self, name, tasks, instrument=True, cache=False, offline=True):
        output = self.root / name
        output.mkdir()
        identifier = str(uuid.uuid4())
        arguments = [str(self.gradle), "--console=plain", "--parallel", "--continue",
                     "--configuration-cache" if cache else "--no-configuration-cache"]
        if offline:
            arguments.append("--offline")
        if instrument:
            arguments += ["--init-script", str(self.listener), f"-Dumbra.test.session={identifier}",
                          f"-Dumbra.test.directory={output}"]
        return output, identifier, arguments + tasks

    def use_wrapper(self, distribution_cache):
        cached = distribution_cache.resolve()
        assert cached.is_dir() and cached.name.startswith("gradle-"), cached
        bootstrap = self.root / "wrapper-bootstrap"
        write(bootstrap / "settings.gradle", "rootProject.name = 'wrapper-bootstrap'")
        subprocess.run([str(self.gradle), "--offline", "--console=plain", "wrapper",
                        "--gradle-distribution-url", f"https://services.gradle.org/distributions/{cached.name}.zip"],
                       cwd=bootstrap, env=self.environment, stdin=subprocess.DEVNULL, timeout=140, check=True)
        shutil.copytree(cached, Path(self.environment["GRADLE_USER_HOME"]) / "wrapper/dists" / cached.name,
                        ignore=shutil.ignore_patterns("*.lck"))
        shutil.copytree(bootstrap / "gradle", self.root / "gradle")
        self.gradle = self.root / "gradlew"
        shutil.copy2(bootstrap / "gradlew", self.gradle)

    def invoke(self, name, tasks, status=0, instrument=True, cache=False, worker_crash=False,
               project=None, offline=True):
        output, identifier, arguments = self.invocation(name, tasks, instrument=instrument, cache=cache, offline=offline)
        with (output / "gradle.log").open("w") as log:
            process = subprocess.run(arguments, cwd=project or self.root, env=self.environment, stdin=subprocess.DEVNULL,
                                     stdout=log, stderr=subprocess.STDOUT, timeout=140, check=False)
        assert process.returncode == status, (name, process.returncode, (output / "gradle.log").read_text())
        print(f"{name}: exit {status}", flush=True)
        if not instrument:
            return []
        journal = output / "events.jsonl"
        assert journal.is_file(), (name, "No journal", (output / "gradle.log").read_text())
        events = [json.loads(line) for line in journal.read_bytes().splitlines()]
        assert events and all(event["version"] == 1 and event["sessionID"] == identifier for event in events)
        sequences = [event["sequence"] for event in events]
        assert sequences == sorted(set(sequences))
        started = {event["nodeID"] for event in events if event["kind"] == "testStarted"}
        finished = [event for event in events if event["kind"] == "testFinished"]
        if not worker_crash:
            assert {event["nodeID"] for event in finished} == started
        for event in finished:
            assert event["parentID"] and event["durationMs"] >= 0
        return events

    def run(self):
        matrix = self.invoke("matrix", [":alpha:test", ":beta:test", ":workers:test", ":composite:test"], status=1)
        tests = [item for item in matrix if item["kind"] == "testFinished"]
        assert len(tests) == 10
        assert {item["build"] for item in tests} == {str(self.root), str(self.root / "included")}
        assert {item["includedBuildName"] for item in tests if item["build"] != str(self.root)} == {"composite"}
        failures = {(item["task"], item["name"]) for item in tests if item["outcome"] == "failed"}
        assert failures == {(":alpha:test", "alphaOnly"), (":beta:test", "betaOnly")}
        assert len({item["nodeID"] for item in tests}) == 10
        offsets = [item["output"] for item in matrix if item["kind"] == "output"]
        raw = (self.root / "matrix/test-output.raw").read_bytes()
        assert b"OUTPUT-alpha" in raw and b"OUTPUT-beta" in raw
        assert len(raw) == sum(item["length"] for item in offsets)
        assert len([item for item in matrix if item.get("name", "").startswith("Gradle Test Executor")
                    and item["kind"] == "suiteStarted" and item.get("task") == ":workers:test"]) >= 2

        for module in ("alpha", "beta"):
            events = self.invoke(f"retry-{module}", [f":{module}:test", "--rerun", "--tests", f"fixture.SameTest.{module}Only"], status=1)
            assert [(item["task"], item["name"]) for item in events if item["kind"] == "testFinished"] == [
                (f":{module}:test", f"{module}Only")
            ]
        guard = ["-Dumbra.test.retryBuildName=composite"]
        events = self.invoke("retry-included", guard + [f"-Dumbra.test.retryBuildPath={self.root / 'included'}",
                             ":composite:test", "--rerun", "--tests", "fixture.SameTest.includedOnly"])
        assert [(item["build"], item["task"], item["name"])
                for item in events if item["kind"] == "testFinished"] == [
            (str(self.root / "included"), ":test", "includedOnly")
        ]
        refused = self.invoke("retry-included-moved", guard + [f"-Dumbra.test.retryBuildPath={self.root / 'old-location'}",
                              ":composite:test", "--rerun", "--tests", "fixture.SameTest.includedOnly"], status=1)
        assert not any(item["kind"] == "taskStarted" for item in refused)
        assert "Umbra could not verify the included build" in (self.root / "retry-included-moved/gradle.log").read_text()
        events = self.invoke("complete-rerun", [":composite:test", "--rerun", ":workers:test", "--rerun"])
        assert len([item for item in events if item["kind"] == "testFinished"]) == 6
        events = self.invoke("up-to-date", [":workers:test"])
        assert not any(item["kind"] == "testStarted" for item in events)
        self.invoke("cache-first", [":workers:test", "--rerun"], instrument=False, cache=True)
        self.invoke("cache-reused", [":workers:test", "--rerun"], instrument=False, cache=True)
        assert "Reusing configuration cache" in (self.root / "cache-reused/gradle.log").read_text()
        for file in (self.root / "workers/build/test-results/test").glob("TEST-*.xml"):
            assert ET.parse(file).find("testcase") is not None

        events = self.invoke("jupiter", [":platform:integrationTest"])
        results = [item for item in events if item["kind"] == "testFinished"]
        assert len(results) == 6 and all(item["outcome"] == "passed" for item in results)

    def parameterized_selectors(self):
        """Which `--tests` selectors run one invocation of `numbers(int)`, which has two.

        Umbra confirms before a retry that may run more than the test the user chose. That stays the
        policy unless a selector here runs exactly one of the two invocations."""
        selectors = [
            "fixture.PlatformTest.numbers",
            "fixture.PlatformTest.numbers(int)",
            "fixture.PlatformTest.numbers(int)[1]",
            "fixture.PlatformTest.numbers[1]",
            "fixture.PlatformTest.[1] 1",
            "fixture.PlatformTest.numbers(int).[1] 1",
            "fixture.PlatformTest.*[1]*",
            "*numbers*[1]*",
            "fixture.PlatformTest.numbers*1",
        ]
        results = []
        for index, selector in enumerate(selectors):
            output, identifier, arguments = self.invocation(f"parameterized-selector-{index}", [])
            arguments += [":platform:integrationTest", "--rerun", "--tests", selector]
            with (output / "gradle.log").open("w") as log:
                process = subprocess.run(arguments, cwd=self.root, env=self.environment, stdin=subprocess.DEVNULL,
                                         stdout=log, stderr=subprocess.STDOUT, timeout=140, check=False)
            journal = output / "events.jsonl"
            events = [json.loads(line) for line in journal.read_bytes().splitlines()] if journal.is_file() else []
            ran = [item["name"] for item in events
                   if item["kind"] == "testFinished" and "numbers" in (item.get("methodName") or item.get("name") or "")]
            results.append((selector, process.returncode, ran))
            print(f"selector {selector!r}: exit {process.returncode}, invocations run: {len(ran)} {ran}", flush=True)
        isolating = [selector for selector, _, ran in results if len(ran) == 1]
        assert any(len(ran) == 2 for _, _, ran in results), "no selector ran both invocations, so the probe is not valid"
        if isolating:
            print(f"FINDING: these selectors ran exactly one invocation: {isolating}", flush=True)
            raise SystemExit(3)
        print("no selector isolated one invocation; broader parameterized retries keep their confirmation", flush=True)

    def framework_matrix(self):
        cases = {
            "testng": (
                "plugins { id 'java' }",
                "dependencies { testImplementation 'org.testng:testng:7.11.0' }; test { useTestNG() }",
                "java/FixtureTest.java",
                """
                import org.testng.annotations.Test;
                public class FixtureTest {
                    @Test public void verifies() { org.testng.Assert.assertTrue(true); }
                }
                """,
            ),
            "spock": (
                "plugins { id 'groovy' }",
                """
                dependencies {
                    testImplementation 'org.spockframework:spock-core:2.4-groovy-4.0'
                    testRuntimeOnly 'org.junit.platform:junit-platform-launcher:1.14.1'
                }
                test { useJUnitPlatform() }
                """,
                "groovy/FixtureTest.groovy",
                """
                class FixtureTest extends spock.lang.Specification {
                    def "assertions run"() { expect: true }
                }
                """,
            ),
            "spring": (
                "plugins { id 'java' }",
                """
                dependencies {
                    testImplementation 'org.springframework.boot:spring-boot-starter-test:3.2.12'
                    testRuntimeOnly 'org.junit.platform:junit-platform-launcher:1.10.5'
                }
                test { useJUnitPlatform() }
                """,
                "java/FixtureTest.java",
                """
                import org.junit.jupiter.api.Test;
                import org.springframework.boot.SpringBootConfiguration;
                import org.springframework.boot.test.context.SpringBootTest;
                import org.springframework.beans.factory.annotation.Autowired;
                import org.springframework.context.ApplicationContext;
                import static org.junit.jupiter.api.Assertions.assertNotNull;

                @SpringBootTest(classes = FixtureTest.Application.class)
                class FixtureTest {
                    @SpringBootConfiguration static class Application {}
                    @Autowired ApplicationContext context;
                    @Test void verifies() { assertNotNull(context); }
                }
                """,
            ),
            "kotlin": (
                "plugins { id 'org.jetbrains.kotlin.jvm' version '2.2.20' }",
                """
                dependencies {
                    testImplementation 'org.junit.jupiter:junit-jupiter:5.11.4'
                    testRuntimeOnly 'org.junit.platform:junit-platform-launcher:1.11.4'
                }
                test { useJUnitPlatform() }
                """,
                "kotlin/FixtureTest.kt",
                """
                import org.junit.jupiter.api.Test
                import org.junit.jupiter.api.Assertions.assertEquals
                class FixtureTest { @Test fun verifies() { assertEquals(2, 1 + 1) } }
                """,
            ),
        }
        failures = []
        for name, (plugins, dependencies, filename, source) in cases.items():
            project = self.root / "frameworks" / name
            write(project / "settings.gradle", f"rootProject.name = '{name}'")
            write(project / "build.gradle", plugins + "\nrepositories { mavenCentral() }\n" + dependencies)
            write(project / "src/test" / filename, source)
            try:
                events = self.invoke(f"framework-{name}", [":test", "--rerun"], project=project, offline=False)
                results = [item for item in events if item["kind"] == "testFinished"]
                assert [(item["className"], item["outcome"]) for item in results] == [("FixtureTest", "passed")]
            except (AssertionError, subprocess.TimeoutExpired) as error:
                failures.append(name)
                print(f"{name}: {error}", flush=True)
        assert not failures, failures

    def coverage_rerun(self, tools):
        tools = tools.resolve()
        script = self.root / "coverage.init.gradle"
        source = (Path(__file__).resolve().parents[1] / "Sources/JavaIntelligence/Coverage/JavaCoverageGradleScript.swift")
        write(script, source.read_text().split('#"""', 1)[1].split('"""#', 1)[0])
        for name in ("coverage-first", "coverage-rerun"):
            destination = self.root / f"{name}-exec"
            destination.mkdir()
            events = self.invoke(name, [
                ":alpha:test", "--rerun", "--tests", "fixture.SameTest.pass",
                "--init-script", str(script), "--no-build-cache",
                f"-PumbraCoverageAgent={tools / 'jacocoagent.jar'}",
                f"-PumbraCoverageDir={destination}", "-PumbraCoverageIncludes=fixture.*",
            ])
            tests = [item for item in events if item["kind"] == "testFinished"]
            assert [(item["name"], item["outcome"]) for item in tests] == [("pass", "passed")]
            execution_data = destination / "alpha-test.exec"
            assert execution_data.stat().st_size > 0
            info = subprocess.check_output([str(Path(self.environment["JAVA_HOME"]) / "bin/java"),
                                            "-jar", str(tools / "jacococli.jar"), "execinfo", str(execution_data)],
                                           text=True, timeout=30)
            assert "fixture/SameTest" in info, info

    def edge_cases(self):
        events = self.invoke("worker-crash", [":crash:test"], status=1, worker_crash=True)
        failure = next(item["failure"] for item in events if item["kind"] == "taskFinished" and item["task"] == ":crash:test")
        assert "23" in failure["stackTrace"] and "Gradle Test Executor" in failure["stackTrace"]

        self.invoke("cache-populate", [":workers:test", "--rerun", "--build-cache"])
        self.invoke("cache-clean", [":workers:clean"])
        events = self.invoke("cache-restored", [":workers:test", "--build-cache"])
        assert not any(item["kind"] == "testStarted" for item in events)
        assert "Task :workers:test FROM-CACHE" in (self.root / "cache-restored/gradle.log").read_text()

        output, identifier, arguments = self.invocation("cancel", [":delay:test"])
        with (output / "gradle.log").open("w") as log:
            process = subprocess.Popen(arguments, cwd=self.root, env=self.environment, stdin=subprocess.DEVNULL,
                                       stdout=log, stderr=subprocess.STDOUT)
            try:
                deadline = time.monotonic() + 45
                while time.monotonic() < deadline:
                    journal = output / "events.jsonl"
                    if journal.exists() and b'"kind":"testStarted"' in journal.read_bytes():
                        break
                    assert process.poll() is None, (output / "gradle.log").read_text()
                    time.sleep(0.05)
                else:
                    raise TimeoutError("Long-running test did not start")
                process.terminate()
                assert process.wait(timeout=15) != 0
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=5)
        print(f"cancel: client drained ({identifier})", flush=True)
        recovery = self.invoke("after-cancel", [":workers:test", "--rerun"])
        assert len([item for item in recovery if item["kind"] == "testFinished"]) == 4


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gradle", required=True, type=Path)
    parser.add_argument("--java-home", required=True, type=Path)
    parser.add_argument("--root", required=True, type=Path, help="New scratch directory retained with all fixture output.")
    parser.add_argument("--jar-cache", type=Path, default=Path.home() / ".gradle/caches/modules-2/files-2.1")
    parser.add_argument("--edge-cases", action="store_true", help="Also exercise a worker exit, build-cache restoration and client cancellation.")
    parser.add_argument("--wrapper-cache", type=Path, help="Run through a generated wrapper using the given cached distribution directory.")
    parser.add_argument("--frameworks", action="store_true", help="Also resolve pinned TestNG, Spock, Spring Boot and Kotlin fixtures over the network.")
    parser.add_argument("--parameterized-selectors", action="store_true", help="Probe which --tests selectors isolate one parameterized invocation.")
    parser.add_argument("--coverage-tools", type=Path, help="Verify two test launches with the bundled JaCoCo agent and CLI.")
    args = parser.parse_args()
    fixture = Fixture(args.root, args.gradle, args.java_home, args.jar_cache)
    if args.wrapper_cache:
        fixture.use_wrapper(args.wrapper_cache)
    fixture.run()
    if args.frameworks:
        fixture.framework_matrix()
    if args.parameterized_selectors:
        fixture.parameterized_selectors()
    if args.coverage_tools:
        fixture.coverage_rerun(args.coverage_tools)
    if args.edge_cases:
        fixture.edge_cases()


if __name__ == "__main__":
    main()
