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
        build_path = os.path.join(umbra, ".build-audit")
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
    extra = ["-c", "release", "--build-path", os.path.join(umbra, ".build-audit")] if release else []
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
    info(f"debug (single file): variables {stopped.get('variables')}; evaluate `value * 2` = {steps['evaluate'].get('value')!r} {steps['evaluate'].get('error', '')}")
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


SCENARIO_PATH = {"real-project": os.path.dirname(shutil.which("gradle") or ""), "real-project-errors": os.path.dirname(shutil.which("gradle") or ""), "build-errors": os.path.dirname(shutil.which("gradle") or ""), "debug-session": os.path.dirname(shutil.which("gradle") or ""), "quick-fixes-gradle": os.path.dirname(shutil.which("gradle") or ""), "quick-fixes-more-gradle": os.path.dirname(shutil.which("gradle") or ""), "quick-fixes-rest-gradle": os.path.dirname(shutil.which("gradle") or ""), "error-latency-gradle": os.path.dirname(shutil.which("gradle") or "")}


SCENARIOS = [("main", steps_main, evaluate_main), ("background-tab", steps_background_tab, evaluate_background_tab),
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
OPT_IN = [("real-project", steps_real_project, evaluate_real_project), ("real-project-errors", steps_real_project_errors, evaluate_real_project_errors), ("cold-launch", steps_cold_launch, evaluate_cold_launch)]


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
    parser.add_argument("--scenario", action="append", help="real-project, real-project-errors and cold-launch (only on request, with --fixture <gradle project>), main, background-tab, first-open, no-folder, monitor-check, gutter-run, gutter-run-plain, problems, build-errors, debug-session, debug-single-file, quick-fixes, quick-fixes-gradle, quick-fixes-more, quick-fixes-more-gradle, quick-fixes-rest, quick-fixes-rest-gradle, error-latency, error-latency-gradle (default: all)")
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
