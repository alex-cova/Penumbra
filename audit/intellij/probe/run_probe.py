#!/usr/bin/env python3
"""Window probe for audit/intellij (phase 0 of the IntelliJ parity plan).

Builds Umbra with the audit probe compiled in, copies the fixture into a disposable root, launches a
copy of the binary named UmbraAuditProbe-<id> with HOME, CFFIXED_USER_HOME, --session-dir and TMPDIR
inside that root, lets IDEAuditProbe drive the window from a script, and checks the JSON report.

    python3 -I audit/intellij/probe/run_probe.py [--release] [--no-build] [--fixture DIR] [--out DIR]

--release builds with -c release and -DUMBRA_AUDIT_PROBE into Umbra/.build-audit (so the shipped
release build is untouched); timings that count as measurements come from that mode. Debug mode
checks behaviour only: its timing lines are printed as INFO.
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid
import zipfile

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
JAVA = "com/umbra/audit"

failures = 0
log_lines = []


def log(message):
    line = time.strftime("[%H:%M:%S] ") + message
    print(line, flush=True)
    log_lines.append(line)


def check(description, ok, detail=""):
    global failures
    if not ok:
        failures += 1
    log(("PASS  " if ok else "FAIL  ") + description + (f"  ({detail})" if detail else ""))


BEST_CASE = ("best case: the probe's profile has no Gradle (sync fails, canProveAbsence is false), so the classpath-based "
             "work a real project does is not in this number")


def info(message):
    log("INFO  " + message)


def build(release):
    umbra = os.path.join(REPO, "Umbra")
    if release:
        build_path = os.environ.get("UMBRA_AUDIT_BUILD_PATH") or os.path.join(umbra, ".build-audit")
        command = ["swift", "build", "-c", "release", "--package-path", umbra, "--build-path", build_path,
                   "--product", "Umbra", "-Xswiftc", "-DUMBRA_AUDIT_PROBE"]
    else:
        build_path = os.path.join(umbra, ".build")
        command = ["swift", "build", "--package-path", umbra, "--product", "Umbra"]
    log("building: " + " ".join(command[:6]) + " …")
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode != 0:
        print(result.stdout[-4000:], result.stderr[-4000:])
        sys.exit("build failed")
    return bin_path(release)


def bin_path(release):
    umbra = os.path.join(REPO, "Umbra")
    extra = ["-c", "release", "--build-path", os.environ.get("UMBRA_AUDIT_BUILD_PATH") or os.path.join(umbra, ".build-audit")] if release else []
    return subprocess.run(["swift", "build", "--package-path", umbra, "--show-bin-path"] + extra,
                          capture_output=True, text=True).stdout.strip()


def sha(path):
    return hashlib.sha256(open(path, "rb").read()).hexdigest()


def paths(project):
    app = f"{project}/app/src/main/java/{JAVA}/app"
    api = f"{project}/api/src/main/java/{JAVA}/api"
    core = f"{project}/core/src/main/java/{JAVA}/core"
    return {"client": f"{app}/ApplyClient.java", "interface": f"{api}/WidgetProcessor.java",
            "alpha": f"{core}/processors/AlphaProcessor.java"}


def steps_main(project):
    """Typing, completion paint, rename and one undo with the interface never opened, then go to definition."""
    p = paths(project)
    client, interface, alpha = p["client"], p["interface"], p["alpha"]
    return [
        # Typing while the index is still building: open a file at once and type into it.
        {"op": "openFolder", "path": project, "label": "open-folder"},
        {"op": "open", "path": client, "label": "open-client"},
        {"op": "typeTimed", "before": "public final class", "text": "// typing while the index builds\n", "seconds": 0.02,
         "label": "type-during-index"},
        {"op": "waitIndexed", "name": "com.umbra.audit.api.WidgetProcessor", "seconds": 90, "label": "wait-indexed"},
        {"op": "wait", "seconds": 1.0, "label": "settle"},
        # Completion popup paint, from the keystroke to the panel's first draw. Own line, so the buffer stays valid.
        {"op": "type", "before": "return processor.apply", "text": "Widget w2 = widget;\n        ", "label": "type-statement"},
        {"op": "wait", "seconds": 0.8, "label": "statement-settle"},
        {"op": "completion", "after": "Widget w2 = widget", "text": ".", "seconds": 8, "expect": ["id", "label"], "label": "completion-dot"},
        {"op": "backspace", "count": 1, "label": "remove-dot"},
        {"op": "wait", "seconds": 0.8, "label": "dot-settle"},
        # Rename through the window's own path, then one undo. Only ApplyClient is open: the rest are closed files.
        {"op": "bufferText", "label": "buffer-before-rename"},
        {"op": "readFiles", "paths": [interface, alpha, client], "label": "files-before-rename"},
        {"op": "rename", "before": "/*CARET:call-apply*/", "delta": -2, "name": "transform", "seconds": 15, "label": "rename-apply"},
        {"op": "wait", "seconds": 0.5},
        {"op": "readFiles", "paths": [interface, alpha, client], "label": "files-after-rename"},
        {"op": "bufferText", "label": "buffer-after-rename"},
        {"op": "undoRefactoring", "label": "undo-rename"},
        {"op": "readFiles", "paths": [interface, alpha, client], "label": "files-after-undo"},
        {"op": "bufferText", "label": "buffer-after-undo"},
        # Go to definition from the call, back, forward. The caret is tried inside the identifier and at its end.
        {"op": "select", "before": "/*CARET:call-apply*/", "delta": -2, "label": "caret-inside-name"},
        {"op": "action", "action": "goToDefinition", "seconds": 4, "label": "go-to-definition"},
        {"op": "action", "action": "navigateBack", "seconds": 2, "label": "navigate-back"},
        {"op": "action", "action": "navigateForward", "seconds": 2, "label": "navigate-forward"},
        {"op": "open", "path": client, "label": "reopen-client"},
        {"op": "select", "before": "/*CARET:call-apply*/", "label": "caret-at-name-end"},
        {"op": "action", "action": "goToDefinition", "seconds": 4, "label": "go-to-definition-at-end"},
        # Caret right after an identifier on plain code (`widget|;`): the parameter is the declaration.
        {"op": "open", "path": client, "label": "reopen-client-2"},
        {"op": "select", "after": "Widget w2 = widget", "label": "caret-at-identifier-end"},
        {"op": "action", "action": "goToDefinition", "seconds": 4, "label": "go-to-definition-identifier-end"},
        {"op": "stallMark", "label": "stalls"},
    ]


def steps_background_tab(project):
    """A refactoring that touches a tab that is open but not showing (its text is not loaded in a pane)."""
    p = paths(project)
    client, interface = p["client"], p["interface"]
    rename = {"op": "rename", "before": "/*CARET:call-apply*/", "delta": -2, "name": "transform", "seconds": 15}
    return [
        {"op": "openFolder", "path": project, "label": "open-folder"},
        {"op": "waitIndexed", "name": "com.umbra.audit.api.WidgetProcessor", "seconds": 90, "label": "wait-indexed"},
        {"op": "open", "path": interface, "label": "open-interface"},
        {"op": "open", "path": client, "label": "show-client"},
        {"op": "documents", "label": "docs-before"},
        # A: rename, undo at once, then look at the background tab.
        dict(rename, label="A-rename"),
        {"op": "documents", "label": "A-docs-after-rename"},
        {"op": "undoRefactoring", "label": "A-undo"},
        {"op": "documents", "label": "A-docs-after-undo"},
        {"op": "showTab", "path": interface, "label": "A-interface-tab"},
        {"op": "open", "path": client, "label": "A-show-client"},
        {"op": "bufferText", "label": "A-client-buffer"},
        # B: rename, look at the tab (a click on it), then undo.
        dict(rename, label="B-rename"),
        {"op": "showTab", "path": interface, "label": "B-interface-tab-after-rename"},
        {"op": "undoRefactoring", "label": "B-undo"},
        {"op": "showTab", "path": interface, "label": "B-interface-tab-after-undo"},
        {"op": "documents", "label": "B-docs-after-undo"},
        {"op": "stallMark", "label": "stalls"},
    ]


def by_label(report):
    return {step["label"]: step for step in report["steps"]}


def evaluate_main(report, project, release):
    steps = by_label(report)
    client = f"{project}/app/src/main/java/{JAVA}/app/ApplyClient.java"
    interface = f"{project}/api/src/main/java/{JAVA}/api/WidgetProcessor.java"
    alpha = f"{project}/core/src/main/java/{JAVA}/core/processors/AlphaProcessor.java"

    check("profile is isolated", report["processName"].startswith("UmbraAuditProbe"))
    indexed = steps["wait-indexed"]
    check("project open and its classes are in the index", indexed.get("classResolved") is True,
          f"{indexed['ms']:.0f} ms after typing started; platform classes {indexed.get('hasPlatformClasses')}, canProveAbsence {indexed.get('canProveAbsence')}")

    typing = steps["type-during-index"]
    info(f"typing during index: {typing['characters']} chars, insertText p50 {typing['insertTextP50Ms']:.2f} ms, "
         f"p95 {typing['insertTextP95Ms']:.2f} ms, max {typing['insertTextMaxMs']:.2f} ms (synchronous cost only)")

    for label in ("go-to-definition", "go-to-definition-at-end"):
        definition = steps[label]
        check(f"{label}: lands on WidgetProcessor.apply",
              definition.get("file", "").endswith("WidgetProcessor.java") and "apply/*CARET:processor-apply*/(Widget input)" in definition.get("lineText", ""),
              f"moved={definition.get('moved')} {os.path.basename(definition.get('file', ''))}:{definition.get('line')}, "
              f"handled={definition.get('handled')}, after {definition.get('movedAfterMs', 0):.0f} ms")
    plain = steps["go-to-definition-identifier-end"]
    check("go to definition with the caret right after an identifier (`widget|;`) goes to its declaration",
          plain.get("moved") and "Widget widget)" in plain.get("lineText", ""),
          f"moved={plain.get('moved')} line {plain.get('line')}: {plain.get('lineText', '').strip()[:60]}")
    check("navigate back returns to ApplyClient", steps["navigate-back"].get("file", "").endswith("ApplyClient.java") and steps["navigate-back"].get("moved"),
          f"handled={steps['navigate-back'].get('handled')} moved={steps['navigate-back'].get('moved')}")
    check("navigate forward returns to WidgetProcessor", steps["navigate-forward"].get("file", "").endswith("WidgetProcessor.java") and steps["navigate-forward"].get("moved"),
          f"handled={steps['navigate-forward'].get('handled')} moved={steps['navigate-forward'].get('moved')}")

    completion = steps["completion-dot"]
    check("completion popup drew with the expected members", completion.get("ok") and completion.get("expectedPresent"),
          f"{completion.get('itemCount')} items: {', '.join(completion.get('items', [])[:8])}")
    if "triggerToPanelDrawMs" in completion:
        draw = completion["triggerToPanelDrawMs"]
        text = f"keystroke to the panel's first draw {draw:.1f} ms (presented {completion.get('triggerToPresentedMs', 0):.1f} ms)"
        if release:
            check("completion popup first draw under 100 ms", draw < 100, text + "; " + BEST_CASE)
        else:
            info(text + " (Debug build: not a measurement)")

    before = steps["files-before-rename"]["files"]
    after = steps["files-after-rename"]["files"]
    undone = steps["files-after-undo"]["files"]
    rename = steps["rename-apply"]
    check("rename ran through the window and recorded one undo transaction", rename.get("ok"), json.dumps({k: v for k, v in rename.items() if k in ("promptAnswered", "previewSheetBypassed")}))
    info(f"rename transaction '{rename.get('transactionName')}' recorded files {rename.get('transactionFiles')}; "
         f"failure {rename.get('renameFailure')!r}; notifications {rename.get('notifications')}")
    check("rename changed the closed interface and implementation on disk (neither open)",
          "transform/*CARET:processor-apply*/" in after[interface]["text"] and "transform/*CARET:alpha-apply*/" in after[alpha]["text"]
          and after[interface]["text"] != before[interface]["text"])
    check("rename changed the open buffer", "processor.transform/*CARET:call-apply*/" in steps["buffer-after-rename"]["text"])
    check("undo restored the closed files byte for byte",
          undone[interface]["text"] == before[interface]["text"] and undone[alpha]["text"] == before[alpha]["text"])
    check("undo restored the open buffer byte for byte",
          steps["buffer-after-undo"]["text"] == steps["buffer-before-rename"]["text"])
    check("one undo (not several) took the refactoring back", steps["undo-rename"].get("ok"))

    stalls = report["stalls"]
    line = (f"main thread busy per run-loop pass: {stalls['busyPasses']} passes, worst {stalls['busyWorstMs']:.0f} ms, "
            f"{stalls['busyOver50']} over 50 ms, {stalls['busyOver200']} over 200 ms")
    # Not a pass/fail: at project open the two monitors disagree (see the README, "Unresolved"), so a verdict on
    # "no stall over 200 ms" would be a guess. Both are printed.
    info(line + ("" if release else " (Debug build: not a measurement)") + "; UNRESOLVED, see README")
    info(f"heartbeat from another thread (includes scheduling delay, validated only by monitor-check): worst {stalls['worstMs']:.0f} ms, "
         f"{stalls['over200']} over 200 ms")
    first = steps.get("open-client", {})
    info(f"first open: openDocument {first.get('openDocumentMs', 0):.0f} ms, host {first.get('hostMs', 0):.0f} ms, "
         f"waitLoaded {first.get('waitLoadedMs', 0):.0f} ms")
    for event in stalls["events"]:
        if event["ms"] >= 200:
            info(f"stall {event['ms']:.0f} ms during '{event['label']}' at +{event['atMs']:.0f} ms")


def evaluate_background_tab(report, project, release):
    steps = by_label(report)
    p = paths(project)
    interface = p["interface"]

    def document(label):
        # The app standardizes /private/var to /var; match on the file name.
        return next((d for d in steps[label]["documents"] if d["path"].endswith("/api/src/main/java/com/umbra/audit/api/WidgetProcessor.java")), None)

    before, after_rename, after_undo = document("docs-before"), document("A-docs-after-rename"), document("A-docs-after-undo")
    info(f"interface tab before the rename: {before}")
    info(f"interface tab after the rename: {after_rename}")
    info(f"interface tab after the undo (not shown yet): {after_undo}")
    check("the interface is an open, clean tab that no pane shows (setup)", before is not None and not before["dirty"])
    check("A: rename ran and recorded a transaction touching the interface",
          steps["A-rename"].get("ok") and "WidgetProcessor.java" in steps["A-rename"].get("transactionFiles", []),
          f"files {steps['A-rename'].get('transactionFiles')}")
    info(f"A after rename: dirty={after_rename and after_rename['dirty']}, after undo: dirty={after_undo and after_undo['dirty']}")
    check("A: undo took the refactoring back", steps["A-undo"].get("ok"))
    tab = steps["A-interface-tab"]
    check("A: after the undo the interface tab shows the original text",
          tab.get("ok") and "apply/*CARET:processor-apply*/" in tab.get("text", "") and "transform" not in tab.get("text", ""),
          f"dirty={tab.get('dirty')}; lines {[l.strip() for l in tab.get('text', '').splitlines() if 'apply' in l or 'transform' in l][:3]}")
    check("B: the tab shows the renamed text when it is selected", "transform/*CARET:processor-apply*/" in steps["B-interface-tab-after-rename"].get("text", ""))
    check("B: undo after selecting that tab took the refactoring back", steps["B-undo"].get("ok"),
          "refused: the tab's text was not what the transaction recorded" if not steps["B-undo"].get("ok") else "")
    tab = steps["B-interface-tab-after-undo"]
    check("B: after that undo the interface tab shows the original text",
          tab.get("ok") and "apply/*CARET:processor-apply*/" in tab.get("text", "") and "transform" not in tab.get("text", ""),
          f"dirty={tab.get('dirty')}; lines {[l.strip() for l in tab.get('text', '').splitlines() if 'apply' in l or 'transform' in l][:3]}")
    stalls = report["stalls"]
    info(f"main-thread heartbeat: worst {stalls['worstMs']:.0f} ms, {stalls['over200']} over 200 ms")


def steps_first_open(project):
    """Which part of the first open stalls the main thread: the editor host, or the Java grammar."""
    p = paths(project)
    manifest = f"{project}/MANIFEST.txt"
    return [
        {"op": "openFolder", "path": project, "label": "open-folder"},
        {"op": "wait", "seconds": 1.5, "label": "settle-before-open"},
        {"op": "open", "path": manifest, "label": "open-text-first"},
        {"op": "wait", "seconds": 1.0, "label": "settle-1"},
        {"op": "open", "path": p["client"], "label": "open-java-first"},
        {"op": "wait", "seconds": 1.0, "label": "settle-2"},
        {"op": "open", "path": p["interface"], "label": "open-java-second"},
        {"op": "wait", "seconds": 1.0, "label": "settle-3"},
        {"op": "stallMark", "label": "stalls"},
    ]


def steps_no_folder(project):
    """Control for first-open: the same opens with no project folder, so project loading is not in the run."""
    p = paths(project)
    return [
        {"op": "wait", "seconds": 1.5, "label": "settle-before-open"},
        {"op": "open", "path": f"{project}/MANIFEST.txt", "label": "open-text-first"},
        {"op": "wait", "seconds": 1.0, "label": "settle-1"},
        {"op": "open", "path": p["client"], "label": "open-java-first"},
        {"op": "wait", "seconds": 1.0, "label": "settle-2"},
        {"op": "open", "path": p["interface"], "label": "open-java-second"},
        {"op": "wait", "seconds": 1.0, "label": "settle-3"},
        {"op": "stallMark", "label": "stalls"},
    ]


def steps_monitor_check(project):
    """Known answers for the two stall monitors: a 300 ms block on the main thread, then every core busy while it idles."""
    return [
        {"op": "wait", "seconds": 1.0, "label": "quiet-baseline"},
        {"op": "blockMain", "seconds": 0.3, "label": "known-300ms-block"},
        {"op": "wait", "seconds": 0.5, "label": "quiet-after-block"},
        {"op": "burnCPU", "seconds": 1.0, "label": "cpu-saturated-main-idle"},
        {"op": "wait", "seconds": 0.5, "label": "quiet-end"},
        {"op": "stallMark", "label": "stalls"},
    ]


def evaluate_monitor_check(report, project, release):
    stalls = report["stalls"]

    def worst(events, label):
        return max((e["ms"] for e in events if e["label"] == label), default=0.0)

    for name, events in (("heartbeat", stalls["events"]), ("run-loop observer", stalls["busyEvents"])):
        block, burn, quiet = worst(events, "known-300ms-block"), worst(events, "cpu-saturated-main-idle"), worst(events, "quiet-baseline")
        check(f"{name}: sees the 300 ms main-thread block as 270-400 ms", 270 <= block <= 400, f"{block:.0f} ms")
        check(f"{name}: reports nothing over 100 ms while every core is busy and the main thread idles", burn < 100, f"{burn:.0f} ms")
        check(f"{name}: reports nothing over 100 ms in the quiet baseline", quiet < 100, f"{quiet:.0f} ms")


def evaluate_first_open(report, project, release):
    steps = by_label(report)
    for label in ("open-text-first", "open-java-first", "open-java-second"):
        step = steps[label]
        info(f"{label}: openDocument {step.get('openDocumentMs', 0):.0f} ms, host {step.get('hostMs', 0):.0f} ms, "
             f"waitLoaded {step.get('waitLoadedMs', 0):.0f} ms")
    stalls = report["stalls"]
    for event in stalls["events"]:
        info(f"stall {event['ms']:.0f} ms during '{event['label']}' at +{event['atMs']:.0f} ms")
    info(f"main thread busy per pass: worst {stalls['busyWorstMs']:.0f} ms, {stalls['busyOver200']} over 200 ms; "
         f"heartbeat: worst {stalls['worstMs']:.0f} ms, {stalls['over200']} over 200 ms ({BEST_CASE})")


def steps_gutter_run(project):
    """The gutter's Run control in a Gradle project (the fixture root): the click, the menu, and what choosing Run does."""
    sample = f"{project}/debug-sample/PauseHere.java"
    return [
        {"op": "openFolder", "path": project, "label": "open-folder"},
        {"op": "open", "path": sample, "label": "open-sample"},
        {"op": "wait", "seconds": 2.0, "label": "markers-settle"},
        {"op": "gutterClick", "before": "public static void main", "name": "Run", "seconds": 8, "label": "click-run"},
        {"op": "runState", "label": "run-state"},
        {"op": "dismissSheet", "label": "dismiss-sheet"},
    ]


def steps_gutter_run_plain(project):
    """The same click where the folder is not a Gradle project, so Run is a plain Java run session."""
    sample = f"{project}/debug-sample"
    return [
        {"op": "openFolder", "path": sample, "label": "open-folder"},
        {"op": "open", "path": f"{sample}/PauseHere.java", "label": "open-sample"},
        {"op": "wait", "seconds": 2.0, "label": "markers-settle"},
        {"op": "gutterClick", "before": "public static void main", "name": "Run", "seconds": 20, "label": "click-run"},
        {"op": "wait", "seconds": 1.5, "label": "program-output"},
        {"op": "runState", "label": "run-state"},
        {"op": "stopRuns", "label": "stop"},
    ]


def _gutter_menu_checks(click):
    check("gutter: the click reached the line-marker column", click.get("hitView", "").startswith("GutterLineMarkerView"),
          f"hit {click.get('hitView')}")
    titles = click.get("menuItems", [])
    check("gutter: the click opened the Run / Debug menu", any(t.startswith("Run") for t in titles) and any(t.startswith("Debug") for t in titles),
          click.get("error", str(titles)))
    info(f"click to menu {click.get('clickToMenuMs', 0):.1f} ms; delivered by: {click.get('path')} "
         f"(window key: {click.get('windowWasKey')}, app active: {click.get('appWasActive')}; {BEST_CASE})")


def evaluate_gutter_run(report, project, release):
    steps = by_label(report)
    _gutter_menu_checks(steps["click-run"])
    state = steps["run-state"]
    sheet = state.get("sheet", [])
    info(f"after choosing Run: sheet {sheet}; Gradle console: {state.get('gradleConsoleTail', '')!r}")
    check("gutter (Gradle project): choosing Run asks to trust the build scripts, as it should in an untrusted project",
          any("Trust" in t for t in sheet), str(sheet))
    check("gutter (Gradle project): the sheet could be answered", steps["dismiss-sheet"].get("ok") is True)


def evaluate_gutter_run_plain(report, project, release):
    steps = by_label(report)
    click = steps["click-run"]
    _gutter_menu_checks(click)
    check("gutter (plain folder): choosing Run starts a run session", click.get("sessionCount", 0) >= 1,
          click.get("sessionStatus", click.get("error", "no session")))
    state = steps["run-state"]
    log_text = state.get("sessionLog", "")
    check("gutter (plain folder): the program ran and printed 42", "42" in log_text.splitlines(), repr(log_text[-300:]))
    info(f"menu item to running session {click.get('menuToSessionMs', 0):.0f} ms; status {state.get('sessionStatus')}; "
         f"command {state.get('sessionCommand', '')[:200]}")


def steps_test_discovery(project):
    """The gutter's run buttons for a Java test and a Swift test."""
    root = f"{project}/test-discovery"
    java = f"{root}/src/test/java/probe/ProbeTest.java"
    swift = f"{root}/MathTests.swift"
    os.makedirs(os.path.dirname(java))
    with open(java, "w") as file:
        file.write("package probe;\npublic class ProbeTest {\n    @Test public void probeAdds() {}\n}\n")
    with open(swift, "w") as file:
        file.write("import XCTest\nfinal class MathTests: XCTestCase {\n    func testAdd() {}\n}\n"
                    "@Suite struct ParserTests {\n    @Test func parses() {}\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "open", "path": java, "label": "open-java"},
        {"op": "runnables", "expect": ["probeAdds()", "ProbeTest"], "seconds": 8, "label": "java"},
        {"op": "open", "path": swift, "label": "open-swift"},
        {"op": "runnables", "expect": ["testAdd()", "MathTests", "parses()", "ParserTests"], "seconds": 4, "label": "swift"},
    ]


def evaluate_test_discovery(report, project, release):
    for label, names in (("java", ["probeAdds()", "ProbeTest"]), ("swift", ["testAdd()", "MathTests", "parses()", "ParserTests"])):
        step = by_label(report)[label]
        labels = step.get("labels") or []
        check(f"the {label} gutter offers each discovered test",
              step.get("ok") is True and all(any(name in item for item in labels) for name in names),
              f"{labels}")


def steps_test_one(project):
    """Run one XCTest from the gutter and leave the other test unrun."""
    root = f"{project}/test-one"
    os.makedirs(f"{root}/Tests/ProbePkgTests")
    with open(f"{root}/Package.swift", "w") as file:
        file.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                    "let package = Package(name: \"ProbePkg\", targets: [\n"
                    "    .testTarget(name: \"ProbePkgTests\"),\n"
                    "])\n")
    test = f"{root}/Tests/ProbePkgTests/AddTests.swift"
    with open(test, "w") as file:
        file.write("import XCTest\nfinal class AddTests: XCTestCase {\n"
                    "    func testAdd() { XCTAssertEqual(2 + 3, 5) }\n"
                    "    func testOther() { XCTAssertTrue(false) }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "swiftpm", "seconds": 15, "label": "imported"},
        {"op": "swiftpm", "action": "trust", "label": "trusted"},
        {"op": "open", "path": test, "label": "open-test"},
        {"op": "runnables", "expect": ["testAdd()", "testOther()", "AddTests"], "seconds": 8, "label": "gutter"},
        {"op": "gutterClick", "before": "func testAdd", "name": "Run \u2018testAdd()\u2019", "seconds": 2, "label": "click"},
        {"op": "testResults", "expect": ["testAdd", "passed"], "text": "testOther", "count": 1, "seconds": 180, "label": "results"},
    ]


def evaluate_test_one(report, project, release):
    steps = by_label(report)
    imported = steps["imported"]
    check("the package lists the test target",
          imported.get("ok") is True and "ProbePkgTests" in (imported.get("targets") or []),
          f"targets {imported.get('targets')!r}")
    gutter = steps["gutter"]
    check("the gutter offers both tests",
          gutter.get("ok") is True, f"labels {gutter.get('labels')!r}")
    click = steps["click"]
    check("the gutter menu runs testAdd",
          click.get("ok") is True and str(click.get("chose", "")).startswith("Run"),
          f"chose {click.get('chose')!r} error {click.get('error')!r} menu {click.get('menuItems')!r}")
    results = steps["results"]
    cases = results.get("cases") or []
    command = results.get("command") or ""
    check("Test Results lists only testAdd as passed",
          results.get("ok") is True and results.get("passed") == 1 and results.get("failed") == 0
          and any("testAdd" in item and item.endswith("passed") for item in cases)
          and all("testOther" not in item for item in cases)
          and "testAdd" in command and "testOther" not in command,
          f"summary {results.get('summary')!r} cases {cases!r} command {command!r} console {(results.get('console') or '')[-400:]!r}")


def steps_test_suite(project):
    """Run the XCTest class from the gutter so both methods run."""
    root = f"{project}/test-suite"
    os.makedirs(f"{root}/Tests/ProbePkgTests")
    with open(f"{root}/Package.swift", "w") as file:
        file.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                    "let package = Package(name: \"ProbePkg\", targets: [\n"
                    "    .testTarget(name: \"ProbePkgTests\"),\n"
                    "])\n")
    test = f"{root}/Tests/ProbePkgTests/AddTests.swift"
    with open(test, "w") as file:
        file.write("import XCTest\nfinal class AddTests: XCTestCase {\n"
                    "    func testAdd() { XCTAssertEqual(2 + 3, 5) }\n"
                    "    func testOther() { XCTAssertEqual(1, 1) }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "swiftpm", "seconds": 15, "label": "imported"},
        {"op": "swiftpm", "action": "trust", "label": "trusted"},
        {"op": "open", "path": test, "label": "open-test"},
        {"op": "runnables", "expect": ["testAdd()", "testOther()", "AddTests"], "seconds": 8, "label": "gutter"},
        {"op": "gutterClick", "before": "final class AddTests", "name": "Run \u2018AddTests\u2019", "seconds": 2, "label": "click"},
        {"op": "testResults", "expect": ["testAdd", "testOther", "passed"], "count": 2, "seconds": 180, "label": "results"},
    ]


def evaluate_test_suite(report, project, release):
    steps = by_label(report)
    click = steps["click"]
    check("the gutter menu runs the AddTests class",
          click.get("ok") is True and click.get("chose") == "Run \u2018AddTests\u2019",
          f"chose {click.get('chose')!r} menu {click.get('menuItems')!r} error {click.get('error')!r}")
    results = steps["results"]
    cases = results.get("cases") or []
    command = results.get("command") or ""
    check("Test Results lists both methods as passed",
          results.get("ok") is True and results.get("passed") == 2 and results.get("failed") == 0
          and any("testAdd" in item and item.endswith("passed") for item in cases)
          and any("testOther" in item and item.endswith("passed") for item in cases)
          and command.endswith("ProbePkgTests.AddTests") and "/test" not in command,
          f"summary {results.get('summary')!r} cases {cases!r} command {command!r}")


def steps_java_suite(project):
    """Run one JUnit class from the gutter and leave the other class unrun."""
    root = f"{project}/java-suite"
    os.makedirs(f"{root}/src/test/java/probe")
    with open(f"{root}/settings.gradle", "w") as file:
        file.write("rootProject.name = 'probe'\n")
    with open(f"{root}/build.gradle", "w") as file:
        file.write("plugins { id 'java' }\n"
                    "repositories { mavenCentral() }\n"
                    "dependencies { testImplementation 'junit:junit:4.13.2' }\n")
    probe = f"{root}/src/test/java/probe/ProbeTest.java"
    with open(probe, "w") as file:
        file.write("package probe;\nimport org.junit.Test;\nimport static org.junit.Assert.*;\n"
                    "public class ProbeTest {\n"
                    "    @Test public void probeAdds() { assertEquals(5, 2 + 3); }\n"
                    "    @Test public void probeKeeps() { assertEquals(1, 1); }\n}\n")
    with open(f"{root}/src/test/java/probe/OtherTest.java", "w") as file:
        file.write("package probe;\nimport org.junit.Test;\nimport static org.junit.Assert.*;\n"
                    "public class OtherTest {\n"
                    "    @Test public void probeSkipped() { assertTrue(false); }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "waitSheet", "seconds": 20, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "waitGradleSynced", "seconds": 240, "label": "synced"},
        {"op": "open", "path": probe, "label": "open-test"},
        {"op": "runnables", "expect": ["probeAdds()", "probeKeeps()", "ProbeTest"], "seconds": 8, "label": "gutter"},
        {"op": "gutterClick", "before": "public class ProbeTest", "name": "Run \u2018ProbeTest\u2019", "seconds": 2, "label": "click"},
        {"op": "testResults", "expect": ["probeAdds", "probeKeeps", "passed"], "text": "probeSkipped", "seconds": 180, "label": "results"},
    ]


def evaluate_java_suite(report, project, release):
    steps = by_label(report)
    click = steps["click"]
    check("the gutter menu runs the ProbeTest class",
          click.get("ok") is True and click.get("chose") == "Run \u2018ProbeTest\u2019",
          f"chose {click.get('chose')!r} menu {click.get('menuItems')!r} error {click.get('error')!r}")
    results = steps["results"]
    cases = results.get("cases") or []
    console = results.get("console") or ""
    check("Test Results lists both ProbeTest methods and not the other class",
          results.get("ok") is True and results.get("failed") == 0
          and any("probeAdds" in item and "passed" in item for item in cases)
          and any("probeKeeps" in item and "passed" in item for item in cases)
          and all("probeSkipped" not in item for item in cases)
          and "probeSkipped" not in console,
          f"summary {results.get('summary')!r} passed {results.get('passed')!r} cases {cases!r} "
          f"command {results.get('command')!r} console {console[-500:]!r}")


def steps_test_failure(project):
    """Run a failing XCTest from the gutter and open its assertion line."""
    root = f"{project}/test-failure"
    os.makedirs(f"{root}/Tests/ProbePkgTests")
    with open(f"{root}/Package.swift", "w") as file:
        file.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                    "let package = Package(name: \"ProbePkg\", targets: [\n"
                    "    .testTarget(name: \"ProbePkgTests\"),\n"
                    "])\n")
    test = f"{root}/Tests/ProbePkgTests/AddTests.swift"
    with open(test, "w") as file:
        file.write("import XCTest\nfinal class AddTests: XCTestCase {\n"
                    "    func testAdd() {\n        XCTAssertEqual(2 + 3, 4)\n    }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "swiftpm", "seconds": 15, "label": "imported"},
        {"op": "swiftpm", "action": "trust", "label": "trusted"},
        {"op": "open", "path": test, "label": "open-test"},
        {"op": "runnables", "expect": ["testAdd()", "AddTests"], "seconds": 8, "label": "gutter"},
        {"op": "gutterClick", "before": "func testAdd", "name": "Run \u2018testAdd()\u2019", "seconds": 2, "label": "click"},
        {"op": "testResults", "expect": ["testAdd", "failed"], "seconds": 180, "label": "results"},
        {"op": "openFailure", "count": 4, "seconds": 4, "label": "opened"},
    ]


def evaluate_test_failure(report, project, release):
    steps = by_label(report)
    results = steps["results"]
    cases = results.get("cases") or []
    check("Test Results lists the failed assertion",
          any("testAdd" in item and item.endswith("failed") for item in cases),
          f"summary {results.get('summary')!r} cases {cases!r}")
    opened = steps["opened"]
    check("opening the failure lands on the assertion line",
          opened.get("ok") is True and opened.get("file") == "AddTests.swift" and opened.get("line") == 4
          and opened.get("sourceLine") == 4,
          f"opened {opened}")


def steps_java_failure(project):
    """Run a failing JUnit method and open the assertion from its stack frame."""
    root = f"{project}/java-failure"
    os.makedirs(f"{root}/src/test/java/probe")
    with open(f"{root}/settings.gradle", "w") as file:
        file.write("rootProject.name = 'probe'\n")
    with open(f"{root}/build.gradle", "w") as file:
        file.write("plugins { id 'java' }\n"
                    "repositories { mavenCentral() }\n"
                    "dependencies { testImplementation 'junit:junit:4.13.2' }\n")
    test = f"{root}/src/test/java/probe/ProbeTest.java"
    with open(test, "w") as file:
        file.write("package probe;\nimport org.junit.Test;\nimport static org.junit.Assert.*;\n"
                    "public class ProbeTest {\n"
                    "    @Test public void probeAdds() {\n"
                    "        assertEquals(4, 2 + 3);\n"
                    "    }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "waitSheet", "seconds": 20, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "waitGradleSynced", "seconds": 240, "label": "synced"},
        {"op": "open", "path": test, "label": "open-test"},
        {"op": "runnables", "expect": ["probeAdds()", "ProbeTest"], "seconds": 8, "label": "gutter"},
        {"op": "gutterClick", "before": "void probeAdds", "name": "Run \u2018probeAdds()\u2019", "seconds": 2, "label": "click"},
        {"op": "openGradleFailure", "name": "probeAdds", "text": "ProbeTest.java", "count": 6, "seconds": 180, "label": "opened"},
    ]


def evaluate_java_failure(report, project, release):
    steps = by_label(report)
    click = steps["click"]
    check("the gutter menu runs the failing method",
          click.get("ok") is True and str(click.get("chose", "")).startswith("Run"),
          f"chose {click.get('chose')!r} error {click.get('error')!r}")
    opened = steps["opened"]
    check("the stack frame opens the assertion",
          opened.get("ok") is True and opened.get("file") == "ProbeTest.java" and opened.get("line") == 6,
          f"opened {opened}")


def steps_xcode_failure(project):
    """Create a macOS app, fail one XCTest, and open the assertion from Test Results."""
    parent = f"{project}/xcode-failure"
    os.makedirs(parent)
    root = f"{parent}/FlowApp"
    test = f"{root}/Tests/FlowAppTests.swift"
    source = "import XCTest\nfinal class FlowAppTests: XCTestCase {\n    func testExample() {\n        XCTFail(\"audit assertion\")\n    }\n}\n"
    return [
        {"op": "createProject", "path": parent, "name": "FlowApp", "text": "swift.xcode.macos-app", "label": "created"},
        {"op": "writeFile", "path": test, "text": source, "label": "failing-test"},
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "xcode", "action": "trust", "seconds": 8, "label": "trusted"},
        {"op": "open", "path": test, "label": "open-test"},
        {"op": "runnables", "expect": ["testExample()", "FlowAppTests"], "seconds": 8, "label": "gutter"},
        {"op": "gutterClick", "before": "func testExample", "name": "Run \u2018testExample()\u2019", "seconds": 2, "label": "click"},
        {"op": "testResults", "expect": ["testExample", "failed"], "seconds": 480, "label": "results"},
        {"op": "openFailure", "count": 4, "seconds": 4, "label": "opened"},
    ]


def evaluate_xcode_failure(report, project, release):
    steps = by_label(report)
    created = steps["created"]
    check("the macOS app project is created", created.get("ok") is True, f"created {created}")
    trusted = steps["trusted"]
    check("the Xcode project lists a test target",
          trusted.get("ok") is True and any(name.endswith("Tests") for name in (trusted.get("targets") or [])),
          f"targets {trusted.get('targets')!r} error {trusted.get('error')!r}")
    results = steps["results"]
    cases = results.get("cases") or []
    check("Test Results lists the failed Xcode test",
          any("testExample" in item and item.endswith("failed") for item in cases),
          f"summary {results.get('summary')!r} cases {cases!r} command {results.get('command')!r} "
          f"console {(results.get('console') or '')[-500:]!r}")
    opened = steps["opened"]
    check("opening the Xcode failure lands on the assertion",
          opened.get("ok") is True and opened.get("file") == "FlowAppTests.swift" and opened.get("line") == 4
          and "audit assertion" in (opened.get("message") or ""),
          f"opened {opened}")


def git_run(args, cwd):
    subprocess.run(["/usr/bin/git", *args], cwd=cwd, check=True, stdout=subprocess.DEVNULL)


def steps_git_workflow(project):
    """Stage, commit, amend, fetch, merge, push, check out a remote branch, and open file history."""
    root = f"{project}/git-workflow"
    remote = f"{project}/git-remote"
    clone = f"{project}/git-clone"
    os.makedirs(root)
    git_run(["init", "-q", "-b", "main"], root)
    for args in (
        ["config", "user.name", "Probe"],
        ["config", "user.email", "probe@example.com"],
        ["config", "commit.gpgsign", "false"],
    ):
        git_run(args, root)
    note = f"{root}/note.txt"
    with open(note, "w", encoding="utf-8") as handle:
        handle.write("base\n")
    git_run(["add", "note.txt"], root)
    git_run(["commit", "-q", "-m", "base"], root)
    os.makedirs(remote)
    git_run(["init", "-q", "--bare", "-b", "main", remote], project)
    git_run(["remote", "add", "origin", remote], root)
    git_run(["push", "-q", "-u", "origin", "main"], root)
    git_run(["clone", "-q", remote, clone], project)
    for args in (
        ["config", "user.name", "Mate"],
        ["config", "user.email", "mate@example.com"],
        ["config", "commit.gpgsign", "false"],
    ):
        git_run(args, clone)
    git_run(["switch", "-q", "-c", "topic"], clone)
    with open(f"{clone}/t.txt", "w", encoding="utf-8") as handle:
        handle.write("topic\n")
    git_run(["add", "t.txt"], clone)
    git_run(["commit", "-q", "-m", "topic work"], clone)
    git_run(["push", "-q", "-u", "origin", "topic"], clone)
    git_run(["switch", "-q", "main"], clone)
    with open(f"{clone}/remote.txt", "w", encoding="utf-8") as handle:
        handle.write("remote\n")
    git_run(["add", "remote.txt"], clone)
    git_run(["commit", "-q", "-m", "remote work"], clone)
    git_run(["push", "-q"], clone)
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "git", "action": "ready", "name": "main", "expect": ["base"], "seconds": 20, "label": "ready"},
        {"op": "writeFile", "path": note, "text": "edited\n", "label": "edited"},
        {"op": "git", "action": "refresh", "name": "note.txt", "seconds": 15, "label": "dirty"},
        {"op": "git", "action": "stage", "name": "note.txt", "seconds": 15, "label": "staged"},
        {"op": "git", "action": "unstage", "name": "note.txt", "seconds": 15, "label": "unstaged"},
        {"op": "git", "action": "stage", "name": "note.txt", "seconds": 15, "label": "restaged"},
        {"op": "git", "action": "commit", "text": "window commit", "seconds": 20, "label": "committed"},
        {"op": "git", "action": "amend", "name": "window commit", "text": "window amended", "path": "signoff", "seconds": 20, "label": "amended"},
        {"op": "git", "action": "fetch", "name": "main", "text": "Fetched", "count": 1, "seconds": 30, "label": "fetched"},
        {"op": "git", "action": "update", "path": f"{root}/remote.txt", "seconds": 30, "label": "merged"},
        {"op": "git", "action": "history", "name": "note.txt", "expect": ["window amended", "base"], "seconds": 20, "label": "history"},
        {"op": "git", "action": "select", "text": "edited", "seconds": 15, "label": "diff"},
        {"op": "git", "action": "push", "name": "main", "seconds": 30, "label": "pushed"},
        {"op": "git", "action": "checkout", "name": "origin/topic", "seconds": 20, "label": "checked-out"},
    ]


def evaluate_git_workflow(report, project, release):
    steps = by_label(report)
    ready = steps["ready"]
    check("the repository opens on main", ready.get("ok") is True and ready.get("branch") == "main", f"ready {ready}")
    fetched = steps["fetched"]
    check("fetch counts the teammate's commit as behind",
          fetched.get("ok") is True and fetched.get("behind") == 1 and "Fetched" in (fetched.get("action") or ""),
          f"fetched {fetched}")
    merged = steps["merged"]
    check("Update Project merges the remote commit",
          merged.get("ok") is True and merged.get("parents") == 2 and "Merge" in (merged.get("action") or ""),
          f"merged {merged}")
    staged = steps["staged"]
    check("Stage moves the selected file into the index",
          staged.get("ok") is True and "note.txt:staged/-" in (staged.get("changes") or []),
          f"staged {staged}")
    unstaged = steps["unstaged"]
    check("Unstage moves the selected file back out",
          unstaged.get("ok") is True and "note.txt:-/unstaged" in (unstaged.get("changes") or []),
          f"unstaged {unstaged}")
    committed = steps["committed"]
    check("Commit records the message",
          committed.get("ok") is True and (committed.get("commits") or [None])[0] == "window commit",
          f"committed {committed}")
    amended = steps["amended"]
    check("Amend rewrites the last commit and turns itself off",
          amended.get("ok") is True and (amended.get("commits") or [None])[0] == "window amended"
          and amended.get("amend") is False,
          f"amended {amended}")
    message = subprocess.run(
        ["/usr/bin/git", "log", "main", "--format=%B"],
        cwd=f"{project}/git-workflow", check=True, capture_output=True, text=True,
    ).stdout
    check("the amended commit carries the sign-off", "Signed-off-by: Probe <probe@example.com>" in message, message)
    history = steps["history"]
    check("file history lists only that file's commits",
          history.get("ok") is True and history.get("commits") == ["window amended", "base"],
          f"history {history}")
    diff = steps["diff"]
    check("the selected commit's diff shows the edit",
          diff.get("ok") is True and "edited" in (diff.get("detail") or ""),
          f"diff {diff}")
    pushed = steps["pushed"]
    remote_log = subprocess.run(
        ["/usr/bin/git", "--git-dir", f"{project}/git-remote", "log", "--format=%s", "main"],
        check=True, capture_output=True, text=True,
    ).stdout
    check("Push sends the commit to the remote",
          pushed.get("ok") is True and "->" in (pushed.get("action") or "") and "window amended" in remote_log,
          f"pushed {pushed} remote {remote_log!r}")
    checked = steps["checked-out"]
    check("checking out the remote branch creates a tracking branch",
          checked.get("ok") is True and checked.get("branch") == "topic" and checked.get("upstream") == "origin/topic"
          and os.path.isfile(f"{project}/git-workflow/t.txt"),
          f"checked out {checked}")


def steps_git_diff(project):
    """Edit a committed file, read the gutter change stripe, and open both diff layouts."""
    root = f"{project}/git-diff"
    os.makedirs(root)
    git_run(["init", "-q", "-b", "main"], root)
    for args in (
        ["config", "user.name", "Probe"],
        ["config", "user.email", "probe@example.com"],
        ["config", "commit.gpgsign", "false"],
    ):
        git_run(args, root)
    note = f"{root}/note.txt"
    with open(note, "w", encoding="utf-8") as handle:
        handle.write("alpha\nbeta\n")
    git_run(["add", "note.txt"], root)
    git_run(["commit", "-q", "-m", "base"], root)
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "git", "action": "ready", "name": "main", "expect": ["base"], "seconds": 20, "label": "ready"},
        {"op": "open", "path": note, "label": "open-note"},
        {"op": "type", "after": "alpha", "text": " changed", "action": "singleInsertion", "label": "typed"},
        {"op": "diff", "action": "markers", "name": "modified", "seconds": 8, "label": "markers"},
        {"op": "diff", "action": "open", "name": "note.txt", "seconds": 15, "label": "side"},
        {"op": "diff", "action": "layout", "name": "unified", "label": "unified"},
    ]


def evaluate_git_diff(report, project, release):
    steps = by_label(report)
    markers = steps["markers"]
    marks = markers.get("marks") or []
    check("the gutter stripe marks the edited line",
          markers.get("ok") is True and markers.get("stripe") is True and any(item.startswith("1:modified") for item in marks),
          f"markers {markers}")
    side = steps["side"]
    check("the diff opens side by side",
          side.get("ok") is True and side.get("layout") == "sideBySide"
          and side.get("leftHidden") is False and side.get("rightHidden") is False and side.get("unifiedHidden") is True
          and "alpha\n" in (side.get("left") or "") and "changed" not in (side.get("left") or "")
          and "alpha changed" in (side.get("right") or ""),
          f"side {side}")
    unified = steps["unified"]
    check("the unified diff interleaves the old line and the new line",
          unified.get("ok") is True and unified.get("layout") == "unified"
          and unified.get("unifiedHidden") is False and unified.get("leftHidden") is True
          and "alpha\n" in (unified.get("unified") or "") and "alpha changed" in (unified.get("unified") or ""),
          f"unified {unified}")


def steps_nav_access(project):
    """Go to definition of a Swift function and a TypeScript function, then read the text area."""
    root = f"{project}/nav-access"
    os.makedirs(root)
    swift = f"{root}/Probe.swift"
    typescript = f"{root}/Probe.ts"
    with open(swift, "w", encoding="utf-8") as handle:
        handle.write("func probeValue() -> Int {\n    return 1\n}\n\nlet answer = probeValue()\n")
    with open(typescript, "w", encoding="utf-8") as handle:
        handle.write("function probeValue(): number {\n    return 1\n}\n\nconst answer = probeValue()\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "open", "path": swift, "label": "open-swift"},
        {"op": "select", "after": "let answer = probeValue", "label": "swift-caret"},
        {"op": "action", "action": "goToDefinition", "seconds": 4, "label": "swift-definition"},
        {"op": "access", "label": "access"},
        {"op": "open", "path": typescript, "label": "open-typescript"},
        {"op": "select", "after": "const answer = probeValue", "label": "typescript-caret"},
        {"op": "action", "action": "goToDefinition", "seconds": 4, "label": "typescript-definition"},
    ]


def evaluate_nav_access(report, project, release):
    steps = by_label(report)
    swift = steps["swift-definition"]
    check("Swift go to definition opens the function",
          swift.get("moved") is True and swift.get("line") == 1 and "func probeValue" in (swift.get("lineText") or "")
          and swift.get("file", "").endswith("Probe.swift"),
          f"swift {swift}")
    access = steps["access"]
    check("the editor text area reports its role, name, and selection",
          access.get("ok") is True and access.get("role") == "AXTextArea" and access.get("scrollRole") == "AXScrollArea"
          and access.get("editor") == "Probe.swift, editor" and access.get("selected") == "func"
          and access.get("insertionLine") == 0 and "func probeValue" in (access.get("line") or ""),
          f"access {access}")
    typescript = steps["typescript-definition"]
    check("TypeScript go to definition opens the function",
          typescript.get("moved") is True and typescript.get("line") == 1
          and "function probeValue" in (typescript.get("lineText") or "")
          and typescript.get("file", "").endswith("Probe.ts"),
          f"typescript {typescript}")


def steps_swift_debug(project):
    """Debug a Swift executable from the gutter: breakpoint, stop, step into, over, and out."""
    root = f"{project}/swift-debug"
    os.makedirs(f"{root}/Sources/ProbeDebug")
    with open(f"{root}/Package.swift", "w", encoding="utf-8") as handle:
        handle.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                     "let package = Package(name: \"ProbeDebug\", targets: [\n"
                     "    .executableTarget(name: \"ProbeDebug\"),\n"
                     "])\n")
    source = f"{root}/Sources/ProbeDebug/main.swift"
    with open(source, "w", encoding="utf-8") as handle:
        handle.write("func adjust(_ input: Int) -> Int {\n"
                     "    let shifted = input + 1\n"
                     "    return shifted\n"
                     "}\n"
                     "\n"
                     "print(\"probe-out\")\n"
                     "let value = 21\n"
                     "let doubled = adjust(value)\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "swiftpm", "seconds": 20, "label": "imported"},
        {"op": "swiftpm", "action": "trust", "label": "trusted"},
        {"op": "open", "path": source, "label": "open-main"},
        {"op": "waitSheet", "seconds": 15, "label": "lsp-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust-lsp"},
        {"op": "runnables", "expect": ["main"], "seconds": 8, "label": "gutter"},
        {"op": "gutterClick", "action": "lineNumber", "before": "let value = 21", "label": "breakpoint"},
        {"op": "gutterClick", "before": "func adjust", "name": "Debug", "seconds": 5, "label": "click-debug"},
        {"op": "waitDebugStop", "name": "stopped", "seconds": 180, "label": "stopped"},
        {"op": "debugStep", "action": "stepOver", "seconds": 20, "label": "step-over"},
        {"op": "debugStep", "action": "stepInto", "seconds": 20, "label": "step-into"},
        {"op": "debugStep", "action": "stepOut", "seconds": 20, "label": "step-out"},
        {"op": "stopDebug", "label": "ended"},
    ]


def evaluate_swift_debug(report, project, release):
    steps = by_label(report)
    imported = steps["imported"]
    check("the package lists the executable",
          imported.get("ok") is True and "ProbeDebug" in (imported.get("targets") or []),
          f"targets {imported.get('targets')!r}")
    sheet = steps["lsp-sheet"]
    check("opening the file asks to trust SourceKit-LSP",
          sheet.get("ok") is True and any("SourceKit-LSP" in str(line) for line in (sheet.get("sheet") or [])),
          f"sheet {sheet.get('sheet')!r}")
    trusted = steps["trust-lsp"]
    check("Trust Project dismisses the language-server sheet",
          trusted.get("ok") is True, f"ok {trusted.get('ok')!r}")
    gutter = steps["gutter"]
    check("the gutter offers main", gutter.get("ok") is True, f"labels {gutter.get('labels')!r}")
    bp = steps["breakpoint"]
    check("a line-number click sets a breakpoint",
          bp.get("line") in (bp.get("breakpointLines") or []),
          f"line {bp.get('line')} breakpoints {bp.get('breakpointLines')!r}")
    click = steps["click-debug"]
    check("the gutter menu offers Debug",
          any(str(item).startswith("Debug") for item in (click.get("menuItems") or [])),
          f"menu {click.get('menuItems')!r} error {click.get('error')!r}")
    stop = steps["stopped"]
    check("the executable stops at the breakpoint",
          stop.get("debugState") == "stopped" and stop.get("stopLine") == bp.get("line")
          and stop.get("stopFile") == "main.swift",
          f"state {stop.get('debugState')!r} line {stop.get('stopLine')} file {stop.get('stopFile')!r} "
          f"failure {stop.get('debugFailure')!r} frames {stop.get('frames')!r}")
    check("the stop lists the caller and the console printed probe-out",
          any("main" in str(frame) for frame in (stop.get("frames") or []))
          and "probe-out" in (stop.get("debugConsole") or ""),
          f"frames {stop.get('frames')!r} console {stop.get('debugConsole')!r}")
    over = steps["step-over"]
    check("step over leaves the breakpoint line",
          over.get("debugState") == "stopped" and over.get("stopLine") != bp.get("line"),
          f"line {over.get('stopLine')} frames {over.get('frames')!r} variables {over.get('variables')!r}")
    into = steps["step-into"]
    check("step into stops inside adjust with its argument",
          into.get("debugState") == "stopped"
          and any("adjust" in str(frame) for frame in (into.get("frames") or []))
          and any("input" in str(item) for item in (into.get("variables") or [])),
          f"line {into.get('stopLine')} frames {into.get('frames')!r} variables {into.get('variables')!r}")
    out = steps["step-out"]
    check("step out returns to the caller",
          out.get("debugState") == "stopped"
          and not any(str(frame).split(":")[0].endswith("adjust") for frame in (out.get("frames") or [])),
          f"line {out.get('stopLine')} frames {out.get('frames')!r}")
    ended = steps["ended"]
    check("Stop ends the session", ended.get("debugActive") is False, f"state {ended.get('debugState')!r}")


def steps_swift_live(project):
    """Run two XCTest methods and read Test Results while the second is still going."""
    root = f"{project}/swift-live"
    os.makedirs(f"{root}/Tests/ProbePkgTests")
    with open(f"{root}/Package.swift", "w", encoding="utf-8") as handle:
        handle.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                     "let package = Package(name: \"ProbePkg\", targets: [\n"
                     "    .testTarget(name: \"ProbePkgTests\"),\n"
                     "])\n")
    test = f"{root}/Tests/ProbePkgTests/AddTests.swift"
    with open(test, "w", encoding="utf-8") as handle:
        handle.write("import XCTest\nfinal class AddTests: XCTestCase {\n"
                     "    func testAdd() { XCTAssertEqual(2 + 3, 5) }\n"
                     "    func testSlow() { Thread.sleep(forTimeInterval: 4); XCTAssertTrue(true) }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "swiftpm", "seconds": 15, "label": "imported"},
        {"op": "swiftpm", "action": "trust", "label": "trusted"},
        {"op": "open", "path": test, "label": "open-test"},
        {"op": "waitSheet", "seconds": 15, "label": "lsp-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust-lsp"},
        {"op": "runnables", "expect": ["AddTests"], "seconds": 8, "label": "gutter"},
        {"op": "gutterClick", "before": "class AddTests", "name": "Run \u2018AddTests\u2019", "seconds": 2, "label": "click"},
        {"op": "testResults", "action": "live", "expect": ["testAdd", "passed"], "text": "testSlow", "seconds": 180, "label": "live"},
        {"op": "testResults", "expect": ["testAdd", "testSlow", "passed"], "count": 2, "seconds": 30, "label": "finished"},
    ]


def evaluate_swift_live(report, project, release):
    steps = by_label(report)
    click = steps["click"]
    check("the gutter menu runs AddTests",
          click.get("ok") is True and str(click.get("chose", "")).startswith("Run"),
          f"chose {click.get('chose')!r} menu {click.get('menuItems')!r}")
    live = steps["live"]
    cases = live.get("cases") or []
    check("Test Results lists testAdd while the run is still going",
          live.get("ok") is True and live.get("running") is True
          and any("testAdd" in item and "passed" in item for item in cases)
          and all("testSlow" not in item for item in cases),
          f"running {live.get('running')!r} summary {live.get('summary')!r} cases {cases!r}")
    finished = steps["finished"]
    done = finished.get("cases") or []
    check("both tests are listed once the run finishes",
          finished.get("ok") is True and finished.get("passed") == 2
          and any("testSlow" in item and "passed" in item for item in done),
          f"summary {finished.get('summary')!r} cases {done!r}")


def steps_xcode_live(project):
    """Run two Xcode tests and read Test Results while the second is still going."""
    parent = f"{project}/xcode-live"
    os.makedirs(parent)
    root = f"{parent}/FlowApp"
    test = f"{root}/Tests/FlowAppTests.swift"
    source = ("import XCTest\nfinal class FlowAppTests: XCTestCase {\n"
              "    func testAdd() { XCTAssertEqual(2 + 3, 5) }\n"
              "    func testSlow() { Thread.sleep(forTimeInterval: 4); XCTAssertTrue(true) }\n}\n")
    return [
        {"op": "createProject", "path": parent, "name": "FlowApp", "text": "swift.xcode.macos-app", "label": "created"},
        {"op": "writeFile", "path": test, "text": source, "label": "tests"},
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "xcode", "action": "trust", "seconds": 8, "label": "trusted"},
        {"op": "open", "path": test, "label": "open-test"},
        {"op": "runnables", "expect": ["FlowAppTests", "testAdd()", "testSlow()"], "seconds": 8, "label": "gutter"},
        {"op": "gutterClick", "before": "class FlowAppTests", "name": "Run \u2018FlowAppTests\u2019", "seconds": 2, "label": "click"},
        {"op": "testResults", "action": "live", "expect": ["testAdd", "passed"], "text": "testSlow", "seconds": 420, "label": "live"},
        {"op": "testResults", "expect": ["testAdd", "testSlow", "passed"], "count": 2, "seconds": 60, "label": "finished"},
    ]


def evaluate_xcode_live(report, project, release):
    steps = by_label(report)
    created = steps["created"]
    check("the macOS app project is created", created.get("ok") is True, f"created {created}")
    click = steps["click"]
    check("the gutter menu runs FlowAppTests",
          click.get("ok") is True and str(click.get("chose", "")).startswith("Run"),
          f"chose {click.get('chose')!r} menu {click.get('menuItems')!r}")
    live = steps["live"]
    cases = live.get("cases") or []
    check("Test Results lists testAdd while xcodebuild is still running",
          live.get("ok") is True and live.get("running") is True
          and any("testAdd" in item and "passed" in item for item in cases)
          and all("testSlow" not in item for item in cases),
          f"running {live.get('running')!r} summary {live.get('summary')!r} cases {cases!r} "
          f"console {(live.get('console') or '')[-400:]!r}")
    finished = steps["finished"]
    done = finished.get("cases") or []
    check("both Xcode tests are listed once the run finishes",
          finished.get("ok") is True and finished.get("passed") == 2
          and any("testSlow" in item and "passed" in item for item in done),
          f"summary {finished.get('summary')!r} cases {done!r}")


def steps_swift_test_debug(project):
    """Debug one SwiftPM XCTest method from the gutter and stop inside it."""
    root = f"{project}/swift-test-debug"
    os.makedirs(f"{root}/Tests/ProbePkgTests")
    with open(f"{root}/Package.swift", "w", encoding="utf-8") as handle:
        handle.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                     "let package = Package(name: \"ProbePkg\", targets: [\n"
                     "    .testTarget(name: \"ProbePkgTests\"),\n"
                     "])\n")
    test = f"{root}/Tests/ProbePkgTests/AddTests.swift"
    with open(test, "w", encoding="utf-8") as handle:
        handle.write("import XCTest\nfinal class AddTests: XCTestCase {\n"
                     "    func testAdd() {\n"
                     "        let value = 21\n"
                     "        let doubled = value * 2\n"
                     "        XCTAssertEqual(doubled, 42)\n"
                     "    }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "swiftpm", "seconds": 15, "label": "imported"},
        {"op": "swiftpm", "action": "trust", "label": "trusted"},
        {"op": "open", "path": test, "label": "open-test"},
        {"op": "waitSheet", "seconds": 15, "label": "lsp-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust-lsp"},
        {"op": "runnables", "expect": ["testAdd()"], "seconds": 8, "label": "gutter"},
        {"op": "gutterClick", "action": "lineNumber", "before": "XCTAssertEqual", "label": "breakpoint"},
        {"op": "gutterClick", "before": "func testAdd", "name": "Debug", "seconds": 5, "label": "click-debug"},
        {"op": "waitDebugStop", "name": "stopped", "seconds": 180, "label": "stopped"},
        {"op": "stopDebug", "label": "ended"},
    ]


def evaluate_swift_test_debug(report, project, release):
    steps = by_label(report)
    gutter = steps["gutter"]
    check("the gutter offers testAdd", gutter.get("ok") is True, f"labels {gutter.get('labels')!r}")
    bp = steps["breakpoint"]
    check("a line-number click sets a breakpoint in the test",
          bp.get("line") in (bp.get("breakpointLines") or []),
          f"line {bp.get('line')} breakpoints {bp.get('breakpointLines')!r}")
    click = steps["click-debug"]
    check("the gutter menu offers Debug for the test",
          any(str(item).startswith("Debug") for item in (click.get("menuItems") or [])),
          f"menu {click.get('menuItems')!r} error {click.get('error')!r}")
    stop = steps["stopped"]
    frames = stop.get("frames") or []
    check("the test stops at the breakpoint",
          stop.get("debugState") == "stopped" and stop.get("stopLine") == bp.get("line")
          and stop.get("stopFile") == "AddTests.swift"
          and any("testAdd" in str(frame) for frame in frames),
          f"state {stop.get('debugState')!r} line {stop.get('stopLine')} file {stop.get('stopFile')!r} "
          f"failure {stop.get('debugFailure')!r} frames {frames!r} console {(stop.get('debugConsole') or '')[-300:]!r}")
    check("Variables lists the test local",
          any(str(item).startswith("value ") for item in (stop.get("variables") or [])),
          f"variables {stop.get('variables')!r}")
    ended = steps["ended"]
    check("Stop ends the test debug session", ended.get("debugActive") is False, f"state {ended.get('debugState')!r}")


def steps_js_debug(project):
    """Debug a JavaScript file under node: breakpoint, step over, into, and out."""
    root = f"{project}/js-debug"
    os.makedirs(root)
    with open(f"{root}/package.json", "w", encoding="utf-8") as handle:
        handle.write('{"name":"probe","scripts":{"start":"node main.js"}}\n')
    source = f"{root}/main.js"
    with open(source, "w", encoding="utf-8") as handle:
        handle.write("function adjust(input) {\n"
                     "    const shifted = input + 1\n"
                     "    return shifted\n"
                     "}\n"
                     "console.log(\"probe-out\")\n"
                     "let value = 21\n"
                     "let doubled = adjust(value)\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "open", "path": source, "label": "open-main"},
        {"op": "gutterClick", "action": "lineNumber", "before": "let value = 21", "label": "breakpoint"},
        {"op": "debugActiveFile", "label": "click-debug"},
        {"op": "waitDebugStop", "name": "stopped", "seconds": 60, "label": "stopped"},
        {"op": "debugStep", "action": "stepOver", "seconds": 20, "label": "step-over"},
        {"op": "debugStep", "action": "stepInto", "seconds": 20, "label": "step-into"},
        {"op": "debugStep", "action": "stepOut", "seconds": 20, "label": "step-out"},
        {"op": "stopDebug", "label": "ended"},
    ]


def evaluate_js_debug(report, project, release):
    steps = by_label(report)
    click = steps["click-debug"]
    check("Debug this file is available",
          click.get("canDebug") is True, f"help {click.get('debugHelp')!r} state {click.get('debugState')!r}")
    bp = steps["breakpoint"]
    check("a line-number click sets a breakpoint",
          bp.get("line") in (bp.get("breakpointLines") or []),
          f"line {bp.get('line')} breakpoints {bp.get('breakpointLines')!r}")
    stop = steps["stopped"]
    check("the program stops at the breakpoint",
          stop.get("debugState") == "stopped" and stop.get("stopLine") == bp.get("line")
          and stop.get("stopFile") == "main.js" and stop.get("stopReason") == "breakpoint",
          f"state {stop.get('debugState')!r} line {stop.get('stopLine')} file {stop.get('stopFile')!r} "
          f"reason {stop.get('stopReason')!r} failure {stop.get('debugFailure')!r} "
          f"console {(stop.get('debugConsole') or '')[-300:]!r}")
    over = steps["step-over"]
    check("step over moves to the call",
          over.get("debugState") == "stopped" and over.get("stopLine") != bp.get("line")
          and any(str(item).startswith("value ") and "21" in str(item) for item in (over.get("variables") or [])),
          f"line {over.get('stopLine')} variables {over.get('variables')!r}")
    into = steps["step-into"]
    check("step into enters adjust",
          into.get("debugState") == "stopped"
          and any("adjust" in str(frame) for frame in (into.get("frames") or []))
          and any("input" in str(item) for item in (into.get("variables") or [])),
          f"line {into.get('stopLine')} frames {into.get('frames')!r} variables {into.get('variables')!r}")
    out = steps["step-out"]
    check("step out returns to the caller",
          out.get("debugState") == "stopped"
          and not any(str(frame).split(":")[0] == "adjust" for frame in (out.get("frames") or [])),
          f"line {out.get('stopLine')} frames {out.get('frames')!r}")
    check("the debug console contains the program output",
          "probe-out" in (stop.get("debugConsole") or "") or "probe-out" in (over.get("debugConsole") or "")
          or "probe-out" in (out.get("debugConsole") or ""),
          f"console {(out.get('debugConsole') or '')[-300:]!r}")
    ended = steps["ended"]
    check("Stop ends the session", ended.get("debugActive") is False, f"state {ended.get('debugState')!r}")


def steps_lsp_swift(project):
    """Trust SourceKit-LSP, list its diagnostic, clear it, and go to a definition in another file."""
    root = f"{project}/lsp-swift"
    os.makedirs(f"{root}/Sources/ProbeLSP")
    with open(f"{root}/Package.swift", "w", encoding="utf-8") as handle:
        handle.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                     "let package = Package(name: \"ProbeLSP\", targets: [\n"
                     "    .executableTarget(name: \"ProbeLSP\"),\n"
                     "])\n")
    with open(f"{root}/Sources/ProbeLSP/Lib.swift", "w", encoding="utf-8") as handle:
        handle.write("func probeValue() -> Int {\n    return 1\n}\n")
    source = f"{root}/Sources/ProbeLSP/main.swift"
    with open(source, "w", encoding="utf-8") as handle:
        handle.write("let answer = probeValue()\nlet broken: Int = \"no\"\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "swiftpm", "seconds": 20, "label": "imported"},
        {"op": "swiftpm", "action": "trust", "label": "trusted"},
        {"op": "open", "path": source, "label": "open-main"},
        {"op": "waitSheet", "seconds": 20, "label": "lsp-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust-lsp"},
        {"op": "languageServers", "seconds": 60, "label": "server"},
        {"op": "problems", "name": "error", "count": 1, "seconds": 60, "label": "problems"},
        {"op": "clickProblem", "path": "main.swift", "seconds": 1, "label": "click"},
        {"op": "select", "after": "let answer = probeValue", "label": "caret"},
        {"op": "action", "action": "goToDefinition", "seconds": 20, "label": "definition"},
        {"op": "open", "path": source, "label": "reopen"},
        {"op": "select", "before": "\"no\"", "count": 4, "label": "select-bad"},
        {"op": "type", "text": "21", "action": "singleInsertion", "label": "fix"},
        {"op": "problems", "action": "empty", "seconds": 40, "label": "cleared"},
    ]


def evaluate_lsp_swift(report, project, release):
    steps = by_label(report)
    server = steps["server"]
    check("SourceKit-LSP is connected",
          "sourcekit-lsp:ready" in (server.get("statuses") or []),
          f"statuses {server.get('statuses')!r} summary {server.get('summary')!r}")
    rows = steps["problems"].get("rows", [])
    lsp = [row for row in rows if row.get("file") == "main.swift" and row.get("source") == "sourcekit-lsp"]
    check("SourceKit-LSP lists the type error", len(lsp) >= 1,
          f"rows {rows!r} editor {steps['problems'].get('editor')!r} "
          f"features {steps['server'].get('features')!r} "
          f"uris {steps['problems'].get('diagnosticURIs')!r} log {(steps['problems'].get('serverLog') or '')[-400:]!r}")
    click = steps["click"]
    check("clicking that row opens the error",
          click.get("ok", True) and os.path.basename(click.get("file", "")) == "main.swift"
          and click.get("line") == click.get("expectedLine"),
          f"click {click}")
    definition = steps["definition"]
    check("go to definition through the connected server opens probeValue",
          definition.get("moved") is True and definition.get("file", "").endswith("Lib.swift")
          and definition.get("line") == 1 and "func probeValue" in (definition.get("lineText") or ""),
          f"definition {definition}")
    remaining = [row for row in steps["cleared"].get("rows", []) if row.get("source") == "sourcekit-lsp"]
    check("fixing the buffer clears the SourceKit diagnostic", not remaining, f"remaining {remaining!r}")


def steps_python_completion(project):
    """Complete a Python member with pylsp connected."""
    root = f"{project}/python-completion"
    os.makedirs(root)
    with open(f"{root}/requirements.txt", "w", encoding="utf-8") as handle:
        handle.write("\n")
    source = f"{root}/box.py"
    with open(source, "w", encoding="utf-8") as handle:
        handle.write("class Box:\n    def radius(self):\n        return 1\n\n"
                     "def run():\n    value = Box()\n    value\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "open", "path": source, "label": "open-box"},
        {"op": "waitSheet", "seconds": 20, "label": "lsp-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust-lsp"},
        {"op": "languageServers", "seconds": 60, "label": "server"},
        {"op": "completion", "after": "value = Box()\n    value", "text": ".", "expect": ["radius"], "seconds": 25, "label": "member"},
    ]


def evaluate_python_completion(report, project, release):
    steps = by_label(report)
    server = steps["server"]
    check("pylsp is connected",
          "pylsp:ready" in (server.get("statuses") or []),
          f"statuses {server.get('statuses')!r} summary {server.get('summary')!r}")
    member = steps["member"]
    items = member.get("items") or []
    check("member completion offers radius",
          member.get("ok") is True and member.get("expectedPresent") is True and any(str(item).startswith("radius") for item in items),
          f"items {items[:12]!r}")


def link_installed_models(root):
    """A real Models directory whose children are the models already installed for this user."""
    installed = os.path.expanduser("~/Library/Application Support/com.umbra.editor/Models")
    parent = os.path.join(root, "home", "Library", "Application Support", "com.umbra.editor")
    os.makedirs(parent, exist_ok=True)
    link = os.path.join(parent, "Models")
    # The catalog lists this folder with an API that does not follow a symlink, so Models
    # itself is a real directory and each installed model is a symlink.
    os.makedirs(link, exist_ok=True)
    if os.path.isdir(installed):
        for name in os.listdir(installed):
            if name.startswith("."):
                continue
            source = os.path.join(installed, name)
            dest = os.path.join(link, name)
            if os.path.isdir(source) and not os.path.lexists(dest):
                os.symlink(source, dest)
    log(f"models catalog {link} -> {os.path.realpath(link) if os.path.lexists(link) else 'missing'} "
        f"entries {os.listdir(link) if os.path.isdir(link) else []}")


def steps_agent_chat(project):
    """Send one message through the agent composer to the installed local model."""
    root = f"{project}/agent-chat"
    os.makedirs(root)
    with open(f"{root}/note.txt", "w", encoding="utf-8") as handle:
        handle.write("probe\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "waitSheet", "seconds": 8, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "agentSend", "name": "mlx-community/Qwen3-0.6B-8bit",
         "text": "Reply with exactly probe-reply. Do not call any tools.", "seconds": 120, "label": "reply"},
    ]


def evaluate_agent_chat(report, project, release):
    steps = by_label(report)
    reply = steps["reply"]
    text = (reply.get("reply") or "").strip()
    check("the agent composer shows a local-model reply",
          reply.get("ok") is True and reply.get("panel") is True and len(text) >= 1,
          f"reply {text[:240]!r} status {reply.get('status')!r} couldSend {reply.get('couldSend')!r} "
          f"models {reply.get('models')!r} rows {reply.get('rows')!r}")


def steps_agent_context(project):
    """Two projects: each send carries that project's open file, and not the other's."""
    first = f"{project}/agent-context-a"
    second = f"{project}/agent-context-b"
    os.makedirs(first)
    os.makedirs(second)
    zeta = f"{first}/zeta-marker.txt"
    beta = f"{second}/beta-marker.txt"
    with open(zeta, "w", encoding="utf-8") as handle:
        handle.write("zeta\n")
    with open(beta, "w", encoding="utf-8") as handle:
        handle.write("beta\n")
    send = {"op": "agentSend", "name": "mlx-community/Qwen3-0.6B-8bit",
            "text": "Which file is active?", "seconds": 90}
    return [
        {"op": "openFolder", "path": first, "action": "disableAutosave", "label": "open-a"},
        {"op": "open", "path": zeta, "label": "open-zeta"},
        {"op": "waitSheet", "seconds": 8, "label": "trust-a"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {**send, "label": "zeta"},
        {"op": "openFolder", "path": second, "action": "replace", "label": "open-b"},
        {"op": "open", "path": beta, "label": "open-beta"},
        {**send, "action": "new", "label": "beta"},
    ]


def evaluate_agent_context(report, project, release):
    steps = by_label(report)
    zeta = steps["zeta"]
    beta = steps["beta"]
    zeta_sent = zeta.get("delivered") or ""
    beta_sent = beta.get("delivered") or ""
    check("the first send includes the open file and the problem counts",
          "Active file: zeta-marker.txt" in zeta_sent and "Problems:" in zeta_sent,
          f"delivered {zeta_sent[:400]!r} context {(zeta.get('context') or '')[:240]!r}")
    check("a new chat in the other project does not carry the first file",
          "Active file: beta-marker.txt" in beta_sent and "zeta-marker" not in beta_sent,
          f"delivered {beta_sent[:400]!r} context {(beta.get('context') or '')[:240]!r}")


def steps_agent_approval(project):
    """The local model asks to run one command; the approval card's Run path allows it."""
    folder = f"{project}/agent-approval"
    os.makedirs(folder)
    with open(f"{folder}/note.txt", "w", encoding="utf-8") as handle:
        handle.write("probe\n")
    return [
        {"op": "openFolder", "path": folder, "action": "disableAutosave", "label": "open"},
        {"op": "waitSheet", "seconds": 8, "label": "trust-wait"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "agentSend", "action": "approve", "name": "mlx-community/Qwen3-0.6B-8bit",
         "text": "Call the run_command tool with this exact command and no other arguments: printf probe-approved",
         "seconds": 150, "label": "approve"},
        {"op": "agentSend", "action": "stop", "name": "mlx-community/Qwen3-0.6B-8bit",
         "text": "Call the run_command tool with this exact command and no other arguments: printf probe-approved",
         "seconds": 150, "label": "stop"},
    ]


def evaluate_agent_approval(report, project, release):
    reply = by_label(report)["approve"]
    command = reply.get("approvalCommand") or ""
    outcome = reply.get("approvalOutcome") or ""
    outputs = " ".join((row.get("output") or "") for row in reply.get("rows") or [])
    check("the approval card asked to run the command",
          command.strip() == "printf probe-approved" and outcome == "Approved",
          f"command {command!r} outcome {outcome!r} status {reply.get('status')!r} rows {reply.get('rows')!r}")
    check("approving it ran the command",
          "probe-approved" in outputs and reply.get("running") is False,
          f"outputs {outputs[:300]!r}")
    stopped = by_label(report)["stop"]
    stop_rows = stopped.get("rows") or []
    stop_outputs = " ".join((row.get("output") or "") for row in stop_rows)
    notices = " ".join(row.get("text") or "" for row in stop_rows if row.get("kind") == "notice")
    check("stop ends the run before the command finishes",
          (stopped.get("approvalCommand") or "").strip() == "printf probe-approved"
          and stopped.get("running") is False
          and "Stopped." in notices
          and "exit code 0" not in stop_outputs,
          f"command {stopped.get('approvalCommand')!r} notices {notices!r} outputs {stop_outputs[:300]!r} rows {stop_rows!r}")


def steps_inline_completion(project):
    """Show a local-model ghost after a Java expression."""
    root = f"{project}/inline-completion"
    os.makedirs(root)
    source = f"{root}/Probe.java"
    with open(source, "w", encoding="utf-8") as handle:
        handle.write("class Probe {\n    int value() {\n        return 20 +\n    }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "open", "path": source, "label": "open-probe"},
        {"op": "waitSheet", "seconds": 8, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "inlineCompletion", "after": "return 20 +", "text": " ",
         "name": "mlx-community/Qwen3-0.6B-8bit", "seconds": 150, "label": "ghost"},
    ]


def evaluate_inline_completion(report, project, release):
    steps = by_label(report)
    ghost = steps["ghost"]
    text = (ghost.get("ghost") or "").strip()
    check("the editor shows a local-model suggestion",
          ghost.get("ok") is True and len(text) >= 1,
          f"ghost {ghost.get('ghost')!r} status {ghost.get('status')!r} models {ghost.get('models')!r} "
          f"root {ghost.get('root')!r} entries {ghost.get('entries')!r}")


def steps_inline_fim(project):
    """Ghost text from a model that fills the hole before the semicolon."""
    root = f"{project}/inline-fim"
    os.makedirs(root)
    source = f"{root}/Probe.java"
    with open(source, "w", encoding="utf-8") as handle:
        handle.write("class Probe {\n    int value() {\n        return 20 + ;\n    }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "open", "path": source, "label": "open-probe"},
        {"op": "waitSheet", "seconds": 8, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "inlineCompletion", "after": "return 20 +", "text": " ",
         "name": "mlx-community/Qwen2.5-Coder-1.5B-4bit", "seconds": 180, "label": "ghost"},
    ]


def evaluate_inline_fim(report, project, release):
    ghost = by_label(report)["ghost"]
    text = (ghost.get("ghost") or "").strip()
    line = ghost.get("line") or ""
    check("a fill-in-the-middle model shows a suggestion before the suffix",
          ghost.get("ok") is True and ghost.get("fim") is True and len(text) >= 1 and ";" in line,
          f"ghost {ghost.get('ghost')!r} fim {ghost.get('fim')} line {line!r} status {ghost.get('status')!r} "
          f"models {ghost.get('models')!r}")


def steps_maven_test_debug(project):
    """Debug one Maven Surefire test from the gutter and stop inside it."""
    root = f"{project}/maven-test-debug"
    os.makedirs(f"{root}/src/test/java/probe")
    with open(f"{root}/pom.xml", "w", encoding="utf-8") as handle:
        handle.write("<project>\n  <modelVersion>4.0.0</modelVersion>\n"
                     "  <groupId>probe</groupId>\n  <artifactId>probe</artifactId>\n  <version>1.0</version>\n"
                     "  <properties>\n    <maven.compiler.release>17</maven.compiler.release>\n"
                     "    <project.build.sourceEncoding>UTF-8</project.build.sourceEncoding>\n  </properties>\n"
                     "  <dependencies>\n    <dependency>\n"
                     "      <groupId>junit</groupId>\n      <artifactId>junit</artifactId>\n"
                     "      <version>4.13.2</version>\n      <scope>test</scope>\n"
                     "    </dependency>\n  </dependencies>\n</project>\n")
    test = f"{root}/src/test/java/probe/ProbeTest.java"
    with open(test, "w", encoding="utf-8") as handle:
        handle.write("package probe;\nimport org.junit.Test;\nimport static org.junit.Assert.*;\n"
                     "public class ProbeTest {\n"
                     "    @Test public void probeAdds() {\n"
                     "        int value = 21;\n"
                     "        int doubled = value * 2;\n"
                     "        assertEquals(42, doubled);\n"
                     "    }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "waitSheet", "seconds": 20, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "mavenToolchain", "seconds": 60, "label": "imported"},
        {"op": "open", "path": test, "label": "open-test"},
        {"op": "runnables", "expect": ["probeAdds()"], "seconds": 20, "label": "gutter"},
        {"op": "gutterClick", "action": "lineNumber", "before": "int doubled", "label": "breakpoint"},
        {"op": "gutterClick", "before": "void probeAdds", "name": "Debug", "seconds": 8, "label": "click-debug"},
        {"op": "waitDebugStop", "name": "stopped", "seconds": 300, "label": "stopped"},
        {"op": "stopDebug", "label": "ended"},
    ]


def evaluate_maven_test_debug(report, project, release):
    steps = by_label(report)
    imported = steps["imported"]
    check("the Maven project was read",
          str(imported.get("sync", "")).startswith("synced") or bool(imported.get("toolchains")),
          f"sync {imported.get('sync')!r} toolchains {imported.get('toolchains')!r}")
    gutter = steps["gutter"]
    check("the gutter offers probeAdds", gutter.get("ok") is True, f"labels {gutter.get('labels')!r}")
    bp = steps["breakpoint"]
    check("a line-number click sets a breakpoint in the test",
          bp.get("line") in (bp.get("breakpointLines") or []),
          f"line {bp.get('line')} breakpoints {bp.get('breakpointLines')!r}")
    click = steps["click-debug"]
    check("the gutter menu offers Debug for the test",
          any(str(item).startswith("Debug") for item in (click.get("menuItems") or [])),
          f"menu {click.get('menuItems')!r} error {click.get('error')!r}")
    stop = steps["stopped"]
    frames = stop.get("frames") or []
    check("the Maven test stops at the breakpoint",
          stop.get("debugState") == "stopped" and stop.get("stopLine") == bp.get("line")
          and stop.get("stopFile") == "ProbeTest.java"
          and any("probeAdds" in str(frame) for frame in frames),
          f"state {stop.get('debugState')!r} line {stop.get('stopLine')} file {stop.get('stopFile')!r} "
          f"failure {stop.get('debugFailure')!r} frames {frames!r} "
          f"console {(stop.get('debugConsole') or stop.get('gradleConsoleTail') or '')[-400:]!r}")
    check("Variables lists the test local",
          any(str(item).startswith("value ") for item in (stop.get("variables") or [])),
          f"variables {stop.get('variables')!r}")
    ended = steps["ended"]
    check("Stop ends the Maven test debug session", ended.get("debugActive") is False, f"state {ended.get('debugState')!r}")


def steps_java_test_debug(project):
    """Debug one JUnit method from the gutter and stop on a line inside it."""
    root = f"{project}/java-test-debug"
    os.makedirs(f"{root}/src/test/java/probe")
    with open(f"{root}/settings.gradle", "w", encoding="utf-8") as handle:
        handle.write("rootProject.name = 'probe'\n")
    with open(f"{root}/build.gradle", "w", encoding="utf-8") as handle:
        handle.write("plugins { id 'java' }\n"
                     "repositories { mavenCentral() }\n"
                     "dependencies { testImplementation 'junit:junit:4.13.2' }\n")
    test = f"{root}/src/test/java/probe/ProbeTest.java"
    with open(test, "w", encoding="utf-8") as handle:
        handle.write("package probe;\nimport org.junit.Test;\nimport static org.junit.Assert.*;\n"
                     "public class ProbeTest {\n"
                     "    @Test public void probeAdds() {\n"
                     "        int value = 21;\n"
                     "        int doubled = value * 2;\n"
                     "        assertEquals(42, doubled);\n"
                     "    }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "waitSheet", "seconds": 20, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "waitGradleSynced", "seconds": 180, "label": "synced"},
        {"op": "open", "path": test, "label": "open-test"},
        {"op": "runnables", "expect": ["probeAdds()"], "seconds": 8, "label": "gutter"},
        {"op": "gutterClick", "action": "lineNumber", "before": "int doubled", "label": "breakpoint"},
        {"op": "gutterClick", "before": "void probeAdds", "name": "Debug", "seconds": 5, "label": "click-debug"},
        {"op": "waitDebugStop", "name": "stopped", "seconds": 180, "label": "stopped"},
        {"op": "stopDebug", "label": "ended"},
    ]


def evaluate_java_test_debug(report, project, release):
    steps = by_label(report)
    synced = steps["synced"]
    check("the Gradle project synced",
          str(synced.get("syncState", "")).startswith("synced"), f"state {synced.get('syncState')!r}")
    gutter = steps["gutter"]
    check("the gutter offers probeAdds", gutter.get("ok") is True, f"labels {gutter.get('labels')!r}")
    bp = steps["breakpoint"]
    check("a line-number click sets a breakpoint in the test",
          bp.get("line") in (bp.get("breakpointLines") or []),
          f"line {bp.get('line')} breakpoints {bp.get('breakpointLines')!r}")
    click = steps["click-debug"]
    check("the gutter menu offers Debug for the test",
          any(str(item).startswith("Debug") for item in (click.get("menuItems") or [])),
          f"menu {click.get('menuItems')!r} error {click.get('error')!r}")
    stop = steps["stopped"]
    frames = stop.get("frames") or []
    check("the test stops at the breakpoint",
          stop.get("debugState") == "stopped" and stop.get("stopLine") == bp.get("line")
          and stop.get("stopFile") == "ProbeTest.java"
          and any("probeAdds" in str(frame) for frame in frames),
          f"state {stop.get('debugState')!r} line {stop.get('stopLine')} file {stop.get('stopFile')!r} "
          f"failure {stop.get('debugFailure')!r} frames {frames!r}")
    check("Variables lists the test local",
          any(str(item).startswith("value ") for item in (stop.get("variables") or [])),
          f"variables {stop.get('variables')!r}")
    ended = steps["ended"]
    check("Stop ends the test debug session",
          ended.get("debugActive") is False, f"state {ended.get('debugState')!r}")


def steps_problems(project):
    """What the Problems panel lists for a file with a syntax error and an unresolved member, and a click on each row."""
    broken = f"{project}/problems/src/main/java/com/umbra/audit/problems/Broken.java"
    return [
        {"op": "openFolder", "path": project, "label": "open-folder"},
        {"op": "open", "path": broken, "label": "open-broken"},
        {"op": "problems", "name": "error", "count": 2, "seconds": 12, "label": "problems"},
        {"op": "select", "before": "public void stillImports", "label": "caret-elsewhere"},
        {"op": "clickProblem", "path": "Broken.java", "count": 0, "seconds": 1.0, "label": "click-first"},
        {"op": "select", "before": "public void stillImports", "label": "caret-elsewhere-2"},
        {"op": "clickProblem", "path": "Broken.java", "count": 1, "seconds": 1.0, "label": "click-second"},
    ]


def evaluate_problems(report, project, release):
    steps = by_label(report)
    rows = steps["problems"].get("rows", [])
    for row in rows:
        info(f"problem: {row['file']}:{row['line']}:{row['column']} [{row['severity']}/{row['source']}] {row['message'][:70]}")
    check("problems: the file's errors are listed", len(rows) >= 1, f"{len(rows)} rows")
    for label in ("click-first", "click-second"):
        step = steps[label]
        if not step.get("ok", True):
            check(f"problems: {label} found its row", False, step.get("error", ""))
            continue
        check(f"problems: {label} opens {step.get('expectedFile')} on line {step.get('expectedLine')}",
              os.path.basename(step.get("file", "")) == step.get("expectedFile") and step.get("line") == step.get("expectedLine"),
              f"caret at {step.get('file')}:{step.get('line')}:{step.get('column')}, wanted line {step.get('expectedLine')} col {step.get('expectedColumn')}")


def steps_build_errors(project):
    """Build Project through Gradle on a tiny offline project with two compile errors; the errors in Problems, clicked."""
    root = f"{project}/build-errors-project"
    src = f"{root}/src/main/java/demo"
    os.makedirs(src)
    open(f"{root}/settings.gradle", "w").write("rootProject.name = 'build-errors'\n")
    open(f"{root}/build.gradle", "w").write("plugins { id 'java' }\n")
    open(f"{src}/Bad.java", "w").write(
        "package demo;\n\npublic class Bad {\n    int number = \"not a number\";\n\n"
        "    void call() {\n        missingMethod();\n    }\n}\n")
    open(f"{src}/Good.java", "w").write("package demo;\n\npublic class Good {\n    int one() { return 1; }\n}\n")
    return [
        {"op": "openFolder", "path": root, "label": "open-folder"},
        {"op": "waitSheet", "seconds": 20, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "wait", "seconds": 25, "label": "sync"},
        {"op": "buildGradle", "seconds": 150, "label": "build"},
        {"op": "problems", "name": "error", "count": 2, "seconds": 10, "label": "problems"},
        {"op": "clickProblem", "path": "Bad.java", "count": 0, "seconds": 1.0, "label": "click-first"},
        {"op": "select", "before": "Good", "label": "caret-elsewhere"},
        {"op": "clickProblem", "path": "Bad.java", "name": "cannot find symbol", "count": 0, "seconds": 1.0, "label": "click-second"},
        {"op": "select", "before": "Good", "label": "caret-elsewhere-2"},
        {"op": "clickConsoleLink", "path": "Bad.java", "count": 0, "seconds": 1.0, "label": "click-console"},
    ]


def evaluate_build_errors(report, project, release):
    steps = by_label(report)
    sheet = steps["trust-sheet"].get("sheet", [])
    info(f"trust sheet: {sheet[:1]}")
    build_step = steps["build"]
    info(f"build: {build_step.get('buildMs', 0):.0f} ms, still busy {build_step.get('stillBusy')}; "
         f"console tail: {build_step.get('gradleConsoleFull', '')[-900:]!r}")
    rows = steps["problems"].get("rows", [])
    for row in rows:
        info(f"problem: {row['file']}:{row['line']}:{row['column']} [{row['severity']}/{row['source']}] {row['message'][:80]}")
    from_build = [r for r in rows if r["source"] in ("gradle", "javac", "")]
    check("build: the compile errors are listed in Problems", len(from_build) >= 2, f"{len(rows)} rows, {len(from_build)} from the build")
    for label in ("click-first", "click-second"):
        step = steps[label]
        if not step.get("ok", True):
            check(f"build: {label} found its row and its file exists", False,
                  f"{step.get('error', '')}: row path {step.get('rowPath')!r}, line {step.get('rowLine')}, source {step.get('rowSource')!r}, {step.get('rowMessage', '')[:70]!r}")
            continue
        check(f"build: {label} opens {step.get('expectedFile')} on line {step.get('expectedLine')}",
              os.path.basename(step.get("file", "")) == step.get("expectedFile") and step.get("line") == step.get("expectedLine"),
              f"caret at {os.path.basename(step.get('file', ''))}:{step.get('line')}:{step.get('column')}, wanted line {step.get('expectedLine')} col {step.get('expectedColumn')}; {step.get('message', '')[:60]}")
    check_console_click(steps)


def check_console_click(steps):
    step = steps.get("click-console")
    if step is None:
        return
    if not step.get("ok"):
        check("build: a path in the Gradle console is a link that opens", False,
              f"{step.get('error', 'not handled')}: links {step.get('links', step.get('linkText'))}")
        return
    check(f"build: the console link {step.get('linkText')!r} opens {step.get('expectedFile')} on line {step.get('expectedLine')}",
          os.path.basename(step.get("file", "")) == step.get("expectedFile") and step.get("line") == step.get("expectedLine"),
          f"caret at {os.path.basename(step.get('file', ''))}:{step.get('line')}:{step.get('column')}, wanted line {step.get('expectedLine')} col {step.get('expectedColumn')}")


def gradle_project(root, files):
    """A one-module Gradle project that needs no network, with `files` (name -> text) in src/main/java; returns the
    source folder and the steps that open it, answer the trust sheet and wait for the sync."""
    source = f"{root}/src/main/java"
    os.makedirs(source)
    open(f"{root}/settings.gradle", "w").write("rootProject.name = 'probe'\n")
    open(f"{root}/build.gradle", "w").write("plugins { id 'java' }\n")
    for name, text in files.items():
        open(f"{source}/{name}", "w").write(text)
    return source, [
        {"op": "openFolder", "path": root, "label": "open-folder"},
        {"op": "waitSheet", "seconds": 20, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "waitGradleSynced", "seconds": 240, "label": "synced"},
    ]


def steps_quick_fixes(project, gradle=False):
    """Alt+Enter on the compiler's own errors in a plain folder (or a synced Gradle project): each fix is taken from the real context-actions panel."""
    root = f"{project}/quick-fixes-project"
    fixes = (
        "public class Fixes {\n    int count;\n    void helper() {}\n\n    static void entry() {\n        helper();\n    }\n\n"
        "    void run(String name, double d) {\n        build(1, name);\n        total = 5;\n        int i = d * 2;\n"
        "        final int limit = 1;\n        limit = 2;\n    }\n}\n")
    flow = "public class Flow {\n    void run() {\n        int x;\n        System.out.println(x);\n    }\n}\n"
    semi = "public class Semi {\n    int n;\n    void run() {\n        n = 3\n    }\n}\n"
    if gradle:
        root = root + "-gradle"
        source, prelude = gradle_project(root, {"Fixes.java": fixes, "Flow.java": flow, "Semi.java": semi})
        root = source
    else:
        os.makedirs(root)
        for name, text in (("Fixes.java", fixes), ("Flow.java", flow), ("Semi.java", semi)):
            open(f"{root}/{name}", "w").write(text)
        prelude = [{"op": "openFolder", "path": root, "label": "open-folder"}]
    settle = {"op": "wait", "seconds": 4.0}
    return prelude + [
        {"op": "open", "path": f"{root}/Fixes.java", "label": "open-fixes"},
        {"op": "problems", "count": 4, "seconds": 40, "label": "errors-arrive"},
        {"op": "select", "before": "build(1", "label": "caret-create-method"},
        {"op": "quickFix", "name": "Create method 'build'", "seconds": 25, "label": "create-method"},
        dict(settle, label="settle-1"),
        {"op": "select", "before": "total = 5", "label": "caret-create-variable"},
        {"op": "quickFix", "name": "Create local variable 'total'", "seconds": 25, "label": "create-variable"},
        dict(settle, label="settle-2"),
        {"op": "select", "before": "d * 2", "label": "caret-cast"},
        {"op": "quickFix", "name": "Cast to 'int'", "seconds": 25, "label": "cast"},
        dict(settle, label="settle-3"),
        {"op": "select", "before": "limit = 2", "label": "caret-final"},
        {"op": "quickFix", "name": "Remove 'final' from 'limit'", "seconds": 25, "label": "remove-final"},
        dict(settle, label="settle-4"),
        {"op": "select", "before": "helper();\n    }\n\n    void run", "label": "caret-static"},
        {"op": "quickFix", "name": "Make 'helper' static", "seconds": 25, "label": "make-static"},
        {"op": "open", "path": f"{root}/Flow.java", "label": "open-flow"},
        {"op": "select", "before": "x);", "label": "caret-init"},
        {"op": "quickFix", "name": "Initialize variable 'x'", "seconds": 40, "label": "initialize"},
        {"op": "open", "path": f"{root}/Semi.java", "label": "open-semi"},
        {"op": "select", "after": "n = 3", "label": "caret-semicolon"},
        {"op": "quickFix", "name": "Insert ';'", "seconds": 40, "label": "semicolon"},
    ]


def steps_quick_fixes_gradle(project):
    return steps_quick_fixes(project, gradle=True)


def evaluate_quick_fixes(report, project, release):
    steps = by_label(report)
    wanted = [
        ("create-method", "private void build(int i, String s) {"), ("create-variable", "var total = 5;"),
        ("cast", "int i = (int) (d * 2);"), ("remove-final", "int limit = 1;"), ("make-static", "static void helper() {}"),
        ("initialize", "int x = 0;"), ("semicolon", "n = 3;"),
    ]
    for label, snippet in wanted:
        step = steps[label]
        if not step.get("ok"):
            check(f"quick fix {label}: offered", False, f"{step.get('error')}: offered {step.get('titles')}; problems {step.get('problems')}")
            continue
        check(f"quick fix {label}: taken from the panel and the text changed", step.get("changed") is True and snippet in step.get("text", ""),
              f"offered after {step.get('offeredAfterMs', 0):.0f} ms; rows {step.get('titles')}")
        if label == "remove-final":
            check("quick fix remove-final: the fix left no `final` on the line", "final int limit" not in step.get("text", ""))


def steps_error_latency(project, gradle=False):
    """Edit to compiler error, and edit to error gone, six times on a plain folder (or a synced Gradle project) with the warm javac."""
    root = f"{project}/error-latency-project"
    text = "public class Lat {\n    void run() {\n        int a = 1;\n    }\n}\n"
    if gradle:
        root += "-gradle"
        root, prelude = gradle_project(root, {"Lat.java": text})
        prelude = prelude
    else:
        os.makedirs(root)
        open(f"{root}/Lat.java", "w").write(text)
        prelude = [{"op": "openFolder", "path": root, "label": "open-folder"}]
    steps = prelude + [
        {"op": "open", "path": f"{root}/Lat.java", "label": "open"},
        {"op": "wait", "seconds": 8.0, "label": "settle"},
    ]
    for i in range(6):
        steps.append({"op": "editAndWait", "before": "int a = 1;", "text": "missingCall(); ", "name": "cannot find symbol", "seconds": 20, "label": f"add-{i}"})
        steps.append({"op": "wait", "seconds": 1.5, "label": f"hold-{i}"})
        steps.append({"op": "editAndWait", "before": "missingCall(); ", "count": 15, "text": "", "seconds": 20, "label": f"remove-{i}"})
        steps.append({"op": "wait", "seconds": 1.5, "label": f"rest-{i}"})
    return steps


def steps_error_latency_gradle(project):
    return steps_error_latency(project, gradle=True)


def evaluate_error_latency(report, project, release):
    steps = by_label(report)
    values = []
    for i in range(6):
        step = steps[f"add-{i}"]
        if not step.get("ok"):
            check(f"error latency add-{i}: the editor's markers got the compiler error", False,
                  f"timed out after {step.get('latencyMs', 0):.0f} ms; javac rows {step.get('javacMessages')}")
            continue
        values.append(step["latencyMs"])
        info(f"add-{i}: {step['latencyMs']:.0f} ms from the edit to the javac marker")
    # The removal trials only restore the file: the old marker leaves the moment the edit overlaps it, so the time to
    # "no javac marker" is not the compiler's latency and is not reported.
    if not values:
        return
    warm = sorted(values[1:]) or values
    median = warm[len(warm) // 2]
    delay = 300  # the Autoreparse Delay default (IDEPreferences.autoreparseDelayMilliseconds): the content debounce
    info(f"edit to compiler error: first {values[0]:.0f} ms, warm median {median:.0f} ms, max {warm[-1]:.0f} ms; "
         f"{median - delay:.0f} ms of the median is beyond the {delay} ms Autoreparse Delay")
    check("error latency: every trial got the compiler error", len(values) == 6, f"{len(values)} of 6")
    if release:
        check("error latency: warm median beyond the Autoreparse Delay is within 300 ms", median - delay <= 300, f"{median - delay:.0f} ms")


def steps_quick_fixes_more(project, gradle=False):
    """The second batch of compiler-error fixes. Attribution errors share a file; flow errors (unreachable, never thrown) need their own."""
    root = f"{project}/quick-fixes-more-project"
    more = ("public class More {\n    @Override\n    public String nope() { return \"\"; }\n\n    void a() {\n        int x = 1;\n"
            "        int x = 2;\n        int n = \"text\";\n    }\n\n    String b() { return 5; }\n\n    void c();\n}\n")
    reach = "public class Reach {\n    void a() {\n        return;\n        System.out.println();\n    }\n}\n"
    never = ("import java.io.IOException;\n\npublic class Never {\n    void d() {\n"
             "        try { int q = 1; } catch (IOException e) { } catch (RuntimeException r) { }\n    }\n}\n")
    files = {"More.java": more, "Reach.java": reach, "Never.java": never}
    if gradle:
        root += "-gradle"
        root, prelude = gradle_project(root, files)
    else:
        os.makedirs(root)
        for name, text in files.items():
            open(f"{root}/{name}", "w").write(text)
        prelude = [{"op": "openFolder", "path": root, "label": "open-folder"}]
    settle = {"op": "wait", "seconds": 4.0}
    return prelude + [
        {"op": "open", "path": f"{root}/More.java", "label": "open-more"},
        {"op": "problems", "name": "error", "count": 5, "seconds": 40, "label": "errors-arrive"},
        {"op": "select", "before": "@Override", "label": "caret-override"},
        {"op": "quickFix", "name": "Remove '@Override'", "seconds": 25, "label": "remove-override"},
        dict(settle, label="settle-1"),
        {"op": "select", "before": "x = 2", "label": "caret-already"},
        {"op": "quickFix", "name": "Replace with assignment to 'x'", "seconds": 25, "label": "replace-assignment"},
        dict(settle, label="settle-2"),
        {"op": "select", "before": "\"text\";", "label": "caret-type"},
        {"op": "quickFix", "name": "Change type of 'n' to 'String'", "seconds": 25, "label": "change-type"},
        dict(settle, label="settle-3"),
        {"op": "select", "before": "return 5", "label": "caret-return"},
        {"op": "quickFix", "name": "Change return type of 'b' to 'int'", "seconds": 25, "label": "change-return"},
        dict(settle, label="settle-4"),
        {"op": "select", "before": "c();", "label": "caret-body"},
        {"op": "quickFix", "name": "Add method body", "seconds": 25, "label": "add-body"},
        {"op": "open", "path": f"{root}/Reach.java", "label": "open-reach"},
        {"op": "select", "before": "System.out", "label": "caret-unreachable"},
        {"op": "quickFix", "name": "Remove unreachable statement", "seconds": 40, "label": "remove-unreachable"},
        {"op": "open", "path": f"{root}/Never.java", "label": "open-never"},
        {"op": "select", "before": "catch (IOException", "label": "caret-catch"},
        {"op": "quickFix", "name": "Remove catch clause", "seconds": 40, "label": "remove-catch"},
    ]


def steps_quick_fixes_more_gradle(project):
    return steps_quick_fixes_more(project, gradle=True)


def evaluate_quick_fixes_more(report, project, release):
    steps = by_label(report)
    wanted = [
        ("remove-override", ["public String nope()"], ["@Override"]), ("replace-assignment", ["        x = 2;"], ["int x = 2"]),
        ("change-type", ['String n = "text";'], []), ("change-return", ["int b() { return 5; }"], []),
        ("add-body", ["void c() {"], ["void c();"]), ("remove-unreachable", ["return;"], ["System.out.println"]),
        ("remove-catch", ["catch (RuntimeException r)"], ["catch (IOException"]),
    ]
    for label, present, absent in wanted:
        step = steps[label]
        if not step.get("ok"):
            check(f"quick fix {label}: offered", False, f"{step.get('error')}: offered {step.get('titles')}; problems {step.get('problems')}")
            continue
        text = step.get("text", "")
        check(f"quick fix {label}: taken from the panel and the text is as expected",
              step.get("changed") is True and all(p in text for p in present) and not any(a in text for a in absent),
              f"offered after {step.get('offeredAfterMs', 0):.0f} ms; rows {step.get('titles')}")


def steps_quick_fixes_rest(project, gradle=False):
    """The remaining error keys: abstract instantiation, private access, wrong argument counts, a public class in the wrong file."""
    root = f"{project}/quick-fixes-rest-project"
    rest = ("public class Rest {\n    void take(int a) {}\n\n    void run(Box box) {\n        new Shape();\n        int s = box.secret;\n"
            "        take(1, \"x\");\n        take();\n    }\n}\n\nabstract class Shape {}\n\nclass Box { private int secret; }\n")
    files = {"Rest.java": rest, "Wrong.java": "public class Other {\n}\n"}
    if gradle:
        root += "-gradle"
        root, prelude = gradle_project(root, files)
    else:
        os.makedirs(root)
        for name, text in files.items():
            open(f"{root}/{name}", "w").write(text)
        prelude = [{"op": "openFolder", "path": root, "label": "open-folder"}]
    settle = {"op": "wait", "seconds": 4.0}
    return prelude + [
        {"op": "open", "path": f"{root}/Rest.java", "label": "open-rest"},
        {"op": "problems", "name": "error", "count": 4, "seconds": 40, "label": "errors-arrive"},
        {"op": "select", "before": "new Shape()", "label": "caret-abstract"},
        {"op": "quickFix", "name": "Make 'Shape' not abstract", "seconds": 25, "label": "not-abstract"},
        dict(settle, label="settle-1"),
        {"op": "select", "before": "secret;", "label": "caret-access"},
        {"op": "quickFix", "name": "Make 'secret' public", "seconds": 25, "label": "make-public"},
        dict(settle, label="settle-2"),
        {"op": "select", "before": "take(1,", "label": "caret-extra"},
        {"op": "quickFix", "name": "Remove extra argument", "seconds": 25, "label": "remove-extra"},
        dict(settle, label="settle-3"),
        {"op": "select", "before": "take();", "label": "caret-missing"},
        {"op": "quickFix", "name": "Add missing argument", "seconds": 25, "label": "add-missing"},
        {"op": "open", "path": f"{root}/Wrong.java", "label": "open-wrong"},
        {"op": "select", "before": "Other", "label": "caret-class"},
        {"op": "quickFix", "name": "Rename class 'Other' to 'Wrong'", "seconds": 40, "label": "rename-class"},
    ]


def steps_quick_fixes_rest_gradle(project):
    return steps_quick_fixes_rest(project, gradle=True)


def evaluate_quick_fixes_rest(report, project, release):
    steps = by_label(report)
    wanted = [
        ("not-abstract", ["class Shape {}"], ["abstract class Shape"]), ("make-public", ["public int secret"], ["private int secret"]),
        ("remove-extra", ["take(1);"], ['"x"']), ("add-missing", ["take(0);"], ["take();"]),
        ("rename-class", ["public class Wrong"], ["Other"]),
    ]
    for label, present, absent in wanted:
        step = steps[label]
        if not step.get("ok"):
            check(f"quick fix {label}: offered", False, f"{step.get('error')}: offered {step.get('titles')}; problems {step.get('problems')}")
            continue
        text = step.get("text", "")
        check(f"quick fix {label}: taken from the panel and the text is as expected",
              step.get("changed") is True and all(p in text for p in present) and not any(a in text for a in absent),
              f"offered after {step.get('offeredAfterMs', 0):.0f} ms; rows {step.get('titles')}")


def steps_debug_single_file(project):
    """Debug from the gutter on a lone `main` in a plain folder (a single-file launch)."""
    sample = f"{project}/debug-sample"
    return [
        {"op": "openFolder", "path": sample, "label": "open-folder"},
        {"op": "open", "path": f"{sample}/PauseHere.java", "label": "open-sample"},
        {"op": "wait", "seconds": 2.0, "label": "markers-settle"},
        {"op": "gutterClick", "action": "lineNumber", "before": "int doubled = value * 2", "label": "click-line-number"},
        {"op": "gutterClick", "before": "public static void main", "name": "Debug", "seconds": 1, "label": "click-debug"},
        {"op": "waitDebugStop", "name": "stopped", "seconds": 20, "label": "stop-at-breakpoint"},
        {"op": "debugEvaluate", "text": "value * 2", "label": "evaluate"},
        {"op": "debugStep", "action": "stepOver", "seconds": 10, "label": "step-over"},
        {"op": "debugStep", "action": "stepInto", "seconds": 10, "label": "step-into"},
        {"op": "debugEvaluate", "text": "input", "label": "evaluate-callee"},
        {"op": "debugStep", "action": "stepOut", "seconds": 10, "label": "step-out"},
        {"op": "debugWatch", "action": "add", "text": "value * 2", "label": "watch-add"},
        {"op": "debugSetValue", "text": "value", "name": "10", "label": "set-value"},
        {"op": "stopDebug", "label": "stop"},
    ]


def evaluate_debug_single_file(report, project, release):
    steps = by_label(report)
    click = steps["click-debug"]
    check("debug (single file): the run button's menu offers Debug", any(t.startswith("Debug") for t in click.get("menuItems", [])),
          str(click.get("menuItems")))
    stopped = steps["stop-at-breakpoint"]
    info(f"debug (single file): state {stopped.get('debugState')}, frames {stopped.get('frames')}, "
         f"console {click.get('gradleConsoleTail', '')[-200:]!r}")
    check("debug (single file): a session starts and stops at the breakpoint", stopped.get("debugState") == "stopped", str(stopped.get("debugState")))
    check("debug (single file): console directs program output to Run",
          "The program's output is in the Run tab." in stopped.get("debugConsole", ""),
          stopped.get("debugConsole", ""))
    info(f"debug (single file): variables {stopped.get('variables')}; evaluate `value * 2` = {steps['evaluate'].get('value')!r} {steps['evaluate'].get('error', '')}")
    check("debug (single file): Step Over reaches the call",
          steps["step-over"].get("stopLine") == stopped.get("stopLine", 0) + 1)
    frames = steps["step-into"].get("frames", [])
    check("debug (single file): Step Into stops in adjust with main below it",
          len(frames) >= 2 and frames[0].startswith("PauseHere.adjust:") and frames[1].startswith("PauseHere.main:"),
          str(frames[:2]))
    check("debug (single file): callee argument is 42", steps["evaluate-callee"].get("value") == "42",
          str(steps["evaluate-callee"].get("value")))
    frames = steps["step-out"].get("frames", [])
    check("debug (single file): Step Out returns to main",
          bool(frames) and frames[0].startswith("PauseHere.main:") and not any(f.startswith("PauseHere.adjust:") for f in frames),
          str(frames[:2]))
    watch = steps["watch-add"].get("watches") or []
    check("debug (single file): a watch shows its value at the stop",
          any("value * 2 = 42" in entry for entry in watch), str(watch))
    assigned = steps["set-value"]
    check("debug (single file): Set Value changes the local and refreshes the watch",
          assigned.get("ok") is True and assigned.get("evaluated") == "10"
          and any("value * 2 = 20" in entry for entry in (assigned.get("watches") or [])), str(assigned))
    end = steps["stop"]
    check("debug (single file): Stop ends the session", not end.get("debugActive"), str(end.get("debugState")))


def steps_debug_session(project):
    """Debug a `main` in a synced Gradle project from the gutter: a breakpoint by clicking the line number, Debug from
    the run button's menu, the stop in the Debug tool window and the editor (execution line, inline values), a step,
    an evaluation, Stop."""
    root = f"{project}/debug-project"
    src = f"{root}/src/main/java/demo"
    os.makedirs(src)
    open(f"{root}/settings.gradle", "w").write("rootProject.name = 'debug-project'\n")
    open(f"{root}/build.gradle", "w").write("plugins { id 'java' }\n")
    sample = open(f"{project}/debug-sample/PauseHere.java").read()
    open(f"{src}/PauseHere.java", "w").write("package demo;\n" + sample)
    return [
        {"op": "openFolder", "path": root, "label": "open-folder"},
        {"op": "waitSheet", "seconds": 20, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "wait", "seconds": 25, "label": "sync"},
        {"op": "open", "path": f"{src}/PauseHere.java", "label": "open-sample"},
        {"op": "wait", "seconds": 2.0, "label": "markers-settle"},
        {"op": "gutterClick", "action": "lineNumber", "before": "int doubled = value * 2", "label": "click-line-number"},
        {"op": "gutterClick", "before": "public static void main", "name": "Debug", "seconds": 90, "label": "click-debug"},
        {"op": "waitDebugStop", "name": "stopped", "seconds": 5, "label": "stop-at-breakpoint"},
        {"op": "debugEvaluate", "text": "value * 2", "label": "evaluate"},
        {"op": "debugStep", "action": "stepOver", "seconds": 15, "label": "step-over"},
        {"op": "debugEvaluate", "text": "doubled", "label": "evaluate-after-step"},
        {"op": "stopDebug", "label": "stop"},
    ]


def evaluate_debug_session(report, project, release):
    steps = by_label(report)
    bp = steps["click-line-number"]
    check("debug: a click on the line number sets a breakpoint on that line", bp.get("breakpointLines") == [bp.get("line")],
          f"hit {bp.get('hitView')}, breakpoint lines {bp.get('breakpointLines')}, clicked line {bp.get('line')}, {bp.get('error', '')}")
    click = steps["click-debug"]
    check("debug: the run button's menu offers Debug", any(t.startswith("Debug") for t in click.get("menuItems", [])), str(click.get("menuItems")))
    stop = steps["stop-at-breakpoint"]
    check("debug: the program stops at the breakpoint", stop.get("debugState") == "stopped" and stop.get("stopReason") == "breakpoint",
          f"{stop.get('debugState')} {stop.get('stopReason')} {stop.get('debugFailure', '')}")
    check("debug: it stopped on the clicked line", stop.get("stopLine") == bp.get("line"), f"stop line {stop.get('stopLine')}, breakpoint line {bp.get('line')}")
    check("debug: the Debug tool window is the selected tab", stop.get("debugTabSelected") is True)
    check("debug: the frames list the stopped method first", bool(stop.get("frames")) and "PauseHere.main" in stop["frames"][0], str(stop.get("frames", [])[:2]))
    names = [v.split(" ")[0] for v in stop.get("variables", [])]
    check("debug: Variables lists args and value", "value" in names, str(stop.get("variables")))
    check("debug: the stopped line has the execution band", any(b["line"] == stop.get("stopLine") for b in stop.get("executionBands", [])),
          str(stop.get("executionBands")))
    hints = {h["line"]: h["label"] for h in stop.get("inlineValues", [])}
    check("debug: inline value for `value` shown on its line", any("value = 21" in h for h in hints.values()), str(hints))
    total = click.get("menuToSessionMs", 0) + stop.get("waitedMs", 0)
    info(f"Debug chosen to stopped at the breakpoint: {total:.0f} ms ({click.get('menuToSessionMs', 0):.0f} ms inside the click step, "
         f"{stop.get('waitedMs', 0):.0f} ms after); includes Gradle's `classes` task and the adapter's start; Debug build, small project")
    check("debug: evaluate `value * 2` is 42", steps["evaluate"].get("value") == "42", str(steps["evaluate"]))
    after = steps["step-over"]
    check("debug: step over moves to the next line", after.get("stopLine") == bp.get("line", 0) + 1, f"stop line {after.get('stopLine')}")
    check("debug: the band moved with the step", any(b["line"] == after.get("stopLine") for b in after.get("executionBands", [])) and
          not any(b["line"] == bp.get("line") for b in after.get("executionBands", [])), str(after.get("executionBands")))
    check("debug: after the step `doubled = 42` shows inline", any("doubled = 42" in h["label"] for h in after.get("inlineValues", [])), str(after.get("inlineValues")))
    info(f"step over {after.get('stepMs', 0):.0f} ms; inline values after step: {after.get('inlineValues')}")
    check("debug: evaluate `doubled` is 42", steps["evaluate-after-step"].get("value") == "42", str(steps["evaluate-after-step"]))
    end = steps["stop"]
    check("debug: Stop ends the session", not end.get("debugActive"), str(end.get("debugState")))
    check("debug: Stop clears the band and the inline values", not end.get("executionBands") and not end.get("inlineValues"),
          f"{end.get('executionBands')} {end.get('inlineValues')}")


def real_project_target(project):
    """A Java source file in `project` with a class declaration to type in front of, and its qualified name."""
    candidates = []
    for base, dirs, files in os.walk(project):
        dirs[:] = [d for d in dirs if d not in ("build", ".gradle", ".git", "test")]
        for name in files:
            if name.endswith(".java") and "/src/main/java/" in os.path.join(base, name):
                path = os.path.join(base, name)
                candidates.append((os.path.getsize(path), path))
    for _, path in sorted(candidates, reverse=True):
        text = open(path, encoding="utf-8", errors="replace").read()
        package = re.search(r"^package\s+([\w.]+);", text, re.M)
        declaration = re.search(r"^public\s+(?:final\s+|abstract\s+)?(?:class|interface|enum|record)\s+(\w+)", text, re.M)
        if declaration:
            qualified = (package.group(1) + "." if package else "") + declaration.group(1)
            return path, declaration.group(0), qualified
    raise SystemExit(f"no public Java type under src/main/java in {project}")


def steps_real_project(project):
    """Items 7 and 9: a real Gradle project, trusted and synced. Typing starts at the trust answer, so it overlaps the sync and index build."""
    path, marker, qualified = real_project_target(project)
    return [
        {"op": "openFolder", "path": project, "label": "open-folder"},
        {"op": "waitSheet", "seconds": 30, "label": "trust-sheet"},
        {"op": "wait", "seconds": 3, "label": "before-trust"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "open", "path": path, "label": "open-java"},
        {"op": "typeTimed", "before": marker, "text": "// typing while Gradle syncs and the index builds\n" * 22, "seconds": 0.06, "label": "type-during-sync"},
        {"op": "stallMark", "label": "stalls-during-sync"},
        {"op": "waitGradleSynced", "seconds": 420, "label": "synced"},
        {"op": "waitIndexed", "name": qualified, "seconds": 120, "label": "wait-indexed"},
        {"op": "wait", "seconds": 1.0, "label": "settle"},
        {"op": "typeTimed", "before": marker, "text": "// typing after the sync\n", "seconds": 0.03, "label": "type-after-sync"},
        {"op": "stallMark", "label": "stalls"},
    ]


def evaluate_real_project(report, project, release):
    steps = by_label(report)
    synced = steps["synced"]
    info(f"gradle: {synced.get('syncState')} after {synced.get('syncMs', 0):.0f} ms past the trust answer; canProveAbsence {synced.get('canProveAbsence')}, platform classes {synced.get('hasPlatformClasses')}")
    info(f"console tail: {synced.get('console', '')[-400:]!r}")
    check("real project: Gradle synced", str(synced.get("syncState", "")).startswith("synced"), str(synced.get("syncState")))
    check("real project: the index can prove absence (classpath complete)", synced.get("canProveAbsence") is True)
    check("real project: a class of the project resolves", steps["wait-indexed"].get("classResolved") is True)
    for label in ("type-during-sync", "type-after-sync"):
        t = steps[label]
        info(f"{label}: insertText p50 {t.get('insertTextP50Ms', 0):.2f} ms, p95 {t.get('insertTextP95Ms', 0):.2f} ms, max {t.get('insertTextMaxMs', 0):.2f} ms over {t.get('characters')} characters")
    during = report["steps"][[s["label"] for s in report["steps"]].index("stalls-during-sync")]["stalls"]
    info(f"main-thread stalls up to the end of typing during the sync: worst {during['worstMs']:.0f} ms, {during['over200']} over 200 ms")
    stalls = report["stalls"]
    info(f"main-thread stalls whole run: worst {stalls['worstMs']:.0f} ms, {stalls['over200']} over 200 ms")
    check("real project: typing during the sync never blocked the main thread for 200 ms inside insertText",
          steps["type-during-sync"].get("insertTextMaxMs", 1e9) < 200, f"max {steps['type-during-sync'].get('insertTextMaxMs')} ms")


METHOD_LINE = re.compile(r"^(?: {4}|\t)(?:(?:public|protected|private|static|final|synchronized|default)\s+)*[\w<>\[\], ?.]+\s+(\w+)\([^;{}()]*\)(?:\s+throws [\w., ]+)?\s*\{\s*$")


def real_project_method_target(project):
    """A mid-sized source file of `project` with a single-line method signature to insert statements after."""
    candidates = []
    for base, dirs, files in os.walk(project):
        dirs[:] = [d for d in dirs if d not in ("build", ".gradle", ".git", "test")]
        for name in files:
            path = os.path.join(base, name)
            if name.endswith(".java") and "/src/main/java/" in path and 2000 <= os.path.getsize(path) <= 40000:
                candidates.append((os.path.getsize(path), path))
    for _, path in sorted(candidates, reverse=True):
        text = open(path, encoding="utf-8", errors="replace").read()
        package = re.search(r"^package\s+([\w.]+);", text, re.M)
        declaration = re.search(r"^public\s+(?:final\s+|abstract\s+|sealed\s+)*(?:class|interface|enum|record)\s+(\w+)", text, re.M)
        if not declaration or "\t" in text.split("\n", 40)[-1]:
            continue
        for line in text.split("\n"):
            match = METHOD_LINE.match(line)
            if match and match.group(1) not in ("if", "for", "while", "switch", "catch", "return", "new", "else") and text.count(line.strip()) == 1:
                return path, line.strip(), (package.group(1) + "." if package else "") + declaration.group(1)
    raise SystemExit(f"no mid-sized Java file with a single-line method signature in {project}")


def steps_real_project_errors(project):
    """Phase 2 on a real project: edit to compiler error, then three quick fixes, in a method of a real file after the real sync."""
    path, marker, qualified = real_project_method_target(project)
    steps = [
        {"op": "openFolder", "path": project, "label": "open-folder"},
        {"op": "waitSheet", "seconds": 30, "label": "trust-sheet"},
        {"op": "wait", "seconds": 3, "label": "before-trust"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "open", "path": path, "label": "open-java"},
        {"op": "waitGradleSynced", "seconds": 420, "label": "synced"},
        {"op": "waitIndexed", "name": qualified, "seconds": 120, "label": "wait-indexed"},
        {"op": "wait", "seconds": 8, "label": "settle"},
    ]
    for i in range(6):
        steps.append({"op": "editAndWait", "after": marker, "text": " missingCall();", "name": "cannot find symbol", "seconds": 60, "label": f"add-{i}"})
        steps.append({"op": "wait", "seconds": 1.5, "label": f"hold-{i}"})
        steps.append({"op": "editAndWait", "after": marker, "count": 15, "text": "", "seconds": 60, "label": f"remove-{i}"})
        steps.append({"op": "wait", "seconds": 1.5, "label": f"rest-{i}"})
    steps += [
        {"op": "editAndWait", "after": marker, "text": "\n        int probeCast = 2.5 * 2;\n        probeTotal = 5;\n        final int probeLimit = 1;\n        probeLimit = 2;",
         "name": "incompatible types", "seconds": 60, "label": "insert-errors"},
        {"op": "wait", "seconds": 4, "label": "settle-1"},
        {"op": "select", "before": "2.5 * 2", "label": "caret-cast"},
        {"op": "quickFix", "name": "Cast to 'int'", "seconds": 60, "label": "cast"},
        {"op": "wait", "seconds": 4, "label": "settle-2"},
        {"op": "select", "before": "probeTotal = 5", "label": "caret-variable"},
        {"op": "quickFix", "name": "Create local variable 'probeTotal'", "seconds": 60, "label": "create-variable"},
        {"op": "wait", "seconds": 4, "label": "settle-3"},
        {"op": "select", "before": "probeLimit = 2", "label": "caret-final"},
        {"op": "quickFix", "name": "Remove 'final' from 'probeLimit'", "seconds": 60, "label": "remove-final"},
    ]
    return steps


def report_bodies(report, minimum=20):
    """SwiftUI `body` evaluations per step (views that call IDEBodyDiagnostics.note), for steps with many."""
    totals = {}
    for step in report.get("steps", []):
        bodies = step.get("bodies") or {}
        for view, count in bodies.items():
            totals[view] = totals.get(view, 0) + count
        if sum(bodies.values()) >= minimum:
            top = sorted(bodies.items(), key=lambda item: -item[1])[:5]
            info(f"bodies in {step.get('label')} ({step.get('ms', 0):.0f} ms): " + ", ".join(f"{view} {count}" for view, count in top))
    observed = report.get("observed") or {}
    if observed:
        info("observation fires over the run: " + ", ".join(f"{name} {count}" for name, count in sorted(observed.items(), key=lambda item: -item[1])))
    if totals:
        info("bodies over the run: " + ", ".join(f"{view} {count}" for view, count in sorted(totals.items(), key=lambda item: -item[1])))


def evaluate_real_project_errors(report, project, release):
    report_bodies(report)
    steps = by_label(report)
    synced = steps["synced"]
    info(f"gradle: {synced.get('syncState')}; canProveAbsence {synced.get('canProveAbsence')}")
    check("real project: Gradle synced and the index can prove absence", str(synced.get("syncState", "")).startswith("synced") and synced.get("canProveAbsence") is True)
    values = []
    for i in range(6):
        step = steps[f"add-{i}"]
        if not step.get("ok"):
            check(f"real project: add-{i} got the compiler error", False, f"timed out after {step.get('latencyMs', 0):.0f} ms; javac rows {step.get('javacMessages')}")
            continue
        values.append(step["latencyMs"])
        info(f"add-{i}: {step['latencyMs']:.0f} ms from the edit to the javac marker")
    if values:
        warm = sorted(values[1:]) or values
        median = warm[len(warm) // 2]
        info(f"edit to compiler error on the real project: first {values[0]:.0f} ms, warm median {median:.0f} ms, max {warm[-1]:.0f} ms; {median - 300:.0f} ms beyond the 300 ms Autoreparse Delay")
        check("real project: every trial got the compiler error", len(values) == 6, f"{len(values)} of 6")
        check("real project: warm median beyond the Autoreparse Delay is within 300 ms", median - 300 <= 300, f"{median - 300:.0f} ms")
    for label, snippet in (("cast", "(int) (2.5 * 2)"), ("create-variable", "var probeTotal = 5;"), ("remove-final", "int probeLimit = 1;")):
        step = steps[label]
        if not step.get("ok"):
            check(f"real project: quick fix {label} offered", False, f"{step.get('error')}: offered {step.get('titles')}; problems {step.get('problems')}")
            continue
        check(f"real project: quick fix {label} applied", step.get("changed") is True and snippet in step.get("text", ""),
              f"offered after {step.get('offeredAfterMs', 0):.0f} ms")
    stalls = report["stalls"]
    info(f"main-thread stalls whole run: worst {stalls['worstMs']:.0f} ms, {stalls['over200']} over 200 ms")


def steps_cold_launch(project):
    """Item 8: launch to a usable project. Run it right after `sudo purge`."""
    path, marker, qualified = real_project_target(project)
    return [
        {"op": "openFolder", "path": project, "label": "open-folder"},
        {"op": "waitIndexed", "name": qualified, "seconds": 180, "label": "wait-indexed"},
        {"op": "open", "path": path, "label": "open-java"},
        {"op": "stallMark", "label": "stalls"},
    ]


def evaluate_cold_launch(report, project, release):
    steps = by_label(report)
    indexed, opened = steps["wait-indexed"], steps["open-java"]
    info(f"cold launch: class resolves {indexed['ms']:.0f} ms after the folder opened; first Java file open {opened.get('openDocumentMs', 0):.0f} ms + host {opened.get('hostMs', 0):.0f} ms + load {opened.get('waitLoadedMs', 0):.0f} ms")
    check("cold launch: the project's classes are indexed", indexed.get("classResolved") is True)
    info(f"main-thread stalls: worst {report['stalls']['worstMs']:.0f} ms, {report['stalls']['over200']} over 200 ms")


SCENARIO_PATH = {"python-completion": os.path.expanduser("~/.local/share/umbra-test-tools/pylsp-venv/bin"), "js-debug": os.path.dirname(shutil.which("node") or ""), "maven-test-debug": os.path.dirname(shutil.which("mvn") or ""), "java-test-debug": os.path.dirname(shutil.which("gradle") or ""), "java-failure": os.path.dirname(shutil.which("gradle") or ""), "java-suite": os.path.dirname(shutil.which("gradle") or ""), "real-project": os.path.dirname(shutil.which("gradle") or ""), "real-project-errors": os.path.dirname(shutil.which("gradle") or ""), "build-errors": os.path.dirname(shutil.which("gradle") or ""), "debug-session": os.path.dirname(shutil.which("gradle") or ""), "quick-fixes-gradle": os.path.dirname(shutil.which("gradle") or ""), "quick-fixes-more-gradle": os.path.dirname(shutil.which("gradle") or ""), "quick-fixes-rest-gradle": os.path.dirname(shutil.which("gradle") or ""), "error-latency-gradle": os.path.dirname(shutil.which("gradle") or ""), "run-config-gradle": os.path.dirname(shutil.which("gradle") or ""), "gradle-modules": os.path.dirname(shutil.which("gradle") or ""), "gradle-dependencies": os.path.dirname(shutil.which("gradle") or ""), "gradle-run-config": os.path.dirname(shutil.which("gradle") or ""), "gradle-toolchain": os.path.dirname(shutil.which("gradle") or ""), "rename-modules": os.path.dirname(shutil.which("gradle") or ""), "run-config-maven": os.path.dirname(shutil.which("mvn") or ""), "maven-reactor": os.path.dirname(shutil.which("mvn") or ""), "maven-error": os.path.dirname(shutil.which("mvn") or ""), "maven-toolchain": os.path.dirname(shutil.which("mvn") or "")}


def steps_project_replace(project):
    root = f"{project}/replace-fixture"
    os.makedirs(root)
    opened = f"{root}/Open.txt"
    closed = f"{root}/Closed.txt"
    with open(opened, "w") as file:
        file.write("open: \n")
    with open(closed, "w") as file:
        file.write("closed: audit_needle\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "open", "path": opened},
        {"op": "type", "after": "open: ", "text": "audit_needle"},
        {"op": "wait", "seconds": 1.3},
        {"op": "findInFiles", "text": "audit_needle", "label": "find"},
        {"op": "replaceInFiles", "text": "audit_needle", "name": "replacement", "label": "replace"},
        {"op": "readFiles", "paths": [opened, closed], "label": "after"},
        {"op": "undoRefactoring", "label": "undo"},
        {"op": "readFiles", "paths": [opened, closed], "label": "restored"},
    ]


def evaluate_project_replace(report, project, release):
    steps = by_label(report)
    root = f"{project}/replace-fixture"
    opened, closed = f"{root}/Open.txt", f"{root}/Closed.txt"
    check("search includes unsaved and closed-file matches",
          steps["find"].get("ok") and sorted(steps["find"].get("files", [])) == ["Closed.txt", "Open.txt"],
          str(steps["find"]))
    check("replace preview contains and applies both matches",
          steps["replace"].get("ok") and sorted(steps["replace"].get("files", [])) == ["Closed.txt", "Open.txt"],
          str(steps["replace"]))
    after = steps["after"]["files"]
    check("replace edits the open buffer without saving it",
          after[opened]["text"] == "open: replacement\n" and after[opened]["disk"] == "open: \n")
    check("replace updates the closed file on disk", after[closed]["disk"] == "closed: replacement\n")
    restored = steps["restored"]["files"]
    check("one workspace undo restores both files",
          steps["undo"].get("ok") and restored[opened]["text"] == "open: audit_needle\n"
          and restored[opened]["disk"] == "open: \n" and restored[closed]["disk"] == "closed: audit_needle\n")


def steps_palette(project):
    root = f"{project}/palette-fixture"
    os.makedirs(root)
    paths = [f"{root}/{name}.txt" for name in ("Original", "PaletteUniqueFile", "EverywhereUniqueFile")]
    for path in paths:
        with open(path, "w") as file:
            file.write("Palette audit fixture\n")
    java = f"{root}/demo/PaletteUniqueType.java"
    os.makedirs(os.path.dirname(java))
    with open(java, "w") as file:
        file.write("package demo;\n\npublic class PaletteUniqueType {\n\n    int computePaletteOnly() { return 42; }\n}\n")
    return [
        {"op": "openFolder", "path": root},
        {"op": "open", "path": paths[0]},
        {"op": "palette", "action": "findAction", "text": "Toggle Terminal", "label": "action"},
        {"op": "palette", "action": "goToFile", "text": "PaletteUniqueFile", "path": paths[1], "label": "file"},
        {"op": "palette", "action": "searchEverywhere", "text": "EverywhereUniqueFile", "path": paths[2], "label": "everywhere"},
        {"op": "palette", "action": "searchEverywhere", "text": "Toggle Terminal", "label": "everywhere-action"},
        {"op": "open", "path": paths[0]},
        {"op": "closeTab"},
        {"op": "palette", "action": "recentFiles", "text": "Original", "path": paths[0], "label": "recent"},
        {"op": "waitIndexed", "name": "demo.PaletteUniqueType", "seconds": 20},
        {"op": "palette", "action": "goToClass", "text": "PaletteUniqueType", "path": java, "count": 3, "label": "class"},
        {"op": "palette", "action": "searchEverywhere", "text": "computePaletteOnly", "path": java, "count": 5, "label": "everywhere-symbol"},
        {"op": "palette", "action": "goToSymbol", "text": "computePaletteOnly", "path": java, "count": 5, "label": "symbol"},
    ]


def evaluate_palette(report, project, release):
    steps = by_label(report)
    action = steps["action"]
    check("Find Action query and Return toggle Terminal", action.get("ok") and action.get("terminalToggled"), str(action))
    action = steps["everywhere-action"]
    check("Search Everywhere query and Return activate an action", action.get("ok") and action.get("terminalToggled"), str(action))
    for label, name in [("file", "PaletteUniqueFile.txt"), ("everywhere", "EverywhereUniqueFile.txt"), ("recent", "Original.txt")]:
        result = steps[label]
        check(f"{label}: query and Return opened {name}", result.get("ok") and result.get("file") == name, str(result))
    for label, line in [("class", 3), ("everywhere-symbol", 5), ("symbol", 5)]:
        result = steps[label]
        check(f"{label}: opens the Java declaration on line {line}",
              result.get("ok") and result.get("file") == "PaletteUniqueType.java" and result.get("line") == line, str(result))


def steps_search_everywhere(project):
    root = f"{project}/search-fixture"
    os.makedirs(f"{root}/demo", exist_ok=True)
    files = []
    for name in ("AlphaService", "Alphabet", "BetaService", "alpine"):
        path = f"{root}/demo/{name}.java"
        files.append(path)
        with open(path, "w") as file:
            file.write(f"package demo;\n\npublic class {name} {{\n    int compute{name}() {{ return 1; }}\n}}\n")
    return [
        {"op": "openFolder", "path": root},
        {"op": "open", "path": files[1], "label": "open-alphabet"},
        {"op": "open", "path": files[0], "label": "open-alpha"},
        {"op": "waitIndexed", "name": "demo.AlphaService", "seconds": 30},
        {"op": "waitIndexed", "name": "demo.BetaService", "seconds": 10},
        {"op": "paletteRows", "action": "searchEverywhere", "text": "Alph", "label": "everywhere-alph"},
        {"op": "paletteRows", "action": "searchEverywhere", "text": "computeBetaService", "label": "everywhere-symbol"},
        {"op": "paletteRows", "action": "goToFile", "text": "alps", "label": "files-fuzzy"},
        {"op": "paletteRows", "action": "recentFiles", "text": "", "label": "recent"},
    ]


def evaluate_search_everywhere(report, project, release):
    rows = by_label(report)
    for label in ("everywhere-alph", "everywhere-symbol", "files-fuzzy", "recent"):
        result = rows[label]
        listed = result.get("rows") or []
        check(f"{label}: palette returned ranked rows", result.get("ok") and len(listed) > 0, str(result)[:300])
        if listed:
            info(f"{label}: top3 " + ", ".join(f"{row.get('section')}:{row.get('title')}" for row in listed[:3])
                 + f" in {result.get('milliseconds', 0):.1f} ms")
    alph = rows["everywhere-alph"].get("rows") or []
    alph_classes = [row.get("title") for row in alph if row.get("section") == "Classes"]
    check("searchEverywhere ranks the matching classes alphabetically and keeps only matches",
          len(alph_classes) >= 2 and alph_classes[:2] == ["Alphabet", "AlphaService"]
          and all(row.get("title", "").lower().startswith("alph") or row.get("title", "") == "Alphabet.java"
                  or row.get("title", "") == "AlphaService.java" for row in alph[:4]), str(alph[:5]))
    symbols = rows["everywhere-symbol"].get("rows") or []
    check("searchEverywhere puts the exact symbol name first",
          bool(symbols) and symbols[0].get("title") == "computeBetaService", str(symbols[:5]))
    files = rows["files-fuzzy"].get("rows") or []
    check("go to file fuzzy-matches the camel humps",
          bool(files) and files[0].get("title") == "AlphaService.java", str(files[:5]))
    recent = rows["recent"].get("rows") or []
    check("recent files puts the active file first and selects the previous one",
          len(recent) >= 2 and recent[0].get("title") == "AlphaService.java" and rows["recent"].get("selected") == 1,
          str(recent[:5]) + f" selected={rows['recent'].get('selected')}")


def steps_editor_basics(project):
    root = f"{project}/editor-basics"
    os.makedirs(root)
    occurrences = f"{root}/Occurrences.txt"
    java = f"{root}/EditProbe.java"
    with open(occurrences, "w") as file:
        file.write("needle one\nneedle two\n")
    with open(java, "w") as file:
        file.write("class EditProbe {\n    void run() {\n        int marker = 0;\n        String text = ;\n        ping;\n    }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "open", "path": occurrences},
        {"op": "select", "before": "needle one", "count": 6},
        {"op": "action", "action": "selectNextOccurrence", "label": "add-selection"},
        {"op": "bufferText", "label": "selections"},
        {"op": "type", "text": "token", "action": "singleInsertion"},
        {"op": "bufferText", "label": "selection-edit"},
        {"op": "editorUndo"},
        {"op": "bufferText", "label": "undone"},
        {"op": "editorRedo"},
        {"op": "bufferText", "label": "redone"},
        {"op": "select", "after": "token", "count": 0},
        {"op": "action", "action": "addCaretBelow"},
        {"op": "bufferText", "label": "carets"},
        {"op": "type", "text": "!"},
        {"op": "bufferText", "label": "caret-edit"},
        {"op": "open", "path": java},
        {"op": "select", "after": "void run() {"},
        {"op": "action", "action": "goToMatchingBracket", "label": "matching-bracket"},
        {"op": "type", "after": "ping", "text": "("},
        {"op": "bufferText", "label": "bracket-pair"},
        {"op": "type", "after": "String text = ", "text": "\""},
        {"op": "bufferText", "label": "quote-pair"},
        {"op": "select", "before": "int marker"},
        {"op": "action", "action": "toggleComment"},
        {"op": "bufferText", "label": "comment-line"},
        {"op": "action", "action": "toggleComment"},
        {"op": "select", "before": "marker", "count": 6},
        {"op": "action", "action": "toggleBlockComment"},
        {"op": "bufferText", "label": "comment-block"},
        {"op": "action", "action": "toggleBlockComment"},
        {"op": "bufferText", "label": "uncommented"},
        {"op": "type", "after": "void run() {", "text": "\n"},
        {"op": "type", "text": "// autoindented"},
        {"op": "bufferText", "label": "autoindent"},
    ]


def evaluate_editor_basics(report, project, release):
    steps = by_label(report)
    def buffer(label):
        return steps[label].get("text", "")
    check("multiple selections edit both occurrences", steps["add-selection"].get("handled")
          and [r["length"] for r in steps["selections"]["ranges"]] == [6, 6]
          and buffer("selection-edit") == "token one\ntoken two\n")
    check("undo restores both occurrences and selections", buffer("undone") == "needle one\nneedle two\n"
          and steps["undone"]["ranges"] == steps["selections"]["ranges"], str(steps["undone"]["ranges"]))
    check("redo restores the multi-selection edit", buffer("redone") == "token one\ntoken two\n")
    check("multiple carets insert text on both lines", [r["length"] for r in steps["carets"]["ranges"]] == [0, 0]
          and buffer("caret-edit") == "token! one\ntoken! two\n")
    bracket = steps["matching-bracket"]
    check("Go to Matching Bracket reaches the method's closer", bracket.get("handled") and bracket.get("line") == 6, str(bracket))
    check("typing an opener inserts a bracket pair", "ping();" in buffer("bracket-pair"), buffer("bracket-pair"))
    check("typing a quote inserts the closing quote", 'String text = "";' in buffer("quote-pair"), buffer("quote-pair"))
    check("line commenting and uncommenting", "// int marker" in buffer("comment-line") and "// int marker" not in buffer("uncommented"))
    check("block commenting and uncommenting", "/* marker */" in buffer("comment-block") and "int marker = 0;" in buffer("uncommented"))
    check("Enter indents the new line inside the method", "\n        // autoindented" in buffer("autoindent"), buffer("autoindent"))


def steps_editor_panels(project):
    root = f"{project}/editor-panels"
    os.makedirs(root)
    path = f"{root}/PanelProbe.java"
    with open(path, "w") as file:
        file.write("class PanelProbe {\n    void run() {\n        int item12 = 1;\n"
                   "        int item34 = 2;\n    }\n}\n// fold marker\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "open", "path": path},
        {"op": "wait", "seconds": 1},
        {"op": "foldPosition", "text": "// fold marker", "label": "expanded-before"},
        {"op": "action", "action": "collapseAllRegions", "label": "collapse"},
        {"op": "foldPosition", "text": "// fold marker", "label": "collapsed"},
        {"op": "action", "action": "expandAllRegions", "label": "expand"},
        {"op": "foldPosition", "text": "// fold marker", "label": "expanded-after"},
        {"op": "gutterClick", "action": "foldRibbon", "before": "void run", "label": "gutter-collapse"},
        {"op": "foldPosition", "text": "// fold marker", "label": "gutter-collapsed"},
        {"op": "gutterClick", "action": "foldRibbon", "before": "void run", "label": "gutter-expand"},
        {"op": "foldPosition", "text": "// fold marker", "label": "gutter-expanded"},
        {"op": "findPanel", "action": "show"},
        {"op": "findPanel", "action": "Find", "text": "item"},
        {"op": "wait", "seconds": 0.5},
        {"op": "bufferText", "label": "literal-first"},
        {"op": "findPanel", "action": "Next Match"},
        {"op": "bufferText", "label": "literal-next"},
        {"op": "findPanel", "action": "Use Regular Expression"},
        {"op": "findPanel", "action": "Find", "text": "item([0-9]+)"},
        {"op": "findPanel", "action": "Replace with…", "text": "value$1"},
        {"op": "wait", "seconds": 0.5},
        {"op": "bufferText", "label": "regex-match"},
        {"op": "findPanel", "action": "Replace All"},
        {"op": "wait", "seconds": 0.5},
        {"op": "bufferText", "label": "replaced"},
        {"op": "editorUndo"},
        {"op": "bufferText", "label": "undo-replace"},
        {"op": "splitEditor", "action": "right"},
        {"op": "wait", "seconds": 0.5},
        {"op": "splitEditor", "label": "split"},
        {"op": "select", "before": "item12", "count": 6},
        {"op": "type", "text": "edit12", "action": "singleInsertion"},
        {"op": "splitEditor", "label": "mirrored"},
        {"op": "splitEditor", "action": "close", "label": "closed"},
    ]


def evaluate_editor_panels(report, project, release):
    steps = by_label(report)
    before = steps["expanded-before"]
    collapsed = steps["collapsed"]
    after = steps["expanded-after"]
    original = before["text"]
    check("folding hides and restores lines without editing text",
          steps["collapse"]["handled"] and steps["expand"]["handled"]
          and collapsed["y"] < before["y"] == after["y"]
          and collapsed["text"] == after["text"] == original, str([before, collapsed, after]))
    gutter_collapsed = steps["gutter-collapsed"]
    gutter_expanded = steps["gutter-expanded"]
    check("the gutter chevron toggles a single fold",
          steps["gutter-collapse"]["ok"] and steps["gutter-expand"]["ok"]
          and collapsed["y"] < gutter_collapsed["y"] < before["y"] == gutter_expanded["y"]
          and gutter_collapsed["text"] == gutter_expanded["text"] == original,
          str([steps["gutter-collapse"], steps["gutter-expand"]]))
    literal = steps["literal-first"]["ranges"][0]
    next_match = steps["literal-next"]["ranges"][0]
    check("literal search selects and advances between matches",
          literal["length"] == next_match["length"] == 4 and literal["location"] != next_match["location"])
    regex = steps["regex-match"]["ranges"][0]
    check("regex search selects the number suffix", regex["length"] == 6)
    check("replace all expands captures and supports undo",
          steps["replaced"]["text"] == original.replace("item", "value")
          and steps["undo-replace"]["text"] == original, steps["replaced"]["text"])
    edited = original.replace("item12", "edit12")
    check("split editor mirrors edits and preserves the buffer when closed",
          steps["split"]["buffers"] == [original, original]
          and steps["mirrored"]["buffers"] == [edited, edited]
          and steps["closed"]["buffers"] == [edited], str(steps["mirrored"]))


# Markers are a keyword, a string, then symbols. The last symbols are chosen where the grammar
# leaves the default text colour and the semantic pass applies one the theme actually paints:
# a Java field use (`property`), a Swift stored property (`property`), and a TypeScript namespace
# name (`type.class`). Locals and parameters peel to `variable`, which this theme does not colour.
HIGHLIGHT_FIXTURES = {
    "java": ('class Highlight {\n    void paint() {\n        int other = kept;\n    } // paint\n    String kept = "{";\n}\n',
             "class", '"{"', "kept", "Highlight"),
    "swift": ('struct Highlight {\n    let token = "sample"\n    func paint(input: String) -> String {\n'
               '        return token + input\n    }\n}\n', "struct", '"sample"', "token", "input"),
    "ts": ('namespace highlight {\n    export function paint(input: string): string {\n'
           '        return "sample";\n    }\n}\n', "namespace", '"sample"', "highlight", "input"),
}


def steps_pull_up(project):
    """Pull Up a method through the editor action: preview bypass applies the plan, then one undo restores both files."""
    root = f"{project}/pull-up"
    os.makedirs(root)
    base = f"{root}/Base.java"
    child = f"{root}/Child.java"
    with open(base, "w") as file:
        file.write("public class Base {\n    int base() { return 1; }\n}\n")
    with open(child, "w") as file:
        file.write("public class Child extends Base {\n    int add(int n) { return n + base(); }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "open", "path": child, "label": "open-child"},
        {"op": "waitIndexed", "name": "Base", "seconds": 15, "label": "indexed-base"},
        {"op": "waitIndexed", "name": "Child", "seconds": 15, "label": "indexed-child"},
        {"op": "refactor", "action": "pullUp", "name": "", "after": "int ", "seconds": 8, "label": "pull-up"},
        {"op": "readFiles", "paths": [base, child], "label": "files-after"},
        {"op": "undoRefactoring", "label": "undo"},
        {"op": "readFiles", "paths": [base, child], "label": "files-undone"},
    ]


def evaluate_pull_up(report, project, release):
    steps = by_label(report)
    refactor = steps["pull-up"]
    check("Pull Up previews and applies through the editor action",
          refactor.get("ok") is True and refactor.get("previewSheetBypassed") is True and not refactor.get("failure"),
          str(refactor))
    root = f"{project}/pull-up"
    after = steps["files-after"].get("files") or {}
    base = (after.get(f"{root}/Base.java") or {}).get("disk", "")
    child = (after.get(f"{root}/Child.java") or {}).get("text", "")
    check("Pull Up moves the method into the superclass",
          "int add(int n)" in base and "int add(int n)" not in child and "extends Base" in child,
          f"base={base!r} child={child!r}")
    undone = steps["files-undone"].get("files") or {}
    base_before = (undone.get(f"{root}/Base.java") or {}).get("disk", "")
    child_before = (undone.get(f"{root}/Child.java") or {}).get("text", "")
    check("one Undo restores both files",
          "int add(int n)" not in base_before and "int add(int n)" in child_before,
          f"undone={undone!r}")


def steps_editor_highlighting(project):
    root = f"{project}/editor-highlighting"
    os.makedirs(root)
    steps = [{"op": "openFolder", "path": root, "action": "disableAutosave"}]
    for extension, (source, *markers) in HIGHLIGHT_FIXTURES.items():
        path = f"{root}/Highlight.{extension}"
        with open(path, "w") as file:
            file.write(source)
        steps.extend([
            {"op": "highlightPreference", "action": "off"},
            {"op": "open", "path": path},
            {"op": "wait", "seconds": 1},
            {"op": "highlightColors", "text": "|".join(markers), "label": f"{extension}-syntax"},
            {"op": "highlightPreference", "action": "on"},
            {"op": "wait", "seconds": 1},
            {"op": "highlightColors", "text": "|".join(markers), "label": f"{extension}-semantic"},
            {"op": "highlightPreference", "action": "off"},
            {"op": "wait", "seconds": 0.5},
            {"op": "highlightColors", "text": "|".join(markers), "label": f"{extension}-restored"},
        ])
    return steps + [
        {"op": "open", "path": f"{root}/Highlight.java"},
        {"op": "select", "after": "void paint() {"},
        {"op": "bracketEmphasis", "label": "bracket-on"},
        {"op": "bracketInsertionOff"},
        {"op": "select", "before": "void paint"},
        {"op": "bracketEmphasis", "label": "bracket-cleared"},
        {"op": "select", "after": "void paint() {"},
        {"op": "bracketEmphasis", "label": "bracket-insertion-off"},
    ]


def evaluate_editor_highlighting(report, project, release):
    steps = by_label(report)
    for extension, (_, keyword, literal, *symbols) in HIGHLIGHT_FIXTURES.items():
        syntax = steps[f"{extension}-syntax"].get("colors", {})
        semantic = steps[f"{extension}-semantic"].get("colors", {})
        restored = steps[f"{extension}-restored"].get("colors", {})
        check(f"{extension} syntax styles distinguish keyword and string",
              len(syntax) == 4 and syntax[keyword] != syntax[literal], str(syntax))
        check(f"{extension} semantic coloring changes identifiers and restores syntax when disabled",
              len(semantic) == 4 and len(syntax) == 4 and syntax == restored
              and semantic[keyword] == syntax[keyword] and semantic[literal] == syntax[literal]
              and any(semantic[symbol] != syntax[symbol] for symbol in symbols),
              str({"syntax": syntax, "semantic": semantic, "restored": restored}))
    java = HIGHLIGHT_FIXTURES["java"][0]
    expected = [java.index("{", java.index("void paint")), java.index("} // paint")]
    check("the caret highlights the structural pair independently of automatic insertion",
          steps["bracket-on"].get("offsets") == expected
          and steps["bracket-cleared"].get("offsets") == []
          and steps["bracket-insertion-off"].get("offsets") == expected,
          str([steps[label] for label in ("bracket-on", "bracket-cleared", "bracket-insertion-off")]))


def steps_java_navigation(project):
    """A two-file plain folder: a field and a method on one class, an interface the method implements."""
    root = f"{project}/java-navigation"
    os.makedirs(f"{root}/demo")
    shape = f"{root}/demo/Shape.java"
    circle = f"{root}/demo/Circle.java"
    with open(shape, "w") as file:
        file.write("package demo;\npublic interface Shape {\n    void paint();\n}\n")
    with open(circle, "w") as file:
        file.write("package demo;\npublic class Circle implements Shape {\n    public int radius;\n"
                    "    public void paint() {}\n    public void use(Circle circle) {\n"
                    "        circle.paint();\n        int n = circle.radius;\n    }\n"
                    "    void infer() {\n        Circle made = new Circle();\n        var seen = made;\n        seen\n    }\n"
                    "    void again(Circle box) {\n        box\n        box.paint();\n    }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "waitIndexed", "name": "demo.Circle", "seconds": 40, "label": "wait-circle"},
        {"op": "waitIndexed", "name": "demo.Shape", "seconds": 5, "label": "wait-shape"},
        {"op": "open", "path": circle, "label": "open-circle"},
        {"op": "completion", "after": "        seen", "text": ".", "expect": ["radius"], "seconds": 4, "label": "var-members"},
        {"op": "completion", "after": "        box", "text": ".", "expect": ["radius", "paint"], "seconds": 4, "label": "members"},
        {"op": "open", "path": shape, "label": "open-shape"},
        {"op": "select", "after": "void "},
        {"op": "action", "action": "goToImplementation", "seconds": 3, "label": "implementation"},
        {"op": "open", "path": circle, "label": "reopen-circle"},
        {"op": "select", "after": "use("},
        {"op": "action", "action": "goToTypeDefinition", "seconds": 3, "label": "type-definition"},
        {"op": "select", "after": "void "},
        {"op": "action", "action": "findUsages", "seconds": 0.3, "label": "find-usages"},
        {"op": "usages", "seconds": 8, "count": 2, "label": "usages"},
    ]


def evaluate_java_navigation(report, project, release):
    steps = by_label(report)
    check("the plain-folder classes are indexed",
          steps["wait-circle"].get("classResolved") is True and steps["wait-shape"].get("classResolved") is True,
          f"circle {steps['wait-circle'].get('classResolved')} shape {steps['wait-shape'].get('classResolved')}")
    inferred = steps["var-members"]
    check("completion after var offers the initializer's members",
          inferred.get("ok") and inferred.get("expectedPresent") and "radius" in inferred.get("items", []),
          f"{inferred.get('itemCount')} items: {', '.join(inferred.get('items', [])[:12])}")
    members = steps["members"]
    items = members.get("items", [])
    check("member completion lists the field and the method",
          members.get("ok") and members.get("expectedPresent") and "radius" in items and "paint" in items,
          f"{members.get('itemCount')} items: {', '.join(items[:12])}")
    landed = steps["implementation"]
    check("go to implementation opens the class that implements the interface method",
          landed.get("handled") is True and landed.get("moved") is True
          and landed.get("file", "").endswith("Circle.java") and "void paint" in landed.get("lineText", ""),
          f"handled={landed.get('handled')} moved={landed.get('moved')} {landed.get('file', '')}: {landed.get('lineText', '')}")
    typed = steps["type-definition"]
    check("go to type definition lands on the class declaration",
          typed.get("handled") is True and typed.get("moved") is True
          and typed.get("file", "").endswith("Circle.java") and "class Circle" in typed.get("lineText", ""),
          f"handled={typed.get('handled')} moved={typed.get('moved')} line {typed.get('line')}: {typed.get('lineText', '')}")
    usages = steps["usages"]
    texts = [row.get("text", "") for row in usages.get("rows", [])]
    check("find usages lists both calls in the Usages panel",
          usages.get("ok") is True and usages.get("count", 0) >= 2 and sum(".paint(" in text for text in texts) >= 2,
          f"count {usages.get('count')} searching {usages.get('searching')}: {texts}")


def steps_editor_appearance(project):
    root = f"{project}/editor-appearance"
    os.makedirs(root)
    path = f"{root}/Paint.java"
    with open(path, "w") as file:
        file.write("class Paint {\n    int radius;\n}\n")
    marker = {"text": "class"}
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "open", "path": path},
        {"op": "wait", "seconds": 0.8},
        {"op": "appearance", "label": "baseline", **marker},
        {"op": "appearance", "action": "font", "name": "Monaco", "seconds": 20, "label": "font", **marker},
        {"op": "appearance", "action": "lineHeight", "seconds": 2.0, "label": "line-height", **marker},
        {"op": "appearance", "action": "zoomIn", "label": "zoom", **marker},
        {"op": "appearance", "action": "theme", "name": "hextech-light", "label": "theme", **marker},
        {"op": "appearance", "action": "reset", "label": "reset", **marker},
    ]


def evaluate_editor_appearance(report, project, release):
    steps = by_label(report)
    base, font, height, zoom, theme, reset = (steps[name] for name in ("baseline", "font", "line-height", "zoom", "theme", "reset"))
    check("the editor typesets the default font before any settings change",
          base.get("ok") and "Menlo" in base.get("font", "") and 12 <= base.get("fontSize", 0) <= 14,
          f"{base.get('font')} {base.get('fontSize')} theme {base.get('themeID')}")
    check("a font setting is typeset at the chosen family and size",
          font.get("ok") and "Monaco" in font.get("font", "") and 19 <= font.get("fontSize", 0) <= 21
          and font.get("preferenceSize") == 20,
          f"{font.get('font')} {font.get('fontSize')} preference {font.get('preferenceSize')}")
    check("the line-height setting changes the typeset line at the same font size",
          height.get("lineHeightMultiplier") == 2 and height.get("fontSize") == font.get("fontSize")
          and height.get("lineHeight", 0) > font.get("lineHeight", 0) * 1.5,
          f"at {font.get('fontSize')}pt, {font.get('lineHeight')} then {height.get('lineHeight')} multiplier {height.get('lineHeightMultiplier')}")
    check("zooming scales the typeset size without changing the font setting",
          zoom.get("zoom") == 110 and zoom.get("preferenceSize") == 20 and zoom.get("fontSize", 0) > font.get("fontSize", 0) + 1,
          f"zoom {zoom.get('zoom')}% typeset {zoom.get('fontSize')} preference {zoom.get('preferenceSize')}")
    check("a theme change recolors the typeset keyword",
          theme.get("themeID") == "hextech-light" and theme.get("color") and theme.get("color") != base.get("color"),
          f"{base.get('color')} -> {theme.get('color')}")
    check("resetting restores the default theme, font, zoom and line height",
          reset.get("themeID") == "armada-dark" and "Menlo" in reset.get("font", "")
          and reset.get("zoom") == 100 and abs(reset.get("lineHeightMultiplier", 0) - 1.2) < 0.01
          and 12 <= reset.get("fontSize", 0) <= 14,
          f"theme {reset.get('themeID')} {reset.get('font')} {reset.get('fontSize')} zoom {reset.get('zoom')} height {reset.get('lineHeightMultiplier')}")


def steps_index_follow(project):
    """Open a plain Java folder, then add and rewrite a class from outside the editor."""
    root = f"{project}/index-follow"
    os.makedirs(f"{root}/demo")
    first = f"{root}/demo/First.java"
    second = f"{root}/demo/Second.java"
    with open(first, "w") as file:
        file.write("package demo;\npublic class First {}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "waitIndexed", "name": "demo.First", "seconds": 40, "label": "ready"},
        {"op": "writeFile", "path": second, "text": "package demo;\npublic class Second {}\n", "label": "add-second"},
        {"op": "waitIndexed", "name": "demo.Second", "seconds": 20, "label": "added"},
        {"op": "writeFile", "path": second, "text": "package demo;\npublic class Third {}\n", "label": "rewrite-third"},
        {"op": "waitIndexed", "name": "demo.Third", "seconds": 20, "label": "rewritten"},
        {"op": "waitIndexed", "name": "demo.Second", "action": "absent", "seconds": 20, "label": "old-name-gone"},
    ]


def steps_rename_languages(project):
    """Rename a Swift function and a TypeScript export that each have a use in a second file, then undo."""
    root = f"{project}/rename-languages"
    os.makedirs(root)
    swift_decl = f"{root}/Rename.swift"
    swift_use = f"{root}/Call.swift"
    ts_decl = f"{root}/declared.ts"
    ts_use = f"{root}/caller.ts"
    with open(swift_decl, "w") as file:
        file.write("func computeSwiftRename() {}\n")
    with open(swift_use, "w") as file:
        file.write("func caller() { computeSwiftRename() }\n")
    with open(ts_decl, "w") as file:
        file.write("export function computeTypeScriptRename(): void {}\n")
    with open(ts_use, "w") as file:
        file.write('import { computeTypeScriptRename } from "./declared";\nexport function caller() { computeTypeScriptRename(); }\n')
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "waitSymbol", "action": "swift", "name": "computeSwiftRename", "seconds": 20, "label": "wait-swift"},
        {"op": "open", "path": swift_decl},
        {"op": "rename", "before": "computeSwiftRename(", "name": "computeRenamed", "seconds": 8, "label": "swift-rename"},
        {"op": "readFiles", "paths": [swift_decl, swift_use], "label": "swift-after"},
        {"op": "undoRefactoring", "label": "swift-undo"},
        {"op": "readFiles", "paths": [swift_decl, swift_use], "label": "swift-restored"},
        {"op": "open", "path": ts_decl},
        {"op": "rename", "before": "computeTypeScriptRename(", "name": "computeRenamedTs", "seconds": 8, "label": "ts-rename"},
        {"op": "readFiles", "paths": [ts_decl, ts_use], "label": "ts-after"},
        {"op": "undoRefactoring", "label": "ts-undo"},
        {"op": "readFiles", "paths": [ts_decl, ts_use], "label": "ts-restored"},
    ]


def evaluate_rename_languages(report, project, release):
    steps = by_label(report)
    root = f"{project}/rename-languages"
    check("the Swift function is indexed", steps["wait-swift"].get("ok") is True)
    swift_after = steps["swift-after"].get("files", {})
    swift_decl = swift_after.get(f"{root}/Rename.swift", {}).get("text", "")
    swift_use = swift_after.get(f"{root}/Call.swift", {}).get("text", "") or swift_after.get(f"{root}/Call.swift", {}).get("disk", "")
    check("Swift rename rewrites the declaration and the other file",
          steps["swift-rename"].get("ok") and "func computeRenamed()" in swift_decl and "computeRenamed()" in swift_use
          and "computeSwiftRename" not in swift_decl and "computeSwiftRename" not in swift_use,
          f"rename {steps['swift-rename']} decl {swift_decl!r} use {swift_use!r}")
    swift_back = steps["swift-restored"].get("files", {})
    restored_decl = swift_back.get(f"{root}/Rename.swift", {}).get("text", "")
    restored_use = swift_back.get(f"{root}/Call.swift", {}).get("text", "") or swift_back.get(f"{root}/Call.swift", {}).get("disk", "")
    check("Swift rename undo restores both files",
          steps["swift-undo"].get("ok") and "func computeSwiftRename()" in restored_decl and "computeSwiftRename()" in restored_use,
          f"undo {steps['swift-undo']} decl {restored_decl!r} use {restored_use!r}")
    ts_after = steps["ts-after"].get("files", {})
    ts_decl = ts_after.get(f"{root}/declared.ts", {}).get("text", "")
    ts_use = ts_after.get(f"{root}/caller.ts", {}).get("text", "") or ts_after.get(f"{root}/caller.ts", {}).get("disk", "")
    check("TypeScript rename rewrites the export and the import",
          steps["ts-rename"].get("ok") and "function computeRenamedTs(" in ts_decl and "computeRenamedTs" in ts_use
          and "computeTypeScriptRename" not in ts_decl and "computeTypeScriptRename" not in ts_use,
          f"rename {steps['ts-rename']} decl {ts_decl!r} use {ts_use!r}")
    ts_back = steps["ts-restored"].get("files", {})
    ts_decl_back = ts_back.get(f"{root}/declared.ts", {}).get("text", "")
    ts_use_back = ts_back.get(f"{root}/caller.ts", {}).get("text", "") or ts_back.get(f"{root}/caller.ts", {}).get("disk", "")
    check("TypeScript rename undo restores both files",
          steps["ts-undo"].get("ok") and "computeTypeScriptRename" in ts_decl_back and "computeTypeScriptRename" in ts_use_back,
          f"undo {steps['ts-undo']} decl {ts_decl_back!r} use {ts_use_back!r}")


def steps_rename_modules(project):
    """Rename a method declared in one Gradle module and called from another, then compile."""
    root = f"{project}/rename-modules"
    os.makedirs(f"{root}/app/src/main/java/app")
    os.makedirs(f"{root}/lib/src/main/java/lib")
    with open(f"{root}/settings.gradle", "w") as file:
        file.write("rootProject.name = 'probe'\ninclude 'app', 'lib'\n")
    with open(f"{root}/lib/build.gradle", "w") as file:
        file.write("plugins { id 'java' }\n")
    with open(f"{root}/app/build.gradle", "w") as file:
        file.write("plugins { id 'java' }\ndependencies { implementation project(':lib') }\n")
    lib = f"{root}/lib/src/main/java/lib/Lib.java"
    app = f"{root}/app/src/main/java/app/App.java"
    with open(lib, "w") as file:
        file.write("package lib;\npublic class Lib { public static int probeValue() { return 7; } }\n")
    with open(app, "w") as file:
        file.write("package app;\npublic class App {\n"
                    "    public static void main(String[] args) { System.out.println(lib.Lib.probeValue()); }\n}\n")
    return [
        {"op": "openFolder", "path": root, "label": "open-folder"},
        {"op": "waitSheet", "seconds": 30, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "waitGradleSynced", "seconds": 240, "label": "synced"},
        {"op": "waitIndexed", "name": "lib.Lib", "seconds": 40, "label": "wait-lib"},
        {"op": "waitIndexed", "name": "app.App", "seconds": 20, "label": "wait-app"},
        {"op": "open", "path": lib, "label": "open-lib"},
        {"op": "rename", "before": "probeValue(", "name": "probeRenamed", "seconds": 12, "label": "rename"},
        {"op": "readFiles", "paths": [lib, app], "label": "renamed"},
        {"op": "gradleModuleRun", "path": ":app", "name": "compileJava", "text": "BUILD SUCCESSFUL", "seconds": 180, "label": "compile"},
        {"op": "readFiles", "paths": [lib, app], "label": "compiled"},
    ]


def evaluate_rename_modules(report, project, release):
    steps = by_label(report)
    root = f"{project}/rename-modules"
    lib = f"{root}/lib/src/main/java/lib/Lib.java"
    app = f"{root}/app/src/main/java/app/App.java"
    check("both modules are indexed",
          steps["wait-lib"].get("classResolved") is True and steps["wait-app"].get("classResolved") is True,
          f"lib {steps['wait-lib'].get('classResolved')} app {steps['wait-app'].get('classResolved')}")
    renamed = steps["rename"]
    files = renamed.get("transactionFiles") or []
    check("rename touches the declaring module and the calling module",
          renamed.get("ok") is True and "Lib.java" in files and "App.java" in files,
          f"files {files!r} failure {renamed.get('renameFailure')!r}")
    after = steps["compiled"].get("files", {})
    lib_disk = after.get(lib, {}).get("disk", "")
    app_disk = after.get(app, {}).get("disk", "")
    check("both files on disk use the new name",
          "probeRenamed()" in lib_disk and "probeRenamed()" in app_disk
          and "probeValue" not in lib_disk and "probeValue" not in app_disk,
          f"lib {lib_disk!r} app {app_disk!r}")
    log = steps["compile"].get("log") or ""
    check("compiling the calling module succeeds",
          steps["compile"].get("ok") is True and "BUILD SUCCESSFUL" in log and ":app:compileJava" in log,
          f"target {steps['compile'].get('target')!r} log {log[-500:]!r}")


def steps_unsaved_definition(project):
    """Go to definition of a method that exists only in the unsaved buffer."""
    root = f"{project}/unsaved-definition"
    os.makedirs(root)
    java = f"{root}/Unsaved.java"
    with open(java, "w") as file:
        file.write("class Unsaved {\n    void run() {\n        fresh();\n    }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "open", "path": java},
        {"op": "type", "before": "    void run", "text": "    void fresh() {}\n", "action": "singleInsertion", "label": "insert"},
        {"op": "wait", "seconds": 0.6, "label": "settle"},
        {"op": "readFiles", "paths": [java], "label": "files"},
        {"op": "select", "after": "        fresh", "label": "caret"},
        {"op": "action", "action": "goToDefinition", "seconds": 4, "label": "definition"},
    ]


def evaluate_unsaved_definition(report, project, release):
    steps = by_label(report)
    java = f"{project}/unsaved-definition/Unsaved.java"
    files = steps["files"].get("files", {}).get(java, {})
    text, disk = files.get("text", ""), files.get("disk", "")
    check("the method exists in the buffer and not on disk",
          "void fresh()" in text and "void fresh()" not in disk, f"buffer {text!r} disk {disk!r}")
    landed = steps["definition"]
    check("go to definition opens the unsaved declaration",
          landed.get("moved") and landed.get("line") == 2 and "void fresh" in str(landed.get("lineText", "")),
          str(landed))


def steps_symbols(project):
    """Go to Symbol for a Java method, a Swift function, and a TypeScript function."""
    root = f"{project}/symbols"
    os.makedirs(f"{root}/demo")
    java = f"{root}/demo/SymbolProbe.java"
    swift = f"{root}/SymbolProbe.swift"
    typescript = f"{root}/SymbolProbe.ts"
    with open(java, "w") as file:
        file.write("package demo;\n\npublic class SymbolProbe {\n    void computeJavaOnly() {}\n}\n")
    with open(swift, "w") as file:
        file.write("struct SymbolProbe {\n    func computeSwiftOnly() {}\n}\n")
    with open(typescript, "w") as file:
        file.write("export class SymbolProbe {\n    computeTypeScriptOnly(): void {}\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "waitIndexed", "name": "demo.SymbolProbe", "seconds": 40, "label": "wait-java"},
        {"op": "waitSymbol", "action": "swift", "name": "computeSwiftOnly", "seconds": 20, "label": "wait-swift"},
        {"op": "waitSymbol", "action": "typescript", "name": "computeTypeScriptOnly", "seconds": 20, "label": "wait-typescript"},
        {"op": "palette", "action": "goToSymbol", "text": "computeJavaOnly", "path": java, "count": 4, "label": "java"},
        {"op": "palette", "action": "goToSymbol", "text": "computeSwiftOnly", "path": swift, "count": 2, "label": "swift"},
        {"op": "palette", "action": "goToSymbol", "text": "computeTypeScriptOnly", "path": typescript, "count": 2, "label": "typescript"},
    ]


def evaluate_symbols(report, project, release):
    steps = by_label(report)
    check("the Java type is indexed", steps["wait-java"].get("classResolved") is True,
          f"{steps['wait-java'].get('ms', 0):.0f} ms")
    check("the Swift function is indexed", steps["wait-swift"].get("ok") is True)
    check("the TypeScript function is indexed", steps["wait-typescript"].get("ok") is True)
    expected = [("java", "SymbolProbe.java", 4), ("swift", "SymbolProbe.swift", 2), ("typescript", "SymbolProbe.ts", 2)]
    for label, filename, line in expected:
        result = steps[label]
        check(f"Go to Symbol opens {filename} at the declaration",
              result.get("ok") and result.get("file") == filename and result.get("line") == line, str(result))


def steps_keybinding(project):
    """Writes keybindings.json in the disposable home and reloads it onto the open editor."""
    root = f"{project}/keybinding"
    os.makedirs(root)
    note = f"{root}/Note.txt"
    with open(note, "w") as file:
        file.write("hello\n")
    binding = '[{"key": "cmd+shift+y", "command": "selectLines"}]\n'
    removal = '[{"key": "cmd+shift+y", "command": "-"}]\n'
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "open", "path": note},
        {"op": "keybinding", "action": "cmd+shift+y", "label": "before"},
        {"op": "keybinding", "action": "cmd+shift+y", "text": binding, "name": "selectLines", "label": "reloaded"},
        {"op": "keybinding", "action": "cmd+shift+y", "text": removal, "name": "-", "label": "cleared"},
    ]


def evaluate_keybinding(report, project, release):
    steps = by_label(report)
    before, reloaded, cleared = steps["before"], steps["reloaded"], steps["cleared"]
    check("the key is free before the file is written",
          before.get("ok") is True and before.get("action") != "selectLines",
          f"action {before.get('action')!r}")
    check("Reload applies a new binding to the open editor",
          reloaded.get("ok") is True and reloaded.get("action") == "selectLines",
          f"action {reloaded.get('action')!r} issues {reloaded.get('issues')}")
    check("Reload removes that binding when the file says so",
          cleared.get("ok") is True and not cleared.get("action"),
          f"action {cleared.get('action')!r} issues {cleared.get('issues')}")


def steps_menu_keybinding(project):
    """Rebinds the Find menu item from keybindings.json, then restores the preset shortcut."""
    root = f"{project}/menu-keybinding"
    os.makedirs(root)
    note = f"{root}/Note.txt"
    with open(note, "w") as file:
        file.write("hello\n")
    binding = '[{"key": "cmd+shift+y", "command": "menu.find"}]\n'
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "open", "path": note},
        {"op": "keybinding", "action": "cmd+f", "path": "menu.find", "expect": ["cmd+f"], "label": "before"},
        {"op": "keybinding", "action": "cmd+shift+y", "path": "menu.find", "text": binding, "expect": ["cmd+shift+y"], "label": "reloaded"},
        {"op": "keybinding", "action": "cmd+f", "path": "menu.find", "text": "[]\n", "expect": ["cmd+f"], "label": "restored"},
    ]


def evaluate_menu_keybinding(report, project, release):
    steps = by_label(report)
    before, reloaded, restored = steps["before"], steps["reloaded"], steps["restored"]
    check("Find starts on the preset shortcut",
          before.get("ok") is True and before.get("menuKey") == "cmd+f",
          f"menu {before.get('menuKey')!r} issues {before.get('issues')}")
    check("Reload applies the file to the Find menu item",
          reloaded.get("ok") is True and reloaded.get("menuKey") == "cmd+shift+y",
          f"menu {reloaded.get('menuKey')!r} issues {reloaded.get('issues')}")
    check("a file that drops the entry restores the preset shortcut",
          restored.get("ok") is True and restored.get("menuKey") == "cmd+f",
          f"menu {restored.get('menuKey')!r} issues {restored.get('issues')}")


def steps_completion_chain(project):
    """One-hop chains at an int assignment: a local's method, and a no-arg call's method."""
    root = f"{project}/completion-chain"
    os.makedirs(f"{root}/demo")
    with open(f"{root}/demo/Box.java", "w") as file:
        file.write("package demo;\npublic class Box {\n    public int value() { return 1; }\n}\n")
    with open(f"{root}/demo/Use.java", "w") as file:
        file.write(
            "package demo;\npublic class Use {\n    Box inner() { return new Box(); }\n"
            "    void run() {\n        Box box = new Box();\n        int n = \n    }\n}\n"
        )
    with open(f"{root}/demo/Rank.java", "w") as file:
        file.write(
            "package demo;\npublic class Rank {\n    void run() {\n"
            "        int alpha = 1;\n        int alpine = 2;\n        a\n    }\n}\n"
        )
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "waitIndexed", "name": "demo.Box", "seconds": 40, "label": "wait-box"},
        {"op": "open", "path": f"{root}/demo/Use.java"},
        {"op": "completion", "after": "int n = ", "text": "", "expect": ["box.value", "inner().value"],
         "seconds": 6, "label": "chain"},
        {"op": "open", "path": f"{root}/demo/Rank.java"},
        {"op": "completion", "after": "        a", "text": "l", "expect": ["alpha", "alpine"],
         "seconds": 4, "label": "rank"},
    ]


def evaluate_completion_chain(report, project, release):
    steps = by_label(report)
    check("the receiver type is indexed", steps["wait-box"].get("classResolved") is True,
          f"{steps['wait-box'].get('ms', 0):.0f} ms")
    chain = steps["chain"]
    items = chain.get("items", [])
    check("completion at an int assignment offers the local's method",
          chain.get("ok") and any(item.startswith("box.value") for item in items),
          f"expected {chain.get('expectedPresent')} items {items[:16]}")
    check("the same popup offers the no-arg call chain",
          any(item.startswith("inner().value") for item in items),
          f"items {items[:16]}")
    ranked = steps["rank"].get("items", [])
    alpha = ranked.index("alpha") if "alpha" in ranked else -1
    alpine = ranked.index("alpine") if "alpine" in ranked else -1
    info(f"same-score locals: alpha at {alpha}, alpine at {alpine}, items {ranked[:12]}")


def evaluate_index_follow(report, project, release):
    steps = by_label(report)
    check("opening the folder indexes its class", steps["ready"].get("classResolved") is True,
          f"{steps['ready'].get('ms', 0):.0f} ms")
    check("a class written outside the editor is indexed",
          steps["add-second"].get("ok") is True and steps["added"].get("classResolved") is True,
          f"resolved {steps['added'].get('classResolved')} in {steps['added'].get('ms', 0):.0f} ms")
    check("rewriting that file replaces the indexed class",
          steps["rewritten"].get("classResolved") is True and steps["old-name-gone"].get("ok") is True
          and steps["old-name-gone"].get("classResolved") is False,
          f"third {steps['rewritten'].get('classResolved')} second still {steps['old-name-gone'].get('classResolved')}")


def steps_index_rename(project):
    """Rename a Java file and a TypeScript file outside the editor, then add and rewrite a TypeScript class."""
    root = f"{project}/index-rename"
    os.makedirs(f"{root}/demo")
    java = f"{root}/demo/First.java"
    moved = f"{root}/demo/Moved.java"
    ts = f"{root}/Widget.ts"
    ts_moved = f"{root}/WidgetMoved.ts"
    added = f"{root}/Added.ts"
    with open(java, "w") as file:
        file.write("package demo;\npublic class First {}\n")
    with open(ts, "w") as file:
        file.write("export class WidgetTs {}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "waitIndexed", "name": "demo.First", "path": java, "seconds": 40, "label": "ready-java"},
        {"op": "waitSymbol", "action": "typescript", "name": "WidgetTs", "path": ts, "seconds": 20, "label": "ready-ts"},
        {"op": "moveFile", "paths": [java, moved], "label": "move-java"},
        {"op": "waitIndexed", "name": "demo.First", "path": moved, "seconds": 20, "label": "java-moved"},
        {"op": "moveFile", "paths": [ts, ts_moved], "label": "move-ts"},
        {"op": "waitSymbol", "action": "typescript", "name": "WidgetTs", "path": ts_moved, "seconds": 20, "label": "ts-moved"},
        {"op": "writeFile", "path": added, "text": "export class AddedTs {}\n", "label": "add-ts"},
        {"op": "waitSymbol", "action": "typescript", "name": "AddedTs", "path": added, "seconds": 20, "label": "ts-added"},
        {"op": "writeFile", "path": added, "text": "export class RewrittenTs {}\n", "label": "rewrite-ts"},
        {"op": "waitSymbol", "action": "typescript", "name": "RewrittenTs", "path": added, "seconds": 20, "label": "ts-rewritten"},
        {"op": "waitSymbol", "action": "typescript", "name": "AddedTs", "text": "absent", "seconds": 20, "label": "ts-old-gone"},
    ]


def evaluate_index_rename(report, project, release):
    steps = by_label(report)

    def at(step, filename):
        paths = [step.get("sourceFile") or ""] + list(step.get("files") or [])
        return any(path.endswith("/" + filename) for path in paths)

    ready_java, ready_ts = steps["ready-java"], steps["ready-ts"]
    check("the Java class is indexed from its original file",
          ready_java.get("ok") is True and at(ready_java, "First.java"),
          f"source {ready_java.get('sourceFile')!r}")
    check("the TypeScript class is indexed from its original file",
          ready_ts.get("ok") is True and at(ready_ts, "Widget.ts"),
          f"files {ready_ts.get('files')!r}")
    moved_java = steps["java-moved"]
    check("renaming the Java file outside the editor keeps the class and drops the old path",
          steps["move-java"].get("ok") is True and moved_java.get("ok") is True and at(moved_java, "Moved.java"),
          f"source {moved_java.get('sourceFile')!r}")
    moved_ts = steps["ts-moved"]
    check("renaming the TypeScript file outside the editor keeps the class and drops the old path",
          steps["move-ts"].get("ok") is True and moved_ts.get("ok") is True and at(moved_ts, "WidgetMoved.ts"),
          f"files {moved_ts.get('files')!r}")
    added, rewritten, gone = steps["ts-added"], steps["ts-rewritten"], steps["ts-old-gone"]
    check("a TypeScript class written outside the editor is indexed",
          steps["add-ts"].get("ok") is True and added.get("ok") is True and at(added, "Added.ts"),
          f"files {added.get('files')!r}")
    check("rewriting that TypeScript file replaces the indexed class",
          steps["rewrite-ts"].get("ok") is True and rewritten.get("ok") is True and at(rewritten, "Added.ts")
          and gone.get("ok") is True and gone.get("found") is False,
          f"rewritten {rewritten.get('files')!r} old {gone.get('found')}")


def steps_swift_quick_fix(project):
    """Apply two Swift inspection quick fixes, then compile the package with swift build."""
    root = f"{project}/swift-quick-fix"
    os.makedirs(f"{root}/Sources/QuickFix")
    with open(f"{root}/Package.swift", "w") as file:
        file.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                    "let package = Package(name: \"QuickFix\", targets: [.target(name: \"QuickFix\")])\n")
    swift = f"{root}/Sources/QuickFix/Check.swift"
    with open(swift, "w") as file:
        file.write("private let unusedProbe = 1\n"
                    "func keep(_ xs: [Int]) -> Bool {\n"
                    "    return xs.first(where: { $0 > 1 }) != nil\n"
                    "}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "open", "path": swift},
        {"op": "select", "before": "unusedProbe", "label": "caret"},
        {"op": "quickFix", "name": "Safe delete 'unusedProbe'", "seconds": 20, "label": "delete"},
        {"op": "select", "before": "first(where:", "label": "caret-contains"},
        {"op": "quickFix", "name": "Use 'contains(where:)'", "seconds": 20, "label": "contains"},
        {"op": "swiftBuild", "seconds": 150, "label": "compile"},
    ]


def evaluate_swift_quick_fix(report, project, release):
    steps = by_label(report)
    deleted = steps["delete"]
    text = deleted.get("text") or ""
    check("Swift quick fix deletes the unused private declaration",
          deleted.get("ok") is True and deleted.get("changed") is True and "unusedProbe" not in text and "func keep(" in text,
          f"titles {deleted.get('titles')!r} problems {deleted.get('problems')!r} text {text!r}")
    contains = steps["contains"]
    fixed = contains.get("text") or ""
    check("Swift quick fix replaces first(where:) != nil with contains(where:)",
          contains.get("ok") is True and contains.get("changed") is True
          and "xs.contains(where: { $0 > 1 })" in fixed and "first(where:" not in fixed,
          f"titles {contains.get('titles')!r} text {fixed!r}")
    built = steps["compile"]
    check("swift build compiles the fixed package",
          built.get("ok") is True and built.get("saved") is True and built.get("status") == 0,
          f"status {built.get('status')} saved {built.get('saved')} output {(built.get('output') or '')[-300:]!r}")


def steps_typescript_diagnostics(project):
    """A TypeScript syntax error is listed, opened from Problems, and cleared by the edit that fixes it."""
    root = f"{project}/ts-diagnostics"
    os.makedirs(root)
    path = f"{root}/Broken.ts"
    with open(path, "w") as file:
        file.write("export function broken( {\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "open", "path": path},
        {"op": "problems", "name": "error", "count": 1, "seconds": 12, "label": "problems"},
        {"op": "clickProblem", "path": "Broken.ts", "name": "Syntax error", "seconds": 1, "label": "click"},
        {"op": "type", "before": "{", "text": ")", "label": "fix"},
        {"op": "wait", "seconds": 2, "label": "settle"},
        {"op": "problems", "count": 0, "label": "cleared"},
        {"op": "bufferText", "label": "buffer"},
    ]


def evaluate_typescript_diagnostics(report, project, release):
    steps = by_label(report)
    rows = steps["problems"].get("rows", [])
    syntax = [row for row in rows if row.get("file") == "Broken.ts" and row.get("source") == "TypeScript" and row.get("message") == "Syntax error"]
    check("a TypeScript syntax error is listed", len(syntax) >= 1, f"rows {rows!r}")
    click = steps["click"]
    check("clicking that row opens the error",
          click.get("ok", True) and os.path.basename(click.get("file", "")) == "Broken.ts" and click.get("line") == click.get("expectedLine"),
          f"click {click}")
    cleared = [row for row in steps["cleared"].get("rows", []) if row.get("file") == "Broken.ts" and row.get("message") == "Syntax error"]
    text = steps["buffer"].get("text") or ""
    check("fixing the buffer clears the syntax error",
          "broken( )" in text and not cleared,
          f"text {text!r} remaining {cleared!r}")


def steps_explorer_link(project):
    """Expand a symlink in the live Explorer and refuse New File through it."""
    base = f"{project}/explorer-link"
    root = f"{base}/project"
    outside = f"{base}/outside"
    os.makedirs(f"{root}/real")
    os.makedirs(f"{outside}/nested")
    with open(f"{root}/real/inside.txt", "w") as file:
        file.write("inside\n")
    with open(f"{outside}/nested/deep.txt", "w") as file:
        file.write("deep\n")
    os.symlink(outside, f"{root}/linked")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "explorer", "path": "linked", "action": "read", "seconds": 8, "label": "closed"},
        {"op": "explorer", "path": "linked", "action": "newFile", "text": "ProbeNote.txt", "label": "new-file"},
        {"op": "explorer", "path": "linked", "action": "expand", "name": "nested", "seconds": 5, "label": "opened"},
        {"op": "explorer", "path": "linked/nested", "action": "expand", "name": "deep.txt", "seconds": 5, "label": "nested"},
        {"op": "explorer", "path": "linked/nested/deep.txt", "action": "rename", "text": "renamed.txt", "label": "rename"},
        {"op": "explorer", "path": "linked/nested/deep.txt", "action": "duplicate", "label": "duplicate"},
        {"op": "explorer", "path": "linked/nested/deep.txt", "action": "trash", "label": "trash"},
        {"op": "explorer", "path": "real/inside.txt", "action": "move", "text": "linked/moved.txt", "label": "move"},
        {"op": "writeFile", "path": f"{outside}/later.txt", "text": "later\n", "label": "write-later"},
        {"op": "explorer", "path": "linked", "action": "collapse", "label": "collapse"},
        {"op": "explorer", "path": "linked", "action": "expand", "name": "later.txt", "seconds": 5, "label": "reexpanded"},
    ]


def evaluate_explorer_link(report, project, release):
    steps = by_label(report)
    closed, opened, nested = steps["closed"], steps["opened"], steps["reexpanded"]
    check("a linked folder is a directory and is not read until it is expanded",
          closed.get("ok") is True and closed.get("isDirectory") is True and closed.get("isLinked") is True
          and "nested" not in closed.get("children", []),
          f"children {closed.get('children')!r} linked {closed.get('isLinked')}")
    for label in ("new-file", "rename", "duplicate", "trash", "move"):
        step = steps[label]
        check(f"{label} through an outward link is refused",
              step.get("ok") is True and step.get("created") == "" and "outside the project" in (step.get("error") or ""),
              f"created {step.get('created')!r} error {step.get('error')!r}")
    check("expanding the link lists the folder outside the project",
          opened.get("ok") is True and "nested" in opened.get("children", []),
          f"children {opened.get('children')!r}")
    check("expanding a folder under the link lists its file",
          steps["nested"].get("ok") is True and "deep.txt" in steps["nested"].get("children", []),
          f"children {steps['nested'].get('children')!r}")
    check("expanding the link again reads a file added outside the project",
          nested.get("ok") is True and "later.txt" in nested.get("children", []),
          f"children {nested.get('children')!r}")


def steps_excluded_folder(project):
    """Mark a folder excluded and check the Explorer, Go to File, and Find in Files."""
    root = f"{project}/excluded-folder"
    os.makedirs(f"{root}/kept")
    os.makedirs(f"{root}/skip")
    with open(f"{root}/kept/visible.txt", "w") as file:
        file.write("visible-token\n")
    with open(f"{root}/skip/hidden.txt", "w") as file:
        file.write("hidden-token\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "explorer", "path": "skip", "action": "exclude", "name": "hidden.txt", "text": "visible.txt",
         "seconds": 12, "label": "excluded"},
        {"op": "findInFiles", "text": "hidden-token", "seconds": 8, "label": "hidden-search"},
        {"op": "findInFiles", "text": "visible-token", "seconds": 8, "label": "visible-search"},
    ]


def evaluate_excluded_folder(report, project, release):
    steps = by_label(report)
    excluded = steps["excluded"]
    check("Mark as Excluded dims the folder and drops it when excluded files are hidden",
          excluded.get("ok") is True and excluded.get("marked") is True and "skip" not in excluded.get("visible", []),
          f"marked {excluded.get('marked')} visible {excluded.get('visible')!r}")
    check("Go to File keeps the other file and drops the excluded one",
          any(path.startswith("kept/") for path in excluded.get("kept", []))
          and not any(path.startswith("skip/") for path in excluded.get("hidden", [])),
          f"kept {excluded.get('kept')!r} hidden {excluded.get('hidden')!r}")
    check("Find in Files skips the excluded folder and still searches the rest",
          "hidden.txt" not in steps["hidden-search"].get("files", [])
          and "visible.txt" in steps["visible-search"].get("files", []),
          f"hidden {steps['hidden-search'].get('files')!r} visible {steps['visible-search'].get('files')!r}")


def steps_swift_build_error(project):
    """Build a package that does not compile and open the error from Problems."""
    root = f"{project}/swift-build-error"
    os.makedirs(f"{root}/Sources/BrokenPkg")
    with open(f"{root}/Package.swift", "w") as file:
        file.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                    "let package = Package(name: \"BrokenPkg\", targets: [.target(name: \"BrokenPkg\")])\n")
    with open(f"{root}/Sources/BrokenPkg/Broken.swift", "w") as file:
        file.write("func broken() -> Int {\n    return \"no\"\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "swiftBuild", "seconds": 120, "label": "build"},
        {"op": "problems", "name": "error", "count": 1, "seconds": 5, "label": "problems"},
        {"op": "clickProblem", "path": "Broken.swift", "name": "cannot convert", "seconds": 1, "label": "click"},
    ]


def evaluate_swift_build_error(report, project, release):
    steps = by_label(report)
    built = steps["build"]
    check("swift build reports the type error",
          built.get("ran") is True and built.get("status") not in (0, None, -1) and "error:" in (built.get("output") or ""),
          f"status {built.get('status')} output {(built.get('output') or '')[-300:]!r}")
    rows = [row for row in steps["problems"].get("rows", [])
            if row.get("file") == "Broken.swift" and row.get("source") == "swiftc" and row.get("line") == 2]
    check("Problems lists the compiler error on line 2", len(rows) >= 1, f"rows {steps['problems'].get('rows')!r}")
    click = steps["click"]
    check("clicking that row opens the error",
          click.get("ok", True) and os.path.basename(click.get("file", "")) == "Broken.swift"
          and click.get("line") == click.get("expectedLine") == 2,
          f"click {click}")


def steps_swift_package(project):
    """Build a two-target package and run its test."""
    root = f"{project}/swift-package"
    os.makedirs(f"{root}/Sources/ProbePkg")
    os.makedirs(f"{root}/Tests/ProbePkgTests")
    with open(f"{root}/Package.swift", "w") as file:
        file.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                    "let package = Package(name: \"ProbePkg\", targets: [\n"
                    "    .target(name: \"ProbePkg\"),\n"
                    "    .testTarget(name: \"ProbePkgTests\", dependencies: [\"ProbePkg\"]),\n"
                    "])\n")
    with open(f"{root}/Sources/ProbePkg/Add.swift", "w") as file:
        file.write("func addProbe(_ a: Int, _ b: Int) -> Int { a + b }\n")
    with open(f"{root}/Tests/ProbePkgTests/AddTests.swift", "w") as file:
        file.write("import Testing\n@testable import ProbePkg\n"
                    "@Test func addProbeAdds() { #expect(addProbe(2, 3) == 5) }\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "swiftBuild", "seconds": 120, "label": "build"},
        {"op": "swiftBuild", "action": "test", "seconds": 180, "label": "test"},
    ]


def evaluate_swift_package(report, project, release):
    steps = by_label(report)
    built, tested = steps["build"], steps["test"]
    check("swift build of the package succeeds",
          built.get("ok") is True and built.get("status") == 0 and "Build complete" in (built.get("output") or ""),
          f"status {built.get('status')} output {(built.get('output') or '')[-200:]!r}")
    output = tested.get("output") or ""
    check("swift test runs the package test",
          tested.get("ok") is True and tested.get("status") == 0 and "addProbeAdds() passed" in output,
          f"status {tested.get('status')} output {output[-500:]!r}")


def steps_swift_manifest(project):
    """Import a package with two executables and a test, then reload after the manifest changes."""
    root = f"{project}/swift-manifest"
    os.makedirs(f"{root}/Sources/Tool")
    os.makedirs(f"{root}/Sources/Other")
    os.makedirs(f"{root}/Tests/ProbePkgTests")
    def manifest(extra):
        return (
            "// swift-tools-version:5.9\nimport PackageDescription\n"
            "let package = Package(\n"
            "    name: \"ProbePkg\",\n"
            "    products: [\n"
            "        .executable(name: \"Tool\", targets: [\"Tool\"]),\n"
            "        .executable(name: \"Other\", targets: [\"Other\"]),\n"
            + extra +
            "    ],\n"
            "    targets: [\n"
            "        .executableTarget(name: \"Tool\"),\n"
            "        .executableTarget(name: \"Other\"),\n"
            + extra.replace(".executable(name: \"Added\", targets: [\"Added\"]),\n",
                            ".executableTarget(name: \"Added\"),\n") +
            "        .testTarget(name: \"ProbePkgTests\", dependencies: [\"Tool\"]),\n"
            "    ]\n)\n"
        )
    with open(f"{root}/Package.swift", "w") as file:
        file.write(manifest(""))
    with open(f"{root}/Sources/Tool/main.swift", "w") as file:
        file.write("print(1)\n")
    with open(f"{root}/Sources/Other/main.swift", "w") as file:
        file.write("print(2)\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "swiftpm", "text": "build,test,run Tool,run Other", "seconds": 8, "label": "imported"},
        {"op": "writeFile", "path": f"{root}/Package.swift", "text": manifest(
            "        .executable(name: \"Added\", targets: [\"Added\"]),\n")},
        {"op": "swiftpm", "action": "changed", "seconds": 8, "label": "banner"},
        {"op": "swiftpm", "action": "reload", "text": "run Added", "seconds": 8, "label": "reloaded"},
    ]


def evaluate_swift_manifest(report, project, release):
    steps = by_label(report)
    imported = steps["imported"]
    tasks = imported.get("tasks") or []
    check("opening the package lists both executables and the test",
          imported.get("ok") is True and imported.get("modules") == 3
          and all(name in tasks for name in ("build", "test", "run Tool", "run Other")),
          f"modules {imported.get('modules')} tasks {tasks!r} targets {imported.get('targets')!r}")
    check("changing Package.swift raises the reload banner",
          steps["banner"].get("ok") is True and steps["banner"].get("changed") is True,
          f"changed {steps['banner'].get('changed')}")
    reloaded = steps["reloaded"]
    check("reloading reads the added executable",
          reloaded.get("ok") is True and reloaded.get("modules") == 4 and "run Added" in (reloaded.get("tasks") or [])
          and "Added" in (reloaded.get("targets") or []),
          f"modules {reloaded.get('modules')} tasks {reloaded.get('tasks')!r}")


def steps_swift_modules(project):
    """Open a library plus an executable that uses it, then build the executable."""
    root = f"{project}/swift-modules"
    os.makedirs(f"{root}/Sources/Lib")
    os.makedirs(f"{root}/Sources/Tool")
    with open(f"{root}/Package.swift", "w") as file:
        file.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                    "let package = Package(\n"
                    "    name: \"Mods\",\n"
                    "    products: [\n"
                    "        .library(name: \"Lib\", targets: [\"Lib\"]),\n"
                    "        .executable(name: \"Tool\", targets: [\"Tool\"]),\n"
                    "    ],\n"
                    "    targets: [\n"
                    "        .target(name: \"Lib\"),\n"
                    "        .executableTarget(name: \"Tool\", dependencies: [\"Lib\"]),\n"
                    "    ]\n)\n")
    with open(f"{root}/Sources/Lib/Lib.swift", "w") as file:
        file.write("public func probeValue() -> Int { 7 }\n")
    with open(f"{root}/Sources/Tool/main.swift", "w") as file:
        file.write("import Lib\nprint(probeValue())\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "swiftpm", "text": "build,run Tool", "seconds": 8, "label": "imported"},
        {"op": "swiftBuild", "seconds": 120, "label": "build"},
    ]


def evaluate_swift_modules(report, project, release):
    steps = by_label(report)
    imported = steps["imported"]
    check("the package lists the library and the executable",
          imported.get("ok") is True and imported.get("modules") == 2
          and imported.get("targets") == ["Lib", "Tool"] and "run Tool" in (imported.get("tasks") or []),
          f"modules {imported.get('modules')} targets {imported.get('targets')!r} tasks {imported.get('tasks')!r}")
    built = steps["build"]
    root = f"{project}/swift-modules/.build"
    products = []
    if os.path.isdir(root):
        for dirpath, _, filenames in os.walk(root):
            if "Tool" in filenames:
                products.append(os.path.join(dirpath, "Tool"))
    executable = next((path for path in products if os.access(path, os.X_OK) and not os.path.isdir(path)), "")
    check("swift build produces the executable that depends on the library",
          built.get("ok") is True and built.get("status") == 0 and "Build complete" in (built.get("output") or "")
          and bool(executable),
          f"status {built.get('status')} product {executable!r} output {(built.get('output') or '')[-200:]!r}")


def steps_swift_stream(project):
    """Run an executable that prints, waits, then writes stderr, and watch the console live."""
    root = f"{project}/swift-stream"
    os.makedirs(f"{root}/Sources/Tool")
    with open(f"{root}/Package.swift", "w") as file:
        file.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                    "let package = Package(name: \"StreamPkg\", targets: [.executableTarget(name: \"Tool\")])\n")
    with open(f"{root}/Sources/Tool/main.swift", "w") as file:
        file.write("import Foundation\n"
                    "print(\"stdout-early\")\n"
                    "fflush(stdout)\n"
                    "Thread.sleep(forTimeInterval: 1.2)\n"
                    "fputs(\"stderr-late\\n\", stderr)\n"
                    "fflush(stderr)\n"
                    "Thread.sleep(forTimeInterval: 0.4)\n"
                    "print(\"stdout-late\")\n"
                    "fflush(stdout)\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "swiftStream", "seconds": 150, "label": "stream"},
    ]


def evaluate_swift_stream(report, project, release):
    step = by_label(report)["stream"]
    lines = step.get("lines") or []
    stdout = [line for line in lines if line.get("text") == "stdout-early" and line.get("stream") == "stdout"]
    stderr = [line for line in lines if line.get("text") == "stderr-late" and line.get("stream") == "stderr"]
    check("stdout and stderr reach the console while the command is running",
          step.get("ok") is True and step.get("status") == 0
          and step.get("stdoutWhileRunning") is True and step.get("stderrWhileRunning") is True
          and len(stdout) == 1 and len(stderr) == 1,
          f"status {step.get('status')} stdout {step.get('stdoutWhileRunning')} stderr {step.get('stderrWhileRunning')} lines {lines!r} output {(step.get('output') or '')[-300:]!r}")


def steps_cancel_chain(project):
    """Cancel an index walk, a superseded search, a completion request, and a running command."""
    root = f"{project}/cancel-chain"
    os.makedirs(f"{root}/Sources/Tool")
    with open(f"{root}/Package.swift", "w", encoding="utf-8") as handle:
        handle.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                     "let package = Package(name: \"CancelChain\", targets: [.executableTarget(name: \"Tool\")])\n")
    with open(f"{root}/Sources/Tool/main.swift", "w", encoding="utf-8") as handle:
        handle.write("import Foundation\n"
                     "struct ProbeCancelledType {\n"
                     "    func probeMarker() {}\n"
                     "}\n"
                     "// early-marker\n"
                     "print(\"started\")\n"
                     "fflush(stdout)\n"
                     "Thread.sleep(forTimeInterval: 30)\n"
                     "print(\"finished\")\n"
                     "fflush(stdout)\n"
                     "let value = ProbeCancelledType()\n"
                     "value\n")
    with open(f"{root}/Sources/Tool/Late.swift", "w", encoding="utf-8") as handle:
        handle.write("// late-marker\n")
    opened = f"{root}/Sources/Tool/main.swift"
    return [
        {"op": "cancelChain", "action": "index", "path": root, "name": "ProbeCancelledType", "label": "index"},
        {"op": "open", "path": opened, "label": "open"},
        {"op": "cancelChain", "action": "search", "text": "late-marker", "name": "early-marker", "label": "search"},
        {"op": "cancelChain", "action": "completion", "after": "ProbeCancelledType()\nvalue", "seconds": 2, "label": "completion"},
        {"op": "swiftCancel", "action": "stop", "seconds": 150, "label": "run"},
    ]


def evaluate_cancel_chain(report, project, release):
    steps = by_label(report)
    indexed = steps["index"]
    check("cancelling the index walk publishes nothing, and the next walk does",
          indexed.get("ok") is True and "ProbeCancelledType" not in (indexed.get("dropped") or [])
          and "ProbeCancelledType" in (indexed.get("published") or []),
          f"dropped {indexed.get('dropped')!r} published {indexed.get('published')!r}")
    found = steps["search"]
    check("a superseded search stops and only the later query is shown",
          found.get("ok") is True and found.get("cancelled") is True
          and "main.swift" in (found.get("files") or []) and "Late.swift" not in (found.get("files") or []),
          f"cancelled {found.get('cancelled')} files {found.get('files')!r} status {found.get('status')!r}")
    completion = steps["completion"]
    check("dismissing completion keeps the cancelled request off the screen",
          completion.get("ok") is True and completion.get("drew") is False,
          f"drew {completion.get('drew')} items {completion.get('items')!r}")
    stopped = steps["run"]
    check("stopping the running command keeps it from finishing",
          stopped.get("ok") is True and stopped.get("sawStarted") is True and stopped.get("cancelled") is True
          and stopped.get("finished") is False and stopped.get("running") is False,
          f"started {stopped.get('sawStarted')} cancelled {stopped.get('cancelled')} finished {stopped.get('finished')} running {stopped.get('running')}")


def steps_swift_cancel(project):
    """Cancel the import while it is syncing, reload, then stop a command after it has printed."""
    root = f"{project}/swift-cancel"
    os.makedirs(f"{root}/Sources/Tool")
    with open(f"{root}/Package.swift", "w") as file:
        file.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                    "let package = Package(name: \"CancelPkg\", targets: [.executableTarget(name: \"Tool\")])\n")
    with open(f"{root}/Sources/Tool/main.swift", "w") as file:
        file.write("import Foundation\n"
                    "print(\"started\")\n"
                    "fflush(stdout)\n"
                    "Thread.sleep(forTimeInterval: 30)\n"
                    "print(\"finished\")\n"
                    "fflush(stdout)\n")
    return [
        {"op": "swiftCancel", "action": "import", "path": root, "label": "cancelled-import"},
        {"op": "swiftCancel", "action": "reload", "text": "Tool", "label": "reloaded"},
        {"op": "swiftCancel", "action": "stop", "seconds": 150, "label": "stopped"},
    ]


def evaluate_swift_cancel(report, project, release):
    steps = by_label(report)
    cancelled = steps["cancelled-import"]
    check("cancelling the import leaves the package active and unsynced",
          cancelled.get("ok") is True and cancelled.get("caughtSyncing") is True
          and cancelled.get("sync") == "failed:SwiftPM sync cancelled" and cancelled.get("active") is True,
          f"sync {cancelled.get('sync')!r} caught {cancelled.get('caughtSyncing')} active {cancelled.get('active')} offMain {cancelled.get('offMainThread')}")
    reloaded = steps["reloaded"]
    check("reloading after the cancelled import reads the executable",
          reloaded.get("ok") is True and reloaded.get("modules") == 1 and reloaded.get("targets") == ["Tool"]
          and str(reloaded.get("sync", "")).startswith("synced:"),
          f"sync {reloaded.get('sync')!r} targets {reloaded.get('targets')!r}")
    stopped = steps["stopped"]
    check("stopping the running command keeps it from finishing",
          stopped.get("ok") is True and stopped.get("sawStarted") is True and stopped.get("cancelled") is True
          and stopped.get("finished") is False and stopped.get("running") is False,
          f"started {stopped.get('sawStarted')} cancelled {stopped.get('cancelled')} finished {stopped.get('finished')} running {stopped.get('running')} lines {stopped.get('lines')!r}")


def steps_swift_diagram(project):
    """Open Package Dependencies from Find Action for a three-package local graph."""
    root = f"{project}/swift-diagram"
    for name, dependency in (("Root", "Middle"), ("Middle", "Leaf"), ("Leaf", "")):
        source = f"{root}/{name}/Sources/{name}"
        os.makedirs(source)
        with open(f"{source}/{name}.swift", "w") as file:
            file.write(f"public struct {name} {{}}\n")
        packages = "" if not dependency else f'.package(path: "../{dependency}")'
        products = "" if not dependency else f'.product(name: "{dependency}", package: "{dependency}")'
        with open(f"{root}/{name}/Package.swift", "w") as file:
            file.write(
                "// swift-tools-version:5.9\nimport PackageDescription\n"
                "let package = Package(\n"
                f"    name: \"{name}\",\n"
                f"    products: [.library(name: \"{name}\", targets: [\"{name}\"])],\n"
                f"    dependencies: [{packages}],\n"
                f"    targets: [.target(name: \"{name}\", dependencies: [{products}])]\n"
                ")\n"
            )
    return [
        {"op": "openFolder", "path": f"{root}/Root", "action": "disableAutosave"},
        {"op": "swiftpm", "seconds": 8, "label": "imported"},
        {"op": "swiftpm", "action": "trust", "label": "trusted"},
        {"op": "palette", "action": "findAction", "text": "SwiftPM: Show Package Dependencies", "seconds": 3, "label": "find-action"},
        {"op": "diagram", "seconds": 90, "label": "diagram"},
    ]


def evaluate_swift_diagram(report, project, release):
    steps = by_label(report)
    imported = steps["imported"]
    check("the package is open before Find Action",
          imported.get("ok") is True and imported.get("active") is True and "Root" in (imported.get("targets") or []),
          f"active {imported.get('active')} targets {imported.get('targets')!r}")
    opened = steps["find-action"]
    check("Find Action runs SwiftPM: Show Package Dependencies",
          opened.get("ok") is True and opened.get("query") == "SwiftPM: Show Package Dependencies",
          f"query {opened.get('query')!r} error {opened.get('error')!r}")
    diagram = steps["diagram"]
    check("the diagram tab draws Root → Middle → Leaf",
          diagram.get("ok") is True and diagram.get("state") == "ready"
          and diagram.get("nodes") == ["Root", "Middle", "Leaf"]
          and diagram.get("edges") == ["Root → Middle", "Middle → Leaf"],
          f"state {diagram.get('state')!r} nodes {diagram.get('nodes')!r} edges {diagram.get('edges')!r} notice {diagram.get('notice')!r}")


def steps_swift_conflict(project):
    """Resolve a local package that requires a version its git tag does not provide, then a version it does."""
    root = f"{project}/swift-conflict"
    dependency = f"{root}/dependency"
    app = f"{root}/App"
    os.makedirs(f"{dependency}/Sources/Dependency")
    os.makedirs(f"{app}/Sources/App")
    with open(f"{dependency}/Package.swift", "w") as file:
        file.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                    "let package = Package(name: \"dependency\", "
                    "products: [.library(name: \"dependency\", targets: [\"Dependency\"])], "
                    "targets: [.target(name: \"Dependency\")])\n")
    with open(f"{dependency}/Sources/Dependency/Dependency.swift", "w") as file:
        file.write("public struct Dependency {}\n")
    subprocess.run(["git", "-C", dependency, "init", "-q"], check=True)
    subprocess.run(["git", "-C", dependency, "add", "."], check=True)
    subprocess.run(["git", "-C", dependency, "-c", "user.email=probe@example.com", "-c", "user.name=probe",
                    "commit", "-q", "-m", "init"], check=True)
    subprocess.run(["git", "-C", dependency, "tag", "1.0.0"], check=True)
    def manifest(requirement):
        return (
            "// swift-tools-version:5.9\nimport PackageDescription\n"
            "let package = Package(\n"
            "    name: \"App\",\n"
            f"    dependencies: [.package(url: \"{dependency}\", from: \"{requirement}\")],\n"
            "    targets: [.target(name: \"App\", dependencies: [.product(name: \"dependency\", package: \"dependency\")])]\n"
            ")\n"
        )
    with open(f"{app}/Package.swift", "w") as file:
        file.write(manifest("2.0.0"))
    with open(f"{app}/Sources/App/App.swift", "w") as file:
        file.write("import dependency\n")
    return [
        {"op": "openFolder", "path": app, "action": "disableAutosave"},
        {"op": "swiftpm", "seconds": 8, "label": "imported"},
        {"op": "swiftpm", "action": "trust", "label": "trusted"},
        {"op": "palette", "action": "findAction", "text": "SwiftPM: Resolve Packages", "seconds": 3, "label": "resolve"},
        {"op": "problems", "seconds": 60, "label": "conflict"},
        {"op": "clickProblem", "path": "Package.swift", "name": "Dependencies could not be resolved", "seconds": 1, "label": "click"},
        {"op": "swiftpm", "action": "idle", "seconds": 30, "label": "idle"},
        {"op": "writeFile", "path": f"{app}/Package.swift", "text": manifest("1.0.0")},
        {"op": "palette", "action": "findAction", "text": "SwiftPM: Resolve Packages", "seconds": 3, "label": "resolve-again"},
        {"op": "problems", "action": "empty", "seconds": 60, "label": "cleared"},
    ]


def evaluate_swift_conflict(report, project, release):
    steps = by_label(report)
    check("Find Action runs SwiftPM: Resolve Packages",
          steps["resolve"].get("ok") is True and steps["resolve"].get("query") == "SwiftPM: Resolve Packages",
          f"query {steps['resolve'].get('query')!r}")
    rows = [row for row in steps["conflict"].get("rows", [])
            if row.get("file") == "Package.swift" and row.get("source") == "SwiftPM dependency resolution"
            and "2.0.0..<3.0.0" in (row.get("message") or "")]
    check("Problems lists the unsatisfiable local version",
          len(rows) == 1 and rows[0].get("line") == 1,
          f"rows {steps['conflict'].get('rows')!r}")
    click = steps["click"]
    check("clicking that row opens Package.swift",
          click.get("ok", True) and os.path.basename(click.get("file", "")) == "Package.swift"
          and click.get("line") == click.get("expectedLine") == 1,
          f"click {click}")
    check("a resolvable requirement clears the conflict",
          steps["resolve-again"].get("ok") is True and steps["cleared"].get("ok") is True
          and steps["cleared"].get("rows") == [],
          f"rows {steps['cleared'].get('rows')!r}")


def steps_swift_launch(project):
    """Run two executables with different arguments and working directories."""
    root = f"{project}/swift-launch"
    os.makedirs(f"{root}/Sources/Alpha")
    os.makedirs(f"{root}/Sources/Beta")
    os.makedirs(f"{root}/work-alpha")
    os.makedirs(f"{root}/work-beta")
    with open(f"{root}/Package.swift", "w") as file:
        file.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                    "let package = Package(name: \"LaunchPkg\", targets: [\n"
                    "    .executableTarget(name: \"Alpha\"),\n"
                    "    .executableTarget(name: \"Beta\"),\n"
                    "])\n")
    program = ("import Foundation\n"
                "print(\"args:\\(CommandLine.arguments.dropFirst().joined(separator: \" \"))\")\n"
                "print(\"cwd:\\(FileManager.default.currentDirectoryPath)\")\n")
    for name in ("Alpha", "Beta"):
        with open(f"{root}/Sources/{name}/main.swift", "w") as file:
            file.write(program)
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "swiftpm", "seconds": 8, "label": "imported"},
        {"op": "swiftpm", "action": "trust", "label": "trusted"},
        {"op": "swiftpm", "action": "idle", "seconds": 30, "label": "idle"},
        {"op": "swiftLaunch", "action": "configure", "name": "Alpha", "text": "one two", "path": "work-alpha", "label": "alpha-settings"},
        {"op": "swiftLaunch", "action": "run", "name": "Alpha", "seconds": 120, "label": "alpha"},
        {"op": "swiftLaunch", "action": "configure", "name": "Beta", "text": "three four", "path": "work-beta", "label": "beta-settings"},
        {"op": "swiftLaunch", "action": "run", "name": "Beta", "seconds": 120, "label": "beta"},
    ]


def evaluate_swift_launch(report, project, release):
    steps = by_label(report)
    def ran(label, args, directory):
        step = steps[label]
        log = step.get("log") or ""
        command = step.get("command") or ""
        check(f"{label} runs with its own arguments and directory",
              step.get("ok") is True and f"args:{args}" in log and f"cwd:" in log and directory in log
              and args in command and "--package-path" in command and directory in (step.get("directory") or ""),
              f"command {command!r} directory {step.get('directory')!r} log {log!r}")
    ran("alpha", "one two", "work-alpha")
    ran("beta", "three four", "work-beta")


def steps_swift_toolchain(project):
    """Point SwiftPM at a stand-in swift and watch sync and build invoke it."""
    root = f"{project}/swift-toolchain"
    package = f"{root}/Pkg"
    os.makedirs(f"{package}/Sources/Pkg")
    os.makedirs(f"{root}/bin")
    log = f"{root}/swift.log"
    wrapper = f"{root}/bin/swift"
    with open(wrapper, "w") as file:
        file.write("#!/bin/sh\n"
                    f"printf '%s\\n' \"$0 $*\" >> {json.dumps(log)}\n"
                    "exec /usr/bin/swift \"$@\"\n")
    os.chmod(wrapper, 0o755)
    with open(f"{package}/Package.swift", "w") as file:
        file.write("// swift-tools-version:5.9\nimport PackageDescription\n"
                    "let package = Package(name: \"Pkg\", targets: [.target(name: \"Pkg\")])\n")
    with open(f"{package}/Sources/Pkg/Pkg.swift", "w") as file:
        file.write("public func probeValue() -> Int { 1 }\n")
    return [
        {"op": "swiftToolchain", "action": "select", "path": wrapper, "text": package, "label": "selected"},
        {"op": "openFolder", "path": package, "action": "disableAutosave"},
        {"op": "swiftToolchain", "action": "wait", "path": log, "text": "dump-package", "seconds": 20, "label": "sync"},
        {"op": "swiftBuild", "seconds": 120, "label": "build"},
    ]


def steps_run_config_gradle(project):
    """Launch saved Gradle run, Application, and JUnit configurations in one synced project."""
    root = f"{project}/run-config-gradle"
    os.makedirs(f"{root}/src/main/java/probe")
    os.makedirs(f"{root}/src/test/java/probe")
    with open(f"{root}/settings.gradle", "w") as file:
        file.write("rootProject.name = 'probe'\n")
    with open(f"{root}/build.gradle", "w") as file:
        file.write("plugins {\n    id 'java'\n    id 'application'\n}\n"
                    "application { mainClass = 'probe.Main' }\n"
                    "repositories { mavenCentral() }\n"
                    "dependencies { testImplementation 'junit:junit:4.13.2' }\n")
    with open(f"{root}/src/main/java/probe/Main.java", "w") as file:
        file.write("package probe;\npublic class Main {\n"
                    "    public static void main(String[] args) {\n"
                    "        System.out.println(\"args:\" + String.join(\" \", args));\n"
                    "    }\n}\n")
    with open(f"{root}/src/test/java/probe/MainTest.java", "w") as file:
        file.write("package probe;\nimport org.junit.Test;\nimport static org.junit.Assert.*;\n"
                    "public class MainTest {\n"
                    "    @Test public void probeAdds() { assertEquals(2, 1 + 1); }\n}\n")
    return [
        {"op": "openFolder", "path": root, "label": "open-folder"},
        {"op": "waitSheet", "seconds": 20, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "waitGradleSynced", "seconds": 240, "label": "synced"},
        {"op": "runConfig", "action": "gradle", "path": f"{root}/src/main/java/probe/Main.java", "seconds": 180, "label": "launched"},
    ]


def evaluate_run_config_gradle(report, project, release):
    step = by_label(report)["launched"]
    tests = " ".join(step.get("tests") or [])
    check("Gradle run, Application, and JUnit configurations each launch",
          step.get("ok") is True and "args:gradle-marker" in (step.get("gradle") or "")
          and "args:classpath-marker" in (step.get("application") or "")
          and ("probeAdds:passed" in tests or "probeAdds" in (step.get("junit") or "")),
          f"tests {tests!r} gradle {(step.get('gradleLog') or '')[-300:]!r} "
          f"app {(step.get('appLog') or '')[-300:]!r} junit {(step.get('junitLog') or '')[-300:]!r}")


def steps_run_config_maven(project):
    """Launch a saved Maven package configuration."""
    root = f"{project}/run-config-maven"
    os.makedirs(f"{root}/src/main/java/probe")
    with open(f"{root}/pom.xml", "w") as file:
        file.write("<project>\n  <modelVersion>4.0.0</modelVersion>\n"
                    "  <groupId>probe</groupId>\n  <artifactId>probe</artifactId>\n  <version>1.0</version>\n"
                    "  <properties>\n    <maven.compiler.release>17</maven.compiler.release>\n"
                    "    <project.build.sourceEncoding>UTF-8</project.build.sourceEncoding>\n  </properties>\n"
                    "</project>\n")
    with open(f"{root}/src/main/java/probe/Main.java", "w") as file:
        file.write("package probe;\npublic class Main {\n"
                    "    public static void main(String[] args) {\n"
                    "        System.out.println(\"maven-marker\");\n    }\n}\n")
    return [
        {"op": "openFolder", "path": root, "label": "open-folder"},
        {"op": "waitSheet", "seconds": 20, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "runConfig", "action": "maven", "seconds": 240, "label": "packaged"},
    ]


def steps_gradle_modules(project):
    """Sync a two-module Gradle build, run one task, and cancel a second run."""
    root = f"{project}/gradle-modules"
    os.makedirs(f"{root}/app/src/main/java/app")
    os.makedirs(f"{root}/lib/src/main/java/lib")
    with open(f"{root}/settings.gradle", "w") as file:
        file.write("rootProject.name = 'probe'\ninclude 'app', 'lib'\n")
    with open(f"{root}/lib/build.gradle", "w") as file:
        file.write("plugins { id 'java' }\n")
    with open(f"{root}/app/build.gradle", "w") as file:
        file.write("plugins { id 'java' }\n"
                    "dependencies { implementation project(':lib') }\n"
                    "tasks.register('probeSlow', Exec) {\n"
                    "    commandLine '/bin/sh', '-c', 'echo UMBRA_GRADLE_A; sleep 3; echo UMBRA_GRADLE_B'\n"
                    "}\n")
    with open(f"{root}/lib/src/main/java/lib/Lib.java", "w") as file:
        file.write("package lib;\npublic class Lib { public static int value() { return 1; } }\n")
    with open(f"{root}/app/src/main/java/app/App.java", "w") as file:
        file.write("package app;\npublic class App {\n"
                    "    public static void main(String[] args) { System.out.println(lib.Lib.value()); }\n}\n")
    return [
        {"op": "openFolder", "path": root, "label": "open-folder"},
        {"op": "waitSheet", "seconds": 30, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "waitGradleSynced", "seconds": 240, "label": "synced"},
        {"op": "gradleProject", "name": ":app:probeSlow", "seconds": 150, "label": "inspected"},
    ]


def steps_gradle_run_config(project):
    """Save a Gradle run configuration for one module's task and launch it."""
    root = f"{project}/gradle-run-config"
    os.makedirs(f"{root}/app/src/main/java/app")
    os.makedirs(f"{root}/lib/src/main/java/lib")
    with open(f"{root}/settings.gradle", "w") as file:
        file.write("rootProject.name = 'probe'\ninclude 'app', 'lib'\n")
    with open(f"{root}/lib/build.gradle", "w") as file:
        file.write("plugins { id 'java' }\n"
                    "tasks.register('probeLib', Exec) {\n"
                    "    commandLine '/bin/sh', '-c', 'echo UMBRA_LIB_TASK'\n"
                    "}\n")
    with open(f"{root}/app/build.gradle", "w") as file:
        file.write("plugins { id 'java' }\n"
                    "dependencies { implementation project(':lib') }\n"
                    "tasks.register('probeApp', Exec) {\n"
                    "    commandLine '/bin/sh', '-c', 'echo UMBRA_APP_TASK'\n"
                    "}\n")
    with open(f"{root}/lib/src/main/java/lib/Lib.java", "w") as file:
        file.write("package lib;\npublic class Lib {}\n")
    with open(f"{root}/app/src/main/java/app/App.java", "w") as file:
        file.write("package app;\npublic class App {}\n")
    return [
        {"op": "openFolder", "path": root, "label": "open-folder"},
        {"op": "waitSheet", "seconds": 30, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "waitGradleSynced", "seconds": 240, "label": "synced"},
        {"op": "gradleModuleRun", "path": ":app", "name": "probeApp", "text": "UMBRA_APP_TASK", "seconds": 180, "label": "launched"},
    ]


def evaluate_gradle_run_config(report, project, release):
    step = by_label(report)["launched"]
    log = step.get("log") or ""
    check("the saved configuration names the app module and its task",
          step.get("target") == ":app probeApp" and step.get("stored") is True,
          f"target {step.get('target')!r} stored {step.get('stored')!r}")
    check("launching it runs that module task and not the other module",
          step.get("ok") is True and "UMBRA_APP_TASK" in log and ":app:probeApp" in log and "UMBRA_LIB_TASK" not in log,
          f"task {step.get('task')!r} log {log[-400:]!r}")


def steps_gradle_toolchain(project):
    """Open a project whose wrapper Gradle cannot run on the newest JDK."""
    root = f"{project}/gradle-toolchain"
    os.makedirs(f"{root}/src/main/java")
    with open(f"{root}/settings.gradle", "w") as file:
        file.write("rootProject.name = 'probe'\n")
    with open(f"{root}/build.gradle", "w") as file:
        file.write("plugins { id 'java' }\n")
    gradle = shutil.which("gradle") or "/Users/alex/.sdkman/candidates/gradle/current/bin/gradle"
    subprocess.check_call(
        [gradle, "wrapper", "--gradle-version", "8.14", "--no-daemon"],
        cwd=root, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    # The probe home hides the real SDKMAN directory. A real directory of links is what the JDK
    # scan treats as an installation; a single symlink is skipped. JDK 24 stays hidden, because
    # the wrapper's cap would launch on it and never refuse the newer one.
    source = "/Users/alex/.sdkman/candidates/java/26.0.1-amzn"
    link = os.path.join(os.path.dirname(project), "home", ".sdkman", "candidates", "java", "26")
    os.makedirs(link)
    for name in os.listdir(source):
        os.symlink(os.path.join(source, name), os.path.join(link, name))
    return [
        {"op": "openFolder", "path": root, "label": "open-folder"},
        {"op": "waitSheet", "seconds": 30, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "waitGradleSynced", "seconds": 400, "label": "synced"},
    ]


def evaluate_gradle_toolchain(report, project, release):
    step = by_label(report)["synced"]
    console = step.get("console") or ""
    check("Gradle retries on a lower JDK after the automatic one is refused",
          "retrying on JDK" in console and "Unsupported class file major version" in console,
          f"sync {step.get('syncState')!r} console {console[-800:]!r}")


def steps_gradle_dependencies(project):
    """Resolve a Gradle library diagram that has to replace one requested version."""
    root = f"{project}/gradle-dependencies"
    os.makedirs(f"{root}/app/src/main/java/app")
    os.makedirs(f"{root}/lib/src/main/java/lib")
    with open(f"{root}/settings.gradle", "w") as file:
        file.write("rootProject.name = 'probe'\ninclude 'app', 'lib'\n")
    with open(f"{root}/build.gradle", "w") as file:
        file.write("subprojects {\n    apply plugin: 'java-library'\n    repositories { mavenCentral() }\n}\n")
    with open(f"{root}/lib/build.gradle", "w") as file:
        file.write("dependencies { api 'org.slf4j:slf4j-api:1.7.36' }\n")
    with open(f"{root}/app/build.gradle", "w") as file:
        file.write("dependencies {\n"
                    "    api project(':lib')\n"
                    "    api 'org.slf4j:slf4j-api:2.0.16'\n"
                    "}\n")
    with open(f"{root}/lib/src/main/java/lib/Lib.java", "w") as file:
        file.write("package lib;\npublic class Lib {}\n")
    with open(f"{root}/app/src/main/java/app/App.java", "w") as file:
        file.write("package app;\npublic class App {}\n")
    return [
        {"op": "openFolder", "path": root, "label": "open-folder"},
        {"op": "waitSheet", "seconds": 30, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "waitGradleSynced", "seconds": 240, "label": "synced"},
        {"op": "gradleDiagram", "name": ":app", "seconds": 180, "label": "diagram"},
    ]


def steps_maven_reactor(project):
    """Read a two-module Maven reactor, open its library diagram, then run and cancel one goal."""
    root = f"{project}/maven-reactor"
    os.makedirs(f"{root}/app/src/main/java/app")
    os.makedirs(f"{root}/lib/src/main/java/lib")
    # The probe home is empty, so Maven cannot download these. The reader still mediates them.
    repository = os.path.join(os.path.dirname(project), "home", ".m2", "repository")
    for version in ("1.7.36", "2.0.16"):
        dest = os.path.join(repository, "org", "slf4j", "slf4j-api", version)
        os.makedirs(dest)
        with zipfile.ZipFile(os.path.join(dest, f"slf4j-api-{version}.jar"), "w") as jar:
            jar.writestr("META-INF/MANIFEST.MF", "Manifest-Version: 1.0\n")
        with open(os.path.join(dest, f"slf4j-api-{version}.pom"), "w") as file:
            file.write("<project>\n  <modelVersion>4.0.0</modelVersion>\n"
                        f"  <groupId>org.slf4j</groupId>\n  <artifactId>slf4j-api</artifactId>\n  <version>{version}</version>\n"
                        "</project>\n")
    with open(f"{root}/pom.xml", "w") as file:
        file.write("<project>\n  <modelVersion>4.0.0</modelVersion>\n"
                    "  <groupId>probe</groupId>\n  <artifactId>probe</artifactId>\n  <version>1.0</version>\n"
                    "  <packaging>pom</packaging>\n  <modules>\n    <module>lib</module>\n    <module>app</module>\n"
                    "  </modules>\n  <build><plugins><plugin>\n"
                    "    <groupId>org.codehaus.mojo</groupId>\n    <artifactId>exec-maven-plugin</artifactId>\n"
                    "    <version>3.1.0</version>\n    <inherited>false</inherited>\n    <executions><execution>\n"
                    "      <id>probe-pause</id>\n      <phase>initialize</phase>\n      <goals><goal>exec</goal></goals>\n"
                    "      <configuration>\n        <executable>/bin/sh</executable>\n        <arguments>\n"
                    "          <argument>-c</argument>\n"
                    "          <argument>echo UMBRA_MAVEN_A; sleep 3; echo UMBRA_MAVEN_B</argument>\n"
                    "        </arguments>\n      </configuration>\n"
                    "    </execution></executions>\n  </plugin></plugins></build>\n</project>\n")
    with open(f"{root}/lib/pom.xml", "w") as file:
        file.write("<project>\n  <modelVersion>4.0.0</modelVersion>\n"
                    "  <parent>\n    <groupId>probe</groupId>\n    <artifactId>probe</artifactId>\n    <version>1.0</version>\n"
                    "  </parent>\n  <artifactId>lib</artifactId>\n  <dependencies>\n    <dependency>\n"
                    "      <groupId>org.slf4j</groupId>\n      <artifactId>slf4j-api</artifactId>\n"
                    "      <version>1.7.36</version>\n    </dependency>\n  </dependencies>\n</project>\n")
    with open(f"{root}/app/pom.xml", "w") as file:
        file.write("<project>\n  <modelVersion>4.0.0</modelVersion>\n"
                    "  <parent>\n    <groupId>probe</groupId>\n    <artifactId>probe</artifactId>\n    <version>1.0</version>\n"
                    "  </parent>\n  <artifactId>app</artifactId>\n  <dependencies>\n    <dependency>\n"
                    "      <groupId>probe</groupId>\n      <artifactId>lib</artifactId>\n      <version>1.0</version>\n"
                    "    </dependency>\n    <dependency>\n      <groupId>org.slf4j</groupId>\n"
                    "      <artifactId>slf4j-api</artifactId>\n      <version>2.0.16</version>\n"
                    "    </dependency>\n  </dependencies>\n</project>\n")
    with open(f"{root}/lib/src/main/java/lib/Lib.java", "w") as file:
        file.write("package lib;\npublic class Lib {}\n")
    with open(f"{root}/app/src/main/java/app/App.java", "w") as file:
        file.write("package app;\npublic class App {}\n")
    return [
        {"op": "openFolder", "path": root, "label": "open-folder"},
        {"op": "waitSheet", "seconds": 15, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "mavenReactor", "name": "probe:app", "path": ":app", "text": "compile", "seconds": 240, "label": "reactor"},
        {"op": "runConfig", "action": "maven", "path": ":app", "text": "compile", "name": "UMBRA_MAVEN_A", "seconds": 180, "label": "saved"},
    ]


def steps_maven_toolchain(project):
    """A Maven toolchain of JDK 8 hides java.net.http from the editor."""
    root = f"{project}/maven-toolchain"
    os.makedirs(f"{root}/src/main/java/app")
    with open(f"{root}/pom.xml", "w") as file:
        file.write("<project>\n  <modelVersion>4.0.0</modelVersion>\n"
                    "  <groupId>probe</groupId>\n  <artifactId>app</artifactId>\n  <version>1.0</version>\n"
                    "  <build><plugins><plugin>\n"
                    "    <groupId>org.apache.maven.plugins</groupId>\n"
                    "    <artifactId>maven-toolchains-plugin</artifactId>\n"
                    "    <version>3.2.0</version>\n"
                    "    <configuration><toolchains><jdk><version>8</version></jdk></toolchains></configuration>\n"
                    "  </plugin></plugins></build>\n</project>\n")
    with open(f"{root}/src/main/java/app/App.java", "w") as file:
        file.write("package app;\nimport java.net.http.HttpClient;\nimport java.util.List;\n"
                    "public class App {\n    HttpClient client;\n    List<String> names;\n}\n")
    return [
        {"op": "openFolder", "path": root, "label": "open-folder"},
        {"op": "mavenToolchain", "text": "8", "seconds": 30, "label": "toolchain"},
        {"op": "open", "path": f"{root}/src/main/java/app/App.java", "label": "open-file"},
        {"op": "problems", "name": "error", "count": 1, "seconds": 40, "label": "problems"},
    ]


def evaluate_maven_toolchain(report, project, release):
    step = by_label(report)["toolchain"]
    check("the POM's toolchain selects JDK 8",
          step.get("ok") is True and "8" in (step.get("releases") or []),
          f"sync {step.get('sync')!r} toolchains {step.get('toolchains')!r} releases {step.get('releases')!r}")
    rows = by_label(report)["problems"].get("rows") or []
    http = [row for row in rows if "HttpClient" in (row.get("message") or "") or "java.net.http" in (row.get("message") or "")]
    listed = [row for row in rows if "List" in (row.get("message") or "")]
    check("the editor rejects HttpClient and still accepts List",
          len(http) >= 1 and not listed,
          f"rows {rows!r}")


def steps_jdk_lambda(project):
    """Complete a lambda parameter once the JDK is indexed, then jump to a JDK method."""
    root = f"{project}/jdk-lambda"
    os.makedirs(f"{root}/app")
    path = f"{root}/app/App.java"
    with open(path, "w") as file:
        file.write("package app;\nimport java.util.List;\npublic class App {\n"
                    "    void run(List<String> items) {\n"
                    "        items.size();\n"
                    "        items.forEach(s -> {\n"
                    "            s\n"
                    "        });\n"
                    "    }\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave", "label": "open-folder"},
        {"op": "waitIndexed", "name": "java.lang.String", "seconds": 90, "label": "wait-string"},
        {"op": "waitIndexed", "name": "java.util.List", "seconds": 5, "label": "wait-list"},
        {"op": "open", "path": path, "label": "open-file"},
        {"op": "completion", "after": "            s", "text": ".", "expect": ["length"], "seconds": 8, "label": "lambda"},
        {"op": "select", "after": "items.size", "label": "caret-size"},
        {"op": "action", "action": "goToDefinition", "seconds": 4, "label": "jdk-method"},
    ]


def evaluate_jdk_lambda(report, project, release):
    steps = by_label(report)
    indexed = steps["wait-string"]
    check("the JDK classes are indexed",
          indexed.get("classResolved") is True and indexed.get("hasPlatformClasses") is True
          and steps["wait-list"].get("classResolved") is True,
          f"string {indexed.get('classResolved')} platform {indexed.get('hasPlatformClasses')} "
          f"list {steps['wait-list'].get('classResolved')} source {indexed.get('sourceFile')}")
    offered = steps["lambda"]
    items = offered.get("items") or []
    check("lambda parameter completion offers String.length",
          offered.get("ok") is True and offered.get("expectedPresent") is True and any(item.startswith("length") for item in items),
          f"{offered.get('itemCount')} items: {', '.join(items[:16])}")
    landed = steps["jdk-method"]
    check("go to definition opens the JDK method",
          landed.get("handled") is True and landed.get("moved") is True
          and not str(landed.get("file", "")).endswith("App.java") and "size" in str(landed.get("lineText", "")),
          f"handled={landed.get('handled')} moved={landed.get('moved')} {landed.get('file')}:{landed.get('line')} {landed.get('lineText')}")


def steps_maven_error(project):
    """Compile a broken Maven source and open the compiler error from Problems."""
    root = f"{project}/maven-error"
    os.makedirs(f"{root}/src/main/java/app")
    with open(f"{root}/pom.xml", "w") as file:
        file.write("<project>\n  <modelVersion>4.0.0</modelVersion>\n"
                    "  <groupId>probe</groupId>\n  <artifactId>app</artifactId>\n  <version>1.0</version>\n"
                    "</project>\n")
    with open(f"{root}/src/main/java/app/Broken.java", "w") as file:
        file.write("package app;\npublic class Broken {\n    UnknownType value;\n}\n")
    return [
        {"op": "openFolder", "path": root, "label": "open-folder"},
        {"op": "waitSheet", "seconds": 10, "label": "trust-sheet"},
        {"op": "dismissSheet", "name": "Trust Project", "label": "trust"},
        {"op": "runConfig", "action": "maven", "text": "compile", "name": "BUILD FAILURE", "seconds": 240, "label": "compile"},
        {"op": "problems", "name": "error", "count": 1, "seconds": 20, "label": "problems"},
        {"op": "clickProblem", "path": "Broken.java", "seconds": 1, "label": "opened"},
    ]


def evaluate_maven_error(report, project, release):
    compiled = by_label(report)["compile"]
    log = compiled.get("log") or ""
    check("Maven compile reports the broken source",
          compiled.get("ok") is True and "Maven exited 1" in log and "Maven exited 0" not in log,
          f"log {log[-300:]!r}")
    rows = by_label(report)["problems"].get("rows") or []
    broken = [row for row in rows if row.get("file") == "Broken.java" and row.get("source") == "maven"]
    check("Problems lists the Maven compiler error",
          len(broken) >= 1 and broken[0].get("line") == 3,
          f"rows {rows!r}")
    opened = by_label(report)["opened"]
    check("clicking the Maven error opens that line",
          os.path.basename(opened.get("file") or "") == "Broken.java" and opened.get("line") == opened.get("expectedLine") == 3,
          f"caret {opened.get('file')}:{opened.get('line')} wanted {opened.get('expectedLine')} message {opened.get('message')!r}")


def evaluate_maven_reactor(report, project, release):
    sheet = by_label(report)["trust-sheet"]
    notes = " ".join(sheet.get("notifications") or [])
    check("reading the POM does not ask for trust or run Maven",
          sheet.get("ok") is False and "Maven read finished" in notes,
          f"sheet {sheet.get('ok')!r} notes {notes!r}")
    step = by_label(report)["reactor"]
    modules = step.get("modules") or []
    tasks = step.get("tasks") or []
    nodes = step.get("nodes") or []
    dependencies = step.get("dependencies") or []
    check("Maven import reads both reactor modules",
          str(step.get("sync") or "").startswith("synced:") and ":app:app" in modules and ":lib:lib" in modules,
          f"sync {step.get('sync')!r} modules {modules!r}")
    check("each module lists package and compile",
          ":app:package" in tasks and ":lib:package" in tasks and ":app:compile" in tasks and ":lib:compile" in tasks,
          f"tasks {tasks!r}")
    check("the app module depends on the lib module",
          ":app → :lib" in (step.get("links") or []),
          f"links {step.get('links')!r}")
    check("the library diagram draws lib as a project",
          step.get("shown") is True and step.get("state") == "ready" and "project|lib|:lib" in nodes,
          f"state {step.get('state')!r} shown {step.get('shown')!r} nodes {nodes!r}")
    check("the dependency tree keeps the version Maven omitted",
          any("slf4j-api:1.7.36" in row and "omitted" in row for row in dependencies),
          f"dependencies {dependencies!r}")
    check("the module goal prints both markers and exits 0",
          step.get("exitedZero") is True,
          f"log {(step.get('streamLog') or '')[-300:]!r}")
    check("Maven output arrives while the goal is still running",
          step.get("streamAFirst") is True and step.get("streamAWhileRunning") is True and step.get("exitedZero") is True,
          f"first {step.get('streamAFirst')!r} a {step.get('streamAWhileRunning')!r} log {(step.get('streamLog') or '')[-240:]!r}")
    cancel_log = step.get("cancelLog") or ""
    check("cancelling the goal stops it before the second marker",
          step.get("cancelSawA") is True and step.get("cancelSawB") is False
          and (step.get("cancelNote") is True or "Maven was cancelled" in cancel_log),
          f"sawA {step.get('cancelSawA')!r} note {step.get('cancelNote')!r} sawB {step.get('cancelSawB')!r} "
          f"log {cancel_log[-240:]!r}")
    saved = by_label(report)["saved"]
    check("a saved configuration replays the app module goal",
          saved.get("ok") is True and str(saved.get("target") or "").startswith(":app ") and saved.get("stored") is True,
          f"target {saved.get('target')!r} stored {saved.get('stored')!r} log {(saved.get('log') or '')[-240:]!r}")


def evaluate_gradle_dependencies(report, project, release):
    step = by_label(report)["diagram"]
    nodes = step.get("nodes") or []
    edges = step.get("edges") or []
    replaced = [node for node in nodes if node.startswith("replacedLibrary|")]
    asked = [edge for edge in edges if "|replaced|asked " in edge]
    check("the Gradle dependency diagram draws the resolved libraries",
          step.get("shown") is True and step.get("state") == "ready" and any("slf4j-api" in node for node in nodes),
          f"state {step.get('state')!r} shown {step.get('shown')!r} nodes {nodes!r} notice {step.get('notice')!r}")
    check("a replaced library keeps the version that was asked for",
          len(replaced) > 0 and len(asked) > 0 and any("1.7.36" in edge for edge in asked),
          f"replaced {replaced!r} asked {asked!r}")


def evaluate_gradle_modules(report, project, release):
    step = by_label(report)["inspected"]
    modules = step.get("modules") or []
    tasks = step.get("tasks") or []
    edges = step.get("edges") or []
    check("Gradle sync imports app and lib",
          str(step.get("sync") or "").startswith("synced:") and ":app" in modules and ":lib" in modules,
          f"sync {step.get('sync')!r} modules {modules!r}")
    check("the task list names a task in app and in lib",
          any(task.startswith(":app:") for task in tasks) and any(task.startswith(":lib:") for task in tasks),
          f"tasks {tasks!r} count {step.get('taskCount')!r}")
    check("the module graph links app to lib",
          ":app → :lib" in edges,
          f"edges {edges!r} nodes {step.get('nodes')!r}")
    check("running :app:probeSlow prints both markers and exits 0",
          step.get("exitedZero") is True,
          f"log {(step.get('streamLog') or '')[-300:]!r}")
    check("the task output arrives while Gradle is still running",
          step.get("streamAFirst") is True and step.get("streamAWhileRunning") is True
          and step.get("exitedZero") is True,
          f"first {step.get('streamAFirst')!r} a {step.get('streamAWhileRunning')!r} "
          f"b {step.get('streamBWhileRunning')!r} log {(step.get('streamLog') or '')[-300:]!r}")
    check("cancelling the running task stops it before the second marker",
          step.get("cancelSawA") is True and step.get("cancelNote") is True and step.get("cancelSawB") is False,
          f"sawA {step.get('cancelSawA')!r} note {step.get('cancelNote')!r} sawB {step.get('cancelSawB')!r} "
          f"log {(step.get('cancelLog') or '')[-300:]!r}")


def evaluate_run_config_maven(report, project, release):
    step = by_label(report)["packaged"]
    check("a saved Maven configuration runs package",
          step.get("ok") is True and "BUILD SUCCESS" in (step.get("log") or ""),
          f"log {(step.get('log') or '')[-400:]!r}")


def steps_run_config(project):
    """Save a Java file run configuration as a project file and run it with arguments."""
    root = f"{project}/run-config"
    os.makedirs(root)
    with open(f"{root}/ProbeMain.java", "w") as file:
        file.write("public class ProbeMain {\n"
                    "    public static void main(String[] args) {\n"
                    "        System.out.println(\"args:\" + String.join(\" \", args));\n"
                    "    }\n"
                    "}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "runConfig", "action": "save", "path": f"{root}/ProbeMain.java", "text": "one two", "seconds": 90, "label": "ran"},
    ]


def evaluate_run_config(report, project, release):
    step = by_label(report)["ran"]
    kinds = step.get("kinds") or []
    check("a saved Java file configuration runs with its arguments",
          step.get("ok") is True and "args:one two" in (step.get("log") or "")
          and set(kinds) >= {"application", "javaFile", "gradle", "junit", "maven"},
          f"kinds {kinds} status {step.get('status')!r} command {step.get('command')!r} "
          f"files {step.get('files')} log {(step.get('log') or '')!r}")


def steps_terminal_unicode(project):
    """Print CJK, a combining character, and an emoji, then copy and paste that line."""
    return [{"op": "terminal", "action": "unicode", "seconds": 12, "label": "unicode"}]


def evaluate_terminal_unicode(report, project, release):
    step = by_label(report)["unicode"]
    check("CJK, a combining character, and an emoji keep their columns, and copy/paste returns them",
          step.get("ok") is True and step.get("pasted") is True
          and step.get("copied") in ("あe\u0301😀Z", "あé😀Z")
          and "あ/wide" in (step.get("layout") or "") and "spacer" in (step.get("layout") or "")
          and "😀/wide" in (step.get("layout") or ""),
          f"layout {step.get('layout')!r} copied {step.get('copied')!r} pasted {step.get('pasted')} "
          f"text {(step.get('text') or '')!r}")


def steps_terminal_colors(project):
    """Print 16-color, 256-color, and truecolor samples and read the painted cells."""
    return [{"op": "terminal", "action": "colors", "seconds": 12, "label": "colors"}]


def evaluate_terminal_colors(report, project, release):
    step = by_label(report)["colors"]
    check("the terminal paints 16-color red, 256-color red, and a truecolor sample",
          step.get("ok") is True and step.get("red") == "R:204,102,102"
          and step.get("cube") == "C:255,0,0" and step.get("truecolor") == "T:10,20,30",
          f"red {step.get('red')!r} cube {step.get('cube')!r} true {step.get('truecolor')!r} "
          f"text {(step.get('text') or '')!r}")


def steps_terminal_sessions(project):
    """Open two terminal tabs, give each shell its own variable, switch, and close one."""
    return [{"op": "terminal", "action": "sessions", "seconds": 12, "label": "sessions"}]


def evaluate_terminal_sessions(report, project, release):
    step = by_label(report)["sessions"]
    check("two shells keep their own variables, and closing one leaves the other running",
          step.get("ok") is True and step.get("tabs") == 1 and step.get("secondGone") is True
          and "UMBRA_BACK:one" in (step.get("firstText") or "")
          and "UMBRA_SWITCH:two" in (step.get("secondText") or "")
          and "UMBRA_LEFT:one" in (step.get("firstText") or ""),
          f"tabs {step.get('tabs')} gone {step.get('secondGone')} state {step.get('secondState')!r} "
          f"pids {step.get('firstPid')} {step.get('secondPid')} "
          f"first {(step.get('firstText') or '')!r} second {(step.get('secondText') or '')!r}")


def steps_terminal_pty(project):
    """Open the integrated terminal, read its tty and size, resize the pane, and read the size again."""
    return [{"op": "terminal", "action": "pty", "seconds": 12, "label": "pty"}]


def evaluate_terminal_pty(report, project, release):
    step = by_label(report)["pty"]
    before = step.get("sizeBefore") or ""
    after = step.get("sizeAfter") or ""
    device = step.get("device") or ""
    check("the shell reports a tty and a new size after the pane is resized",
          step.get("ok") is True and device.startswith("/dev/") and before and after and before != after
          and after == f"{step.get('rowsAfter')} {step.get('colsAfter')}",
          f"device {device!r} before {before!r} after {after!r} "
          f"grid {step.get('rowsBefore')}x{step.get('colsBefore')} -> {step.get('rowsAfter')}x{step.get('colsAfter')} "
          f"text {(step.get('text') or '')!r}")


def evaluate_swift_toolchain(report, project, release):
    steps = by_label(report)
    selected = steps["selected"]
    resolved = selected.get("resolved") or ""
    check("the selected executable is the one SwiftPM resolves",
          selected.get("ok") is True and resolved.endswith("/bin/swift") and resolved != "/usr/bin/swift",
          f"resolved {resolved!r}")
    log_path = f"{project}/swift-toolchain/swift.log"
    try:
        log = open(log_path).read()
    except OSError:
        log = steps["sync"].get("log") or ""
    built = steps["build"]
    check("sync and build both run the selected swift",
          steps["sync"].get("ok") is True and "dump-package" in log and resolved in log
          and built.get("ok") is True and built.get("status") == 0
          and f"{resolved} build" in log,
          f"status {built.get('status')} log {log!r} output {(built.get('output') or '')[-200:]!r}")


def steps_completion_context(project):
    """Statement completion and member completion in Java, Swift, and TypeScript, then a Java import."""
    root = f"{project}/completion-context"
    os.makedirs(f"{root}/demo")
    os.makedirs(f"{root}/app")
    files = {
        f"{root}/Context.java": (
            "class Context {\n    int radius;\n    void run(Context box) {\n        int alpha = 1;\n        a\n        box\n    }\n}\n"
        ),
        f"{root}/Context.swift": (
            "struct Context {\n    var radius: Int\n    func run(box: Context) {\n        let alpha = 1\n        a\n        box\n    }\n}\n"
        ),
        f"{root}/Context.ts": (
            "class Context {\n    radius = 1\n    run(box: Context) {\n        const alpha = 1\n        a\n        box\n    }\n}\n"
        ),
        f"{root}/demo/Widget.java": "package demo;\npublic class Widget {\n    public int radius;\n}\n",
        f"{root}/app/Use.java": "package app;\nclass Use {\n    Widget\n}\n",
    }
    for path, text in files.items():
        with open(path, "w") as file:
            file.write(text)
    steps = [{"op": "openFolder", "path": root, "action": "disableAutosave"},
             {"op": "waitIndexed", "name": "demo.Widget", "seconds": 40, "label": "wait-widget"}]
    for extension in ("java", "swift", "ts"):
        steps.extend([
            {"op": "open", "path": f"{root}/Context.{extension}"},
            {"op": "completion", "after": "        a", "text": "l", "expect": ["alpha"], "seconds": 4, "label": f"{extension}-statement"},
            {"op": "completion", "after": "        box", "text": ".", "expect": ["radius"], "seconds": 4, "label": f"{extension}-member"},
        ])
    steps.extend([
        {"op": "open", "path": f"{root}/app/Use.java"},
        {"op": "completion", "action": "accept", "name": "Widget", "after": "    Widget", "text": "", "seconds": 4, "label": "accept-widget"},
        {"op": "bufferText", "label": "imported"},
    ])
    return steps


def evaluate_completion_context(report, project, release):
    steps = by_label(report)
    check("the class to import is indexed", steps["wait-widget"].get("classResolved") is True)
    for extension in ("java", "swift", "ts"):
        statement, member = steps[f"{extension}-statement"], steps[f"{extension}-member"]
        statement_items, member_items = statement.get("items", []), member.get("items", [])
        passed = (statement.get("ok") and statement.get("expectedPresent") and "alpha" in statement_items
                  and member.get("ok") and member.get("expectedPresent") and "radius" in member_items
                  and "alpha" not in member_items)
        detail = f"statement {statement_items[:8]} member {member_items[:8]}"
        title = {"java": "Java", "swift": "Swift", "ts": "TypeScript"}[extension]
        check(f"{title} statement completion offers the local and member completion offers the field", passed, detail)
    imported = steps["imported"]["text"]
    accepted = steps["accept-widget"]
    check("accepting an unimported class adds its import",
          accepted.get("ok") and str(accepted.get("accepted", "")).startswith("Widget") and "import demo.Widget;" in imported,
          f"accepted {accepted.get('accepted')!r} items {accepted.get('items', [])[:8]} text {imported!r}")


def steps_extract(project):
    root = f"{project}/extract"
    os.makedirs(root)
    java = f"{root}/Extract.java"
    swift = f"{root}/Extract.swift"
    with open(java, "w") as file:
        file.write("class Extract {\n    void values() {\n        int a = 1, b = 2;\n        int x = a + b;\n    }\n"
                    "    void call() {\n        int a = 1, b = 2;\n        int y = a + b;\n    }\n}\n")
    with open(swift, "w") as file:
        file.write("func scale(a: Int) {\n    print(a * 2)\n}\nfunc greet() {\n    print(\"hello\")\n}\n")
    return [
        {"op": "openFolder", "path": root, "action": "disableAutosave"},
        {"op": "open", "path": java},
        {"op": "refactor", "action": "extractVariable", "name": "total", "after": "int x = ", "count": 5, "label": "java-variable"},
        {"op": "bufferText", "label": "java-variable-text"},
        {"op": "refactor", "action": "extractMethod", "name": "sum", "after": "int y = ", "count": 5, "label": "java-method"},
        {"op": "bufferText", "label": "java-method-text"},
        {"op": "open", "path": swift},
        {"op": "refactor", "action": "extractVariable", "name": "twice", "after": "print(", "count": 5, "label": "swift-variable"},
        {"op": "bufferText", "label": "swift-variable-text"},
        {"op": "refactor", "action": "extractMethod", "name": "greeting", "before": "\"hello\"", "count": 7, "label": "swift-method"},
        {"op": "bufferText", "label": "swift-method-text"},
    ]


def evaluate_extract(report, project, release):
    steps = by_label(report)
    java_variable = steps["java-variable-text"]["text"]
    java_method = steps["java-method-text"]["text"]
    swift_variable = steps["swift-variable-text"]["text"]
    swift_method = steps["swift-method-text"]["text"]
    check("Java extract variable rewrites the selection through the editor action",
          steps["java-variable"].get("ok") and "        final int total = a + b;\n        int x = total;" in java_variable,
          f"prompt={steps['java-variable'].get('promptAnswered')} failure={steps['java-variable'].get('failure')!r} {java_variable!r}")
    check("Java extract method rewrites the selection through the editor action",
          steps["java-method"].get("ok") and "int sum(" in java_method and "int y = sum(a, b);" in java_method,
          f"prompt={steps['java-method'].get('promptAnswered')} failure={steps['java-method'].get('failure')!r} {java_method!r}")
    check("Swift extract variable rewrites the selection through the editor action",
          steps["swift-variable"].get("ok") and "let twice = a * 2" in swift_variable and "print(twice)" in swift_variable,
          f"prompt={steps['swift-variable'].get('promptAnswered')} failure={steps['swift-variable'].get('failure')!r} {swift_variable!r}")
    check("Swift extract method rewrites the selection through the editor action",
          steps["swift-method"].get("ok") and "func greeting()" in swift_method and "print(greeting())" in swift_method,
          f"prompt={steps['swift-method'].get('promptAnswered')} failure={steps['swift-method'].get('failure')!r} {swift_method!r}")


# --- polish-gallery: photographs of every surface, for docs/polish ---

GALLERY_SIZES = [("min", 960, 672), ("1280", 1280, 800), ("1440", 1440, 900), ("1728", 1728, 1117), ("2560", 2560, 1343)]
GALLERY_THEMES = [("dark", "umbra", "armada-dark"), ("light", "umbra-light", "hextech-light")]
GALLERY_SETTINGS = ["general", "editor", "inlay-hints", "saving", "appearance", "markdown", "terminal", "docker",
                    "project", "github", "privacy", "agent", "java", "hex"]


def make_gallery_project(root):
    """A small generated project with one of every kind of file and a repository with every kind of change."""
    src = os.path.join(root, "src/main/java/com/example/orders")
    os.makedirs(src)
    os.makedirs(os.path.join(root, "docs"))
    os.makedirs(os.path.join(root, "data"))

    def put(name, text):
        with open(os.path.join(root, name), "w", encoding="utf-8") as handle:
            handle.write(text)

    methods = "\n".join(f"""
    /** Total of the open orders for customer {n}, in cents. */
    public long openTotal{n}(List<Order> orders) {{
        long total = 0;
        for (Order order : orders) {{
            if (order.isOpen() && order.customerId() == {n}) {{
                total += order.amount(); // refunds are negative
            }}
        }}
        return total;
    }}""" for n in range(1, 41))
    put("src/main/java/com/example/orders/OrderService.java",
        "package com.example.orders;\n\nimport java.util.List;\nimport java.util.Map;\n\npublic final class OrderService {\n"
        "    private final Map<Long, Order> byId;\n\n    public OrderService(Map<Long, Order> byId) {\n        this.byId = byId;\n    }\n"
        + methods + "\n}\n")
    put("src/main/java/com/example/orders/Order.java",
        "package com.example.orders;\n\npublic record Order(long id, long customerId, long amount, boolean isOpen) {\n}\n")
    put("src/main/java/com/example/orders/Main.java",
        "package com.example.orders;\n\nimport java.util.Map;\n\npublic final class Main {\n    public static void main(String[] args) {\n"
        "        var service = new OrderService(Map.of());\n        System.out.println(service);\n    }\n}\n")
    put("src/main/java/com/example/orders/Broken.java",
        "package com.example.orders;\n\nfinal class Broken {\n    int value() {\n        return missing\n    }\n}\n")
    put("README.md", "# Orders\n\nA sample service.\n\n## Run\n\n```bash\njava Main.java\n```\n\n| Name | Type |\n| --- | --- |\n"
                     "| id | long |\n| amount | long |\n\n- [x] Totals\n- [ ] Refunds\n\n> Amounts are in cents.\n")
    put("data/orders.csv", "id,customer,amount,open\n" + "".join(f"{n},Customer {n % 7},{n * 125},{n % 2 == 0}\n" for n in range(1, 200)))
    put("data/config.json", json.dumps({"service": {"name": "orders", "retries": 3, "regions": ["eu", "us"]}}, indent=2) + "\n")
    put("requests.http", "### List orders\nGET http://localhost:9/orders?open=true\nAccept: application/json\n\n### Create\n"
                         "POST http://localhost:9/orders\nContent-Type: application/json\n\n{\"amount\": 125}\n")
    put("docs/a-rather-long-file-name-that-does-not-fit-in-a-narrow-sidebar.md", "# Long name\n")
    put("notes.txt", "one\ntwo\n")
    put("old-notes.txt", "to be removed\n")
    with open(os.path.join(root, "data/sample.bin"), "wb") as handle:
        handle.write(bytes(range(256)) * 16)
    git_run(["init", "-q", "-b", "main"], root)
    for args in (["config", "user.name", "Sample"], ["config", "user.email", "sample@example.com"], ["config", "commit.gpgsign", "false"]):
        git_run(args, root)
    git_run(["add", "-A"], root)
    git_run(["commit", "-q", "-m", "Add the orders service"], root)
    for n in range(1, 13):
        with open(os.path.join(root, "notes.txt"), "a", encoding="utf-8") as handle:
            handle.write(f"line {n}\n")
        git_run(["commit", "-q", "-am", f"Extend the notes, part {n}, with a subject long enough to be cut off in the list"], root)
    # Staged, unstaged, deleted, renamed and untracked, all at once.
    with open(os.path.join(root, "README.md"), "a", encoding="utf-8") as handle:
        handle.write("\nStaged paragraph.\n")
    git_run(["mv", "data/config.json", "data/settings.json"], root)
    git_run(["add", "README.md"], root)
    path = os.path.join(src, "OrderService.java")
    text = open(path, encoding="utf-8").read().replace("refunds are negative", "refunds are below zero", 3)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)
    os.remove(os.path.join(root, "old-notes.txt"))
    put("untracked.txt", "new\n")


def steps_polish_gallery(project):
    root = f"{project}/gallery"
    make_gallery_project(root)
    java = f"{root}/src/main/java/com/example/orders"
    service = f"{java}/OrderService.java"
    steps = []

    def shot(name, action=None):
        step = {"op": "screenshot", "name": name, "label": f"shot-{name}"}
        if action:
            step["action"] = action
        steps.append(step)

    def surface(name, **extra):
        steps.append(dict({"op": "surface", "name": name, "label": f"surface-{name}-{len(steps)}"}, **extra))

    def size(width, height):
        steps.append({"op": "windowSize", "width": width, "height": height, "label": f"size-{width}x{height}-{len(steps)}"})

    size(1440, 900)
    steps.append({"op": "wait", "seconds": 1.0, "label": "launch-settle"})
    for theme, scheme, editor in GALLERY_THEMES:
        steps.append({"op": "uiTheme", "name": scheme, "text": editor, "label": f"theme-welcome-{theme}"})
        shot(f"{theme}-welcome")
    steps.append({"op": "uiTheme", "name": "umbra", "text": "armada-dark", "label": "theme-start"})
    steps += [{"op": "openFolder", "path": root, "label": "open-folder"}, {"op": "wait", "seconds": 1.0, "label": "folder-settle"}]
    shot("dark-empty-editor")
    steps += [{"op": "open", "path": f"{java}/Order.java", "label": "open-order"},
              {"op": "open", "path": f"{java}/Broken.java", "label": "open-broken"},
              {"op": "open", "path": service, "label": "open-service"},
              {"op": "waitIndexed", "name": "com.example.orders.Order", "seconds": 60, "label": "indexed"},
              {"op": "wait", "seconds": 1.5, "label": "service-settle"}]
    for theme, scheme, editor in GALLERY_THEMES:
        steps.append({"op": "uiTheme", "name": scheme, "text": editor, "label": f"theme-{theme}"})
        surface("sidebar:explorer")
        surface("bottomHidden")
        for label, width, height in GALLERY_SIZES:
            size(width, height)
            shot(f"{theme}-workspace-{label}")
        size(1440, 900)
        for tab in ("structure", "changes", "github", "breakpoints", "bookmarks", "history", "database"):
            surface(f"sidebar:{tab}")
            shot(f"{theme}-sidebar-{tab}")
        surface("sidebar:explorer")
        for tab in ("terminal", "docker", "problems", "usages", "testResults", "debug", "run", "http", "coverage", "sourceControl"):
            surface(f"bottom:{tab}", seconds=1.0)
            shot(f"{theme}-bottom-{tab}")
        # The narrowest window with everything open is where layouts break.
        size(960, 672)
        surface("agentPanel:shown", seconds=1.0)
        shot(f"{theme}-min-everything")
        surface("agentPanel:hidden")
        size(1440, 900)
        surface("bottomHidden")
        for name, query in (("findAction", "git"), ("goToFile", "ord"), ("searchEverywhere", "order"), ("recentFiles", None),
                            ("structure", None), ("findAction", "zzzz")):
            surface(f"palette:{name}", **({"text": query} if query else {}), seconds=1.0)
            shot(f"{theme}-palette-{name}" + ("-empty" if query == "zzzz" else ""))
            surface("paletteHidden", seconds=0.3)
        surface("find")
        shot(f"{theme}-find")
        surface("replace")
        shot(f"{theme}-replace")
        surface("findHidden")
        steps.append({"op": "findInFiles", "text": "order", "seconds": 8, "label": f"fif-{theme}"})
        steps.append({"op": "wait", "seconds": 0.6, "label": f"fif-settle-{theme}"})
        shot(f"{theme}-find-in-files")
        surface("findInFilesHidden", seconds=0.3)
        surface("agentPanel:shown", seconds=1.0)
        shot(f"{theme}-agent-panel")
        surface("agentPanel:hidden")
        surface("notifications")
        shot(f"{theme}-notifications")
        surface("notifications:hidden", seconds=0.5)
        for mode in ("aiChat", "aiCode", "git", "terminal"):
            surface(f"mode:{mode}", seconds=1.5)
            shot(f"{theme}-mode-{mode}")
        surface("mode:editor", seconds=1.0)
        for name, path in (("markdown", "README.md"), ("csv", "data/orders.csv"), ("json", "data/settings.json"),
                           ("http", "requests.http"), ("hex", "data/sample.bin")):
            steps.append({"op": "open", "path": f"{root}/{path}", "label": f"open-{name}-{theme}"})
            steps.append({"op": "wait", "seconds": 0.8, "label": f"settle-{name}-{theme}"})
            shot(f"{theme}-file-{name}")
        steps.append({"op": "open", "path": service, "label": f"back-to-service-{theme}"})
        surface("newProject", seconds=1.0)
        shot(f"{theme}-new-project")
        surface("closeSheet", seconds=0.6)
        for page in GALLERY_SETTINGS:
            surface(f"settings:{page}", seconds=0.6)
            shot(f"{theme}-settings-{page}", action="settings")
    # Last, because it changes which themes are in use.
    surface("matchSystem:on")
    surface("settings:appearance", seconds=0.8)
    shot("match-system-settings", action="settings")
    shot("match-system-window")
    steps.append({"op": "stallMark", "label": "stalls"})
    return steps


def evaluate_polish_gallery(report, project, release):
    steps = by_label(report)
    for label, step in steps.items():
        if step.get("op") in ("screenshot", "windowSize", "uiTheme"):
            check(f"gallery: {label}", step.get("ok") is True, step.get("error", ""))
        elif step.get("op") == "surface" and not step.get("ok"):
            info(f"gallery: {label} not shown: {step.get('error', '')}")


def steps_polish_soak(project):
    """A long session in short: forty tabs opened and closed three times, eight project switches, a flooded terminal."""
    root = f"{project}/gallery"
    make_gallery_project(root)
    other = f"{project}/other"
    os.makedirs(other)
    for n in range(40):
        with open(os.path.join(root, f"Generated{n}.java"), "w", encoding="utf-8") as handle:
            handle.write(f"class Generated{n} {{\n" + "\n".join(f"    int value{m}() {{ return {m}; }}" for m in range(2000)) + "\n}\n")
    with open(os.path.join(other, "readme.txt"), "w", encoding="utf-8") as handle:
        handle.write("another project\n")
    steps = [{"op": "openFolder", "path": root, "label": "openFolder"},
             {"op": "footprint", "label": "memory-start", "seconds": 8}]
    for turn in range(1, 4):
        for n in range(40):
            steps.append({"op": "open", "path": f"{root}/Generated{n}.java", "label": f"open-{turn}-{n}"})
        steps.append({"op": "footprint", "label": f"memory-open-{turn}", "seconds": 3})
        for n in range(40):
            steps.append({"op": "closeTab", "label": f"close-{turn}-{n}"})
        steps.append({"op": "footprint", "label": f"memory-closed-{turn}", "seconds": 90 if turn == 3 else 6})  # the last one waits for the work closing leaves behind
    for turn in range(1, 9):
        steps.append({"op": "openFolder", "action": "replace", "path": other if turn % 2 else root, "label": f"switch-{turn}"})
        steps.append({"op": "footprint", "label": f"memory-switch-{turn}", "seconds": 3})
    for turn in range(1, 4):
        steps.append({"op": "flood", "text": "2000000", "seconds": 180, "label": f"flood-{turn}"})
        steps.append({"op": "footprint", "label": f"memory-flood-{turn}", "seconds": 3})
    steps.append({"op": "stallMark", "label": "stalls"})
    return steps


def evaluate_polish_soak(report, project, release):
    for label, step in by_label(report).items():
        if step.get("op") == "footprint":
            info(f"soak: {label}: {step.get('megabytes', -1):.0f} MB, {step.get('tabs')} tab(s), {step.get('windows')} window(s)")
        elif step.get("op") == "flood":
            check(f"soak: {label}", step.get("ok") is True, step.get("error", f"{step.get('seconds', 0):.1f} s"))
        elif not step.get("ok"):
            check(f"soak: {label}", False, step.get("error", ""))


def serve_screenshots(root, folder):
    """Photographs each window the app asks for, by window number: nothing else on the display is captured."""
    shots = os.path.join(root, "shots")
    if not os.path.isdir(shots):
        return
    for entry in sorted(os.listdir(shots)):
        if not entry.endswith(".request"):
            continue
        name = entry[:-len(".request")]
        request = os.path.join(shots, entry)
        number = open(request, encoding="utf-8").read().strip()
        os.remove(request)
        if not number.isdigit() or not re.fullmatch(r"[A-Za-z0-9_-]+", name):
            continue
        target = os.path.join(folder, name + ".png")
        result = subprocess.run(["/usr/sbin/screencapture", "-x", "-o", f"-l{number}", target], capture_output=True, text=True)
        if result.returncode == 0 and os.path.exists(target):
            open(os.path.join(shots, name + ".done"), "w").close()
        else:
            log(f"screencapture failed for {name}: {result.stderr.strip()}")


SCENARIOS = [("main", steps_main, evaluate_main), ("background-tab", steps_background_tab, evaluate_background_tab),
             ("project-replace", steps_project_replace, evaluate_project_replace),
             ("palette", steps_palette, evaluate_palette),
             ("search-everywhere", steps_search_everywhere, evaluate_search_everywhere),
             ("editor-highlighting", steps_editor_highlighting, evaluate_editor_highlighting),
             ("java-navigation", steps_java_navigation, evaluate_java_navigation),
             ("editor-appearance", steps_editor_appearance, evaluate_editor_appearance),
             ("extract", steps_extract, evaluate_extract),
             ("pull-up", steps_pull_up, evaluate_pull_up),
             ("completion-context", steps_completion_context, evaluate_completion_context),
             ("completion-chain", steps_completion_chain, evaluate_completion_chain),
             ("keybinding", steps_keybinding, evaluate_keybinding),
             ("menu-keybinding", steps_menu_keybinding, evaluate_menu_keybinding),
             ("symbols", steps_symbols, evaluate_symbols),
             ("unsaved-definition", steps_unsaved_definition, evaluate_unsaved_definition),
             ("rename-languages", steps_rename_languages, evaluate_rename_languages),
             ("index-follow", steps_index_follow, evaluate_index_follow),
             ("index-rename", steps_index_rename, evaluate_index_rename),
             ("swift-quick-fix", steps_swift_quick_fix, evaluate_swift_quick_fix),
             ("typescript-diagnostics", steps_typescript_diagnostics, evaluate_typescript_diagnostics),
             ("explorer-link", steps_explorer_link, evaluate_explorer_link),
             ("excluded-folder", steps_excluded_folder, evaluate_excluded_folder),
             ("swift-build-error", steps_swift_build_error, evaluate_swift_build_error),
             ("swift-package", steps_swift_package, evaluate_swift_package),
             ("swift-manifest", steps_swift_manifest, evaluate_swift_manifest),
             ("swift-modules", steps_swift_modules, evaluate_swift_modules),
             ("swift-stream", steps_swift_stream, evaluate_swift_stream),
             ("swift-cancel", steps_swift_cancel, evaluate_swift_cancel),
             ("cancel-chain", steps_cancel_chain, evaluate_cancel_chain),
             ("swift-diagram", steps_swift_diagram, evaluate_swift_diagram),
             ("swift-conflict", steps_swift_conflict, evaluate_swift_conflict),
             ("swift-launch", steps_swift_launch, evaluate_swift_launch),
             ("swift-toolchain", steps_swift_toolchain, evaluate_swift_toolchain),
             ("terminal-pty", steps_terminal_pty, evaluate_terminal_pty),
             ("terminal-sessions", steps_terminal_sessions, evaluate_terminal_sessions),
             ("terminal-colors", steps_terminal_colors, evaluate_terminal_colors),
             ("terminal-unicode", steps_terminal_unicode, evaluate_terminal_unicode),
             ("run-config", steps_run_config, evaluate_run_config),
             ("run-config-gradle", steps_run_config_gradle, evaluate_run_config_gradle),
             ("run-config-maven", steps_run_config_maven, evaluate_run_config_maven),
             ("gradle-modules", steps_gradle_modules, evaluate_gradle_modules),
             ("gradle-run-config", steps_gradle_run_config, evaluate_gradle_run_config),
             ("gradle-toolchain", steps_gradle_toolchain, evaluate_gradle_toolchain),
             ("gradle-dependencies", steps_gradle_dependencies, evaluate_gradle_dependencies),
             ("maven-reactor", steps_maven_reactor, evaluate_maven_reactor),
             ("maven-error", steps_maven_error, evaluate_maven_error),
             ("maven-toolchain", steps_maven_toolchain, evaluate_maven_toolchain),
             ("jdk-lambda", steps_jdk_lambda, evaluate_jdk_lambda),
             ("rename-modules", steps_rename_modules, evaluate_rename_modules),
             ("test-discovery", steps_test_discovery, evaluate_test_discovery),
             ("test-one", steps_test_one, evaluate_test_one),
             ("test-suite", steps_test_suite, evaluate_test_suite),
             ("java-suite", steps_java_suite, evaluate_java_suite),
             ("test-failure", steps_test_failure, evaluate_test_failure),
             ("java-failure", steps_java_failure, evaluate_java_failure),
             ("xcode-failure", steps_xcode_failure, evaluate_xcode_failure),
             ("git-workflow", steps_git_workflow, evaluate_git_workflow),
             ("git-diff", steps_git_diff, evaluate_git_diff),
             ("nav-access", steps_nav_access, evaluate_nav_access),
             ("swift-debug", steps_swift_debug, evaluate_swift_debug),
             ("java-test-debug", steps_java_test_debug, evaluate_java_test_debug),
             ("js-debug", steps_js_debug, evaluate_js_debug),
             ("lsp-swift", steps_lsp_swift, evaluate_lsp_swift),
             ("python-completion", steps_python_completion, evaluate_python_completion),
             ("inline-completion", steps_inline_completion, evaluate_inline_completion),
             ("inline-fim", steps_inline_fim, evaluate_inline_fim),
             ("agent-chat", steps_agent_chat, evaluate_agent_chat),
             ("agent-context", steps_agent_context, evaluate_agent_context),
             ("agent-approval", steps_agent_approval, evaluate_agent_approval),
             ("maven-test-debug", steps_maven_test_debug, evaluate_maven_test_debug),
             ("swift-test-debug", steps_swift_test_debug, evaluate_swift_test_debug),
             ("swift-live", steps_swift_live, evaluate_swift_live),
             ("xcode-live", steps_xcode_live, evaluate_xcode_live),
             ("editor-panels", steps_editor_panels, evaluate_editor_panels),
             ("editor-basics", steps_editor_basics, evaluate_editor_basics),
             ("first-open", steps_first_open, evaluate_first_open), ("no-folder", steps_no_folder, evaluate_first_open),
             ("monitor-check", steps_monitor_check, evaluate_monitor_check),
             ("gutter-run", steps_gutter_run, evaluate_gutter_run),
             ("gutter-run-plain", steps_gutter_run_plain, evaluate_gutter_run_plain), ("problems", steps_problems, evaluate_problems),
             ("build-errors", steps_build_errors, evaluate_build_errors),
             ("debug-session", steps_debug_session, evaluate_debug_session),
             ("debug-single-file", steps_debug_single_file, evaluate_debug_single_file),
             ("quick-fixes", steps_quick_fixes, evaluate_quick_fixes),
             ("quick-fixes-gradle", steps_quick_fixes_gradle, evaluate_quick_fixes),
             ("quick-fixes-more", steps_quick_fixes_more, evaluate_quick_fixes_more),
             ("quick-fixes-more-gradle", steps_quick_fixes_more_gradle, evaluate_quick_fixes_more),
             ("quick-fixes-rest", steps_quick_fixes_rest, evaluate_quick_fixes_rest),
             ("quick-fixes-rest-gradle", steps_quick_fixes_rest_gradle, evaluate_quick_fixes_rest),
             ("error-latency-gradle", steps_error_latency_gradle, evaluate_error_latency),
             ("error-latency", steps_error_latency, evaluate_error_latency)]
# Only on request (`--scenario real-project --fixture <gradle project>`): they need a project and a network.
OPT_IN = [("real-project", steps_real_project, evaluate_real_project), ("real-project-errors", steps_real_project_errors, evaluate_real_project_errors), ("cold-launch", steps_cold_launch, evaluate_cold_launch),
          ("polish-gallery", steps_polish_gallery, evaluate_polish_gallery),
          ("polish-soak", steps_polish_soak, evaluate_polish_soak)]


def run_scenario(scenario, steps_fn, evaluate_fn, args, bin_dir, mode):
    """One launch: a fresh disposable root, a fresh copy of the fixture, a binary copy with its own defaults domain."""
    binary = os.path.join(bin_dir, "Umbra")
    name = f"UmbraAuditProbe-{uuid.uuid4().hex[:12]}"
    probe_binary = os.path.join(bin_dir, name)
    shutil.copy2(binary, probe_binary)
    root = os.path.realpath(tempfile.mkdtemp(prefix="umbra-audit-probe."))
    project = os.path.join(root, "project")
    shutil.copytree(args.fixture, project, ignore=shutil.ignore_patterns(".gradle", "build", ".git"))
    for folder in ("home", "tmp", "session"):
        os.makedirs(os.path.join(root, folder))
    if scenario in ("inline-completion", "inline-fim", "agent-chat", "agent-context", "agent-approval"):
        link_installed_models(root)
    report_path = os.path.join(root, "report.json")
    script_path = os.path.join(root, "script.json")
    json.dump({"report": report_path, "steps": steps_fn(project), "captureSyncStacks": args.capture_sync_stacks}, open(script_path, "w"))
    log(f"--- scenario {scenario}: {mode} binary {sha(binary)[:16]}, root {root}")

    environment = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": os.path.join(root, "home"),
        "CFFIXED_USER_HOME": os.path.join(root, "home"), "TMPDIR": os.path.join(root, "tmp") + "/",
        "USER": os.environ.get("USER", ""), "LOGNAME": os.environ.get("LOGNAME", ""),
        "UMBRA_AUDIT_PROBE_ROOT": root, "UMBRA_AUDIT_PROBE_SCRIPT": script_path,
        "GRADLE_USER_HOME": os.path.join(root, "home", ".gradle"),
    }
    if os.environ.get("JAVA_HOME"):
        environment["JAVA_HOME"] = os.environ["JAVA_HOME"]
    if os.environ.get("UMBRA_JS_DEBUG_PATH"):
        environment["UMBRA_JS_DEBUG_PATH"] = os.environ["UMBRA_JS_DEBUG_PATH"]
    if SCENARIO_PATH.get(scenario):
        # Only this scenario sees a Gradle: the others run with no build tool on PATH.
        environment["PATH"] = SCENARIO_PATH[scenario] + ":" + environment["PATH"]
    stdout = open(os.path.join(args.out, f"probe-app-stdout-{scenario}.log"), "w")
    process = subprocess.Popen([probe_binary, "--session-dir", os.path.join(root, "session")],
                               env=environment, stdout=stdout, stderr=subprocess.STDOUT)
    sampler = None
    if args.sample_at:
        # Start /usr/bin/sample when the script reaches the named step, so a stall just after it is in the file.
        label, seconds = args.sample_at[0], args.sample_at[1]
        waited = time.time() + 120
        while time.time() < waited and process.poll() is None:
            try:
                if json.load(open(os.path.join(root, "report.json.progress"))).get("running") == label:
                    break
            except (OSError, ValueError):
                pass
            time.sleep(0.05)
        sampler = subprocess.Popen(["/usr/bin/sample", str(process.pid), seconds, "1", "-mayDie",
                                    "-file", os.path.join(args.out, f"probe-sample-{scenario}-{mode}.txt")],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        args.sample = int(seconds)
    elif args.sample:
        sampler = subprocess.Popen(["/usr/bin/sample", str(process.pid), str(args.sample), "1", "-mayDie",
                                    "-file", os.path.join(args.out, f"probe-sample-{scenario}-{mode}.txt")],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        deadline = time.time() + args.timeout
        while time.time() < deadline and not os.path.exists(report_path):
            if process.poll() is not None:
                log(f"app exited early with status {process.returncode}")
                break
            if scenario == "polish-gallery":
                serve_screenshots(root, args.out)
                time.sleep(0.05)
            else:
                time.sleep(0.25)
        if not os.path.exists(report_path):
            where = ""
            try:
                progress = json.load(open(report_path + '.progress'))
                where = f"; stuck in step {progress.get('running')!r} after {progress.get('done')}"
                shutil.copy(report_path + '.progress', os.path.join(args.out, f"probe-progress-{scenario}-{mode}.json"))
            except (OSError, ValueError):
                pass
            if process.poll() is None:
                # What the main thread is doing, for a hang.
                subprocess.run(["/usr/bin/sample", str(process.pid), "3", "1", "-mayDie", "-file",
                                os.path.join(args.out, f"probe-hang-{scenario}-{mode}.txt")],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            check(f"{scenario}: probe wrote its report", False, f"no report after {args.timeout} s{where}")
        else:
            report = json.load(open(report_path))
            shutil.copy(report_path, os.path.join(args.out, f"probe-report-{scenario}-{mode}.json"))
            evaluate_fn(report, project, args.release)
    finally:
        if sampler is not None:
            sampler.wait(timeout=args.sample + 10)
        if process.poll() is None:
            process.send_signal(signal.SIGKILL)
        process.wait()
        subprocess.run(["defaults", "delete", name], capture_output=True)
        try:
            os.remove(os.path.expanduser(f"~/Library/Preferences/{name}.plist"))
        except OSError:
            pass
        os.remove(probe_binary)
        # Only the folder mkdtemp made for this run.
        if os.path.basename(root).startswith("umbra-audit-probe."):
            subprocess.run(["chmod", "-R", "u+w", root])
            shutil.rmtree(root, ignore_errors=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--capture-sync-stacks", action="store_true", help="sample overdue synced heartbeats on Apple silicon and timestamp Gradle cache storage")
    parser.add_argument("--release", action="store_true")
    parser.add_argument("--no-build", action="store_true")
    parser.add_argument("--scenario", action="append", help="real-project, real-project-errors and cold-launch (only on request, with --fixture <gradle project>), main, background-tab, project-replace, palette, editor-highlighting, java-navigation, editor-appearance, extract, completion-context, completion-chain, keybinding, menu-keybinding, symbols, unsaved-definition, rename-languages, index-follow, index-rename, swift-quick-fix, typescript-diagnostics, explorer-link, excluded-folder, swift-build-error, swift-package, swift-manifest, swift-modules, swift-stream, swift-cancel, cancel-chain, swift-diagram, swift-conflict, swift-launch, swift-toolchain, terminal-pty, terminal-sessions, terminal-colors, terminal-unicode, run-config, run-config-gradle, run-config-maven, gradle-modules, gradle-run-config, gradle-toolchain, gradle-dependencies, maven-reactor, maven-error, maven-toolchain, jdk-lambda, rename-modules, test-discovery, test-one, test-suite, java-suite, test-failure, java-failure, xcode-failure, git-workflow, git-diff, nav-access, swift-debug, java-test-debug, js-debug, lsp-swift, python-completion, inline-completion, inline-fim, agent-chat, agent-context, agent-approval, maven-test-debug, swift-test-debug, swift-live, xcode-live, editor-panels, editor-basics, first-open, no-folder, monitor-check, gutter-run, gutter-run-plain, problems, build-errors, debug-session, debug-single-file, quick-fixes, quick-fixes-gradle, quick-fixes-more, quick-fixes-more-gradle, quick-fixes-rest, quick-fixes-rest-gradle, error-latency, error-latency-gradle (default: all)")
    parser.add_argument("--fixture", default=os.path.join(REPO, "audit/intellij/fixture-project"))
    parser.add_argument("--out", default=os.path.join(REPO, "audit/intellij/logs"))
    parser.add_argument("--timeout", type=int, default=240)
    parser.add_argument("--sample", type=int, default=0, metavar="SECONDS",
                        help="run /usr/bin/sample on the app for this many seconds from launch (diagnosing a stall)")
    parser.add_argument("--sample-at", nargs=2, metavar=("STEP_LABEL", "SECONDS"), help="start sample when this step begins")
    args = parser.parse_args()
    os.makedirs(args.out, exist_ok=True)

    bin_dir = bin_path(args.release) if args.no_build else build(args.release)
    mode = "release" if args.release else "debug"
    git = subprocess.run(["git", "-C", REPO, "rev-parse", "--short", "HEAD"], capture_output=True, text=True).stdout.strip()
    log(f"{mode} build, git {git} + working tree")
    for scenario, steps_fn, evaluate_fn in SCENARIOS + OPT_IN:
        if scenario in [o[0] for o in OPT_IN]:
            if not args.scenario or scenario not in args.scenario:
                continue
        elif args.scenario and scenario not in args.scenario:
            continue
        run_scenario(scenario, steps_fn, evaluate_fn, args, bin_dir, mode)

    open(os.path.join(args.out, f"probe-{mode}.log"), "w").write("\n".join(log_lines) + "\n")
    log(f"{failures} failure(s)")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
