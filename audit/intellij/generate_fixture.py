#!/usr/bin/env python3
"""Deterministic multi-module Java fixture for the IntelliJ parity audit.

The green build is :api, :core and :app. :problems is source the harness
indexes and Gradle does not compile. Markers are Java comments glued to an
identifier (`apply/*CARET:id*/`) or line comments (`// EXTRACT:name`).
"""

from __future__ import annotations

import argparse
import shutil
from pathlib import Path

ROOT_GRADLE = """\
subprojects {
    apply plugin: 'java'

    repositories {
        mavenCentral()
    }

    java {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    dependencies {
        testImplementation 'org.junit.jupiter:junit-jupiter:5.11.4'
        testRuntimeOnly 'org.junit.platform:junit-platform-launcher:1.11.4'
    }

    tasks.withType(Test).configureEach {
        useJUnitPlatform()
    }
}

project(':core') {
    dependencies {
        implementation project(':api')
    }
}

project(':app') {
    dependencies {
        implementation project(':core')
        implementation project(':api')
    }
}
"""

SETTINGS = """\
rootProject.name = 'intellij-parity-fixture'
include 'api', 'core', 'app'
"""


def write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    if not text.endswith("\n"):
        path.write_text(text + "\n", encoding="utf-8")


def java(root: Path, module: str, package_path: str, name: str, body: str, test: bool = False) -> None:
    kind = "test" if test else "main"
    path = root / module / "src" / kind / "java" / package_path / f"{name}.java"
    write(path, body.strip() + "\n")


def probe(root: Path, package_path: str, name: str, body: str) -> None:
    """Indexed by the harness, excluded from the Gradle build. Holds snippets that do not parse."""
    path = root / "probes" / "src" / "main" / "java" / package_path / f"{name}.java"
    write(path, body.strip() + "\n")


def generate(root: Path) -> dict[str, int]:
    if root.exists():
        shutil.rmtree(root)
    write(root / "settings.gradle", SETTINGS)
    write(root / "build.gradle", ROOT_GRADLE)
    write(root / "api" / "build.gradle", "")
    write(root / "core" / "build.gradle", "")
    write(root / "app" / "build.gradle", "")

    java(root, "api", "com/umbra/audit/api", "Widget", """
package com.umbra.audit.api;

/** A value object. The word Widget also appears in comments and strings elsewhere. */
public final class Widget {
    private final String id;
    private final String label;
    private final int weight;

    public Widget(String id, String label, int weight) {
        this.id = id;
        this.label = label;
        this.weight = weight;
    }

    public String id() { return id; }
    public String label() { return label; }
    public int weight() { return weight; }
    public String tag() { return label; }
    public String region() { return "us"; }
    public String owner() { return "audit"; }
    public int revision() { return weight; }
    public String channel() { return "stable"; }
}
""")

    java(root, "api", "com/umbra/audit/api", "WidgetProcessor", """
package com.umbra.audit.api;

public interface WidgetProcessor {
    Widget apply/*CARET:processor-apply*/(Widget input);

    default Widget applyTwice(Widget input) {
        return apply(apply(input));
    }
}
""")

    java(root, "api", "com/umbra/audit/api", "Box", """
package com.umbra.audit.api;

public final class Box<T> {
    public static final class Entry<T> {
        public final T value;

        public Entry(T value) {
            this.value = value;
        }
    }

    private final Entry<T> entry;

    public Box(T value) {
        this.entry = new Entry<>(value);
    }

    public T get() {
        return entry.value;
    }
}
""")

    java(root, "api", "com/umbra/audit/api", "Named", """
package com.umbra.audit.api;

public interface Named {
    String name();
}
""")

    processors = ["Alpha", "Beta", "Gamma", "Delta", "Epsilon", "Zeta", "Eta", "Theta"]
    for processor in processors:
        java(root, "core", "com/umbra/audit/core/processors", f"{processor}Processor", f"""
package com.umbra.audit.core.processors;

import com.umbra.audit.api.Widget;
import com.umbra.audit.api.WidgetProcessor;

public final class {processor}Processor implements WidgetProcessor {{
    @Override
    public Widget apply/*CARET:{processor.lower()}-apply*/(Widget input) {{
        return new Widget(input.id() + "-{processor.lower()}", input.label(), input.weight() + 1);
    }}
}}
""")

    java(root, "core", "com/umbra/audit/core/shadow", "ApplyShadow", """
package com.umbra.audit.core.shadow;

/** Unrelated to WidgetProcessor.apply. */
public final class ApplyShadow {
    public int apply/*CARET:shadow-apply*/(int value) {
        return value + 1;
    }

    public String note() {
        // apply the widget carefully
        return "apply";
    }
}
""")

    java(root, "core", "com/umbra/audit/core/shadow", "ApplyText", """
package com.umbra.audit.core.shadow;

public final class ApplyText {
    public String label() {
        // apply the widget
        return "apply";
    }

    public String widgetWord() {
        // Widget is only a word here
        return "Widget";
    }
}
""")

    java(root, "core", "com/umbra/audit/core/shadow", "NameShadow", """
package com.umbra.audit.core.shadow;

import com.umbra.audit.api.Named;

public final class NameShadow implements Named {
    private final String name;

    public NameShadow(String name) {
        this.name = name;
    }

    @Override
    public String name/*CARET:method-name*/() {
        String name = "name";
        return name;
    }
}
""")

    java(root, "core", "com/umbra/audit/core/shadow", "Overloads", """
package com.umbra.audit.core.shadow;

import com.umbra.audit.api.Widget;

public final class Overloads {
    public String name(String value) { return value; }
    public String name(int value) { return Integer.toString(value); }
    public String name(Widget widget) { return widget.id(); }
}
""")

    java(root, "core", "com/umbra/audit/core/pipeline", "Pipeline", """
package com.umbra.audit.core.pipeline;

public final class Pipeline {
    public String stage/*CARET:pipeline-stage*/(String item/*CARET:pipeline-item*/) {
        return item.trim();
    }

    String note/*CARET:pipeline-note*/(String item) {
        return item;
    }

    public String announce/*CARET:pipeline-announce*/(String item) {
        return item;
    }

    public void use(String item) {
        note(item);
        announce(item);
    }
}
""")

    java(root, "core", "com/umbra/audit/core/extract", "LongReport", """
package com.umbra.audit.core.extract;

import com.umbra.audit.api.Widget;

public final class LongReport {
    public String report(Widget widget) {
        StringBuilder builder = new StringBuilder();
        // EXTRACT:report
        builder.append(widget.id());
        builder.append('|');
        builder.append(widget.label());
        builder.append('|');
        builder.append(widget.weight());
        builder.append('|');
        builder.append(widget.tag());
        builder.append('|');
        builder.append(widget.region());
        builder.append('|');
        builder.append(widget.owner());
        builder.append('|');
        builder.append(widget.revision());
        builder.append('|');
        builder.append(widget.channel());
        builder.append('|');
        builder.append("end");
        // EXTRACT:end
        return builder.toString();
    }
}
""")

    java(root, "core", "com/umbra/audit/core/inline", "InlineSample", """
package com.umbra.audit.core.inline;

public final class InlineSample {
    public int sum() {
        int value/*CARET:inline-var*/ = 2 + 3;
        return value;
    }

    public int twice(int n) {
        return doubleIt/*CARET:inline-method*/(n);
    }

    private int doubleIt(int n) {
        return n * 2;
    }
}
""")

    java(root, "core", "com/umbra/audit/core/move", "Movable", """
package com.umbra.audit.core.move;

public final class Movable/*CARET:movable-type*/ {
    public String id/*CARET:move*/() {
        return "movable";
    }
}
""")

    java(root, "core", "com/umbra/audit/core/safe", "UnusedHelper", """
package com.umbra.audit.core.safe;

public final class UnusedHelper {
    public static int answer/*CARET:safe-unused*/() {
        return 42;
    }
}
""")

    java(root, "core", "com/umbra/audit/core/safe", "UsedHelper", """
package com.umbra.audit.core.safe;

public final class UsedHelper {
    public static int answer/*CARET:safe-used*/() {
        return 7;
    }
}
""")

    probe(root, "com/umbra/audit/core/complete", "CompletionSite", """
package com.umbra.audit.core.complete;

import com.umbra.audit.api.Widget;

public final class CompletionSite {
    public void members(Widget widget) {
        widget./*CARET:members*/
    }

    public Widget pick(Widget widget, String name) {
        return /*CARET:expected*/;
    }

    public void autoImport() {
        Box/*CARET:autoimport*/
    }

    public void postfix(boolean ready) {
        ready.if/*CARET:postfix*/
    }

    public void live() {
        sout/*CARET:live*/
    }

    public void second(Widget widget) {
        widget./*CARET:second*/
    }
}
""")

    java(root, "core", "com/umbra/audit/core/flow", "DeadBranch", """
package com.umbra.audit.core.flow;

public final class DeadBranch {
    public int value() {
        if (false) {
            return 1;
        }
        boolean ready = true;
        if (ready) {
            return 2;
        }
        return 3;
    }

    public int unusedLocal() {
        int unused = 1;
        return 2;
    }
}
""")

    for index in range(1, 111):
        number = f"{index:03d}"
        java(root, "core", "com/umbra/audit/bulk", f"Bulk{number}", f"""
package com.umbra.audit.bulk;

import com.umbra.audit.api.Widget;

public final class Bulk{number} {{
    private final Widget widget;

    public Bulk{number}(Widget widget) {{
        this.widget = widget;
    }}

    public Widget widget() {{
        return widget;
    }}

    public int weight() {{
        return {index};
    }}
}}
""")

    for index in range(1, 31):
        number = f"{index:02d}"
        java(root, "app", "com/umbra/audit/app/callers", f"Caller{number}", f"""
package com.umbra.audit.app.callers;

import com.umbra.audit.core.pipeline.Pipeline;

public final class Caller{number} {{
    public String run() {{
        return new Pipeline().stage("item-{number}");
    }}
}}
""")

    java(root, "app", "com/umbra/audit/app", "ApplyClient", """
package com.umbra.audit.app;

import com.umbra.audit.api.Widget;
import com.umbra.audit.api.WidgetProcessor;

public final class ApplyClient {
    public Widget run(WidgetProcessor processor, Widget widget) {
        return processor.apply/*CARET:call-apply*/(widget);
    }
}
""")

    java(root, "app", "com/umbra/audit/app", "WidgetController", """
package com.umbra.audit.app;

import com.umbra.audit.api.Widget;

public final class WidgetController {
    public Widget handle(Widget widget) {
        return widget;
    }
}
""")

    java(root, "app", "com/umbra/audit/app", "WidgetCounter", """
package com.umbra.audit.app;

public final class WidgetCounter {
    public int count() {
        return 1;
    }
}
""")

    java(root, "app", "com/umbra/audit/app", "MovableUser", """
package com.umbra.audit.app;

import com.umbra.audit.core.move.Movable;
import com.umbra.audit.core.safe.UsedHelper;

public final class MovableUser {
    public String describe() {
        return new Movable().id() + UsedHelper.answer();
    }
}
""")

    java(root, "app", "com/umbra/audit/app", "WidgetCounterTest", """
package com.umbra.audit.app;

import org.junit.jupiter.api.Test;

import static org.junit.jupiter.api.Assertions.assertEquals;

public final class WidgetCounterTest {
    @Test
    void countsWidgets() {
        assertEquals(2, new WidgetCounter().count());
    }

    @Test
    void labelsStayStable() {
        assertEquals(7, com.umbra.audit.core.safe.UsedHelper.answer());
    }
}
""", test=True)

    # Indexed by the harness. Not a Gradle project, so the green build stays green.
    problems = root / "problems" / "src" / "main" / "java"
    write(problems / "com/umbra/audit/problems/MissingImport.java", """
package com.umbra.audit.problems;

public final class MissingImport {
    public Object needsImport() {
        return new Widget/*CARET:missing-import*/("a", "b", 1);
    }
}
""")
    write(problems / "com/umbra/audit/problems/UnusedImport.java", """
package com.umbra.audit.problems;

import com.umbra.audit.api.Widget;

public final class UnusedImport {
    public int value() {
        return 1;
    }
}
""")
    write(problems / "com/umbra/audit/problems/UnusedLocal.java", """
package com.umbra.audit.problems;

public final class UnusedLocal {
    public int value() {
        int unused/*CARET:unused-local*/ = 1;
        return 2;
    }
}
""")
    write(problems / "com/umbra/audit/problems/AlwaysTrue.java", """
package com.umbra.audit.problems;

public final class AlwaysTrue {
    public int value() {
        boolean ready = true;
        if (ready/*CARET:always-true*/) {
            return 1;
        }
        return 0;
    }
}
""")
    write(problems / "com/umbra/audit/problems/MissingReturn.java", """
package com.umbra.audit.problems;

public final class MissingReturn {
    public int value() {
        int local = 1;
    }
}
""")
    write(problems / "com/umbra/audit/problems/Incomplete.java", """
package com.umbra.audit.problems;

import com.umbra.audit.api.WidgetProcessor;

public final class Incomplete implements WidgetProcessor {
}
""")
    write(problems / "com/umbra/audit/problems/Suppressed.java", """
package com.umbra.audit.problems;

public final class Suppressed {
    public int value() {
        //noinspection unused-local-variable
        int silenced = 1;
        return 2;
    }
}
""")
    write(problems / "com/umbra/audit/problems/FieldShadow.java", """
package com.umbra.audit.problems;

public final class FieldShadow {
    private int name;

    public void set(int name) {
        this.name = name;
    }
}
""")
    write(problems / "com/umbra/audit/problems/Broken.java", """
package com.umbra.audit.problems;

import com.umbra.audit.api.Widget;

public final class Broken {
    public void members(Widget widget) {
        widget./*CARET:broken-members*/
        @@@
    }

    public void stillImports() {
    }

    public int stillAnalysed() {
        String label = null;
        return label.length();
    }
}
""")
    write(problems / "com/umbra/audit/problems/FlowFacts.java", """
package com.umbra.audit.problems;

public final class FlowFacts {
    private String cached;

    private String find(String key) {
        if (key.isEmpty()) {
            return null;
        }
        return key.trim();
    }

    public int viaReturn() {
        return find("a").length();
    }

    public int viaField() {
        cached = null;
        return cached.length();
    }

    public int afterCall() {
        cached = null;
        refresh();
        return cached.length();
    }

    public int afterCallChecked() {
        refresh();
        if (cached == null) {
            return 0;
        }
        return cached.length();
    }

    private void refresh() {
        cached = "x";
    }
}
""")
    write(problems / "com/umbra/audit/problems/NullableLibrary.java", """
package com.umbra.audit.problems;

public final class NullableLibrary {
    public static String maybe(int n) {
        if (n > 0) {
            return null;
        }
        return "a";
    }
}
""")
    write(problems / "com/umbra/audit/problems/CrossFileNull.java", """
package com.umbra.audit.problems;

public final class CrossFileNull {
    public int direct(int n) {
        return NullableLibrary.maybe(n).length();
    }

    public int guarded(int n) {
        String value = NullableLibrary.maybe(n);
        if (value == null) {
            return 0;
        }
        return value.length();
    }
}
""")
    write(problems / "com/umbra/audit/problems/RedundantCast.java", """
package com.umbra.audit.problems;

public final class RedundantCast {
    public String value(String name) {
        return (String) name;
    }
}
""")

    write(root / "debug-sample" / "PauseHere.java", """
public class PauseHere {
    public static void main(String[] args) throws Exception {
        int value = 21;
        int doubled = value * 2; // BREAK
        System.out.println(doubled);
        Thread.sleep(30000);
    }
}
""")

    write(root / "debug-sample" / "Surfaces.java", """
public class Surfaces {
    static int counter;

    static int twice(int n) {
        return n * 2;
    }

    static int label(int n) {
        return n + 1;
    }

    public static void main(String[] args) throws Exception {
        counter = 1; // FIELD
        int a = twice(label(3)); // CALLS
        try {
            throw new IllegalStateException("handled"); // THROW
        } catch (IllegalStateException e) {
            System.out.println(e.getMessage());
        }
        Thread.sleep(30000);
    }
}
""")

    files = [path for path in root.rglob("*") if path.is_file() and path.suffix in {".java", ".gradle"}]
    java_files = [path for path in files if path.suffix == ".java"]
    manifest = [
        f"java_files {len(java_files)}",
        f"all_files {len(files)}",
        "green_modules api core app",
        "excluded_from_gradle problems probes debug-sample",
        "rename_target WidgetProcessor.apply marker processor-apply",
        "unrelated_method ApplyShadow.apply marker shadow-apply",
        "string_and_comment ApplyText label() and widgetWord()",
        "change_signature Pipeline.stage callers Caller01..Caller30",
        "change_signature_header Pipeline.note return/access/throws; Pipeline.announce delegate",
        "cross_file_null NullableLibrary.maybe called from CrossFileNull",
        "extract LongReport.report between EXTRACT:report and EXTRACT:end",
        "camel_humps WiCo -> WidgetController",
        "failing_test WidgetCounterTest.countsWidgets expects 2, count() returns 1",
        "passing_test WidgetCounterTest.labelsStayStable",
    ]
    write(root / "MANIFEST.txt", "\n".join(manifest) + "\n")
    return {"java": len(java_files), "all": len(files)}


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("root", nargs="?", default=str(Path(__file__).resolve().parent / "fixture-project"))
    args = parser.parse_args()
    counts = generate(Path(args.root))
    print(f"java_files {counts['java']}")
    print(f"all_files {counts['all']}")


if __name__ == "__main__":
    main()
