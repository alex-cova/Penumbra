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
            check("completion popup first draw under 100 ms", draw < 100, text)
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
    line = (f"main-thread heartbeat: {stalls['samples']} samples, worst {stalls['worstMs']:.0f} ms, "
            f"{stalls['over50']} stalls over 50 ms, {stalls['over200']} over 200 ms")
    if release:
        check("no main-thread stall over 200 ms in the whole run", stalls["over200"] == 0, line)
    else:
        info(line + " (Debug build: not a measurement)")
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
    check("the interface is an open tab that is not loaded in a pane (setup)", before is not None and before["textLength"] == 0 and not before["dirty"])
    check("A: rename ran and recorded a transaction touching the interface",
          steps["A-rename"].get("ok") and "WidgetProcessor.java" in steps["A-rename"].get("transactionFiles", []),
          f"files {steps['A-rename'].get('transactionFiles')}")
    info(f"A after rename: dirty={after_rename and after_rename['dirty']}, after undo: dirty={after_undo and after_undo['dirty']}")
    check("A: undo took the refactoring back", steps["A-undo"].get("ok"))
    tab = steps["A-interface-tab"]
    check("A: after the undo the interface tab shows the original text and is clean",
          tab.get("ok") and "apply/*CARET:processor-apply*/" in tab.get("text", "") and "transform" not in tab.get("text", "") and not tab.get("dirty"),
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


SCENARIOS = [("main", steps_main, evaluate_main), ("background-tab", steps_background_tab, evaluate_background_tab)]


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
    json.dump({"report": report_path, "steps": steps_fn(project)}, open(script_path, "w"))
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
    stdout = open(os.path.join(args.out, f"probe-app-stdout-{scenario}.log"), "w")
    process = subprocess.Popen([probe_binary, "--session-dir", os.path.join(root, "session")],
                               env=environment, stdout=stdout, stderr=subprocess.STDOUT)
    try:
        deadline = time.time() + args.timeout
        while time.time() < deadline and not os.path.exists(report_path):
            if process.poll() is not None:
                log(f"app exited early with status {process.returncode}")
                break
            time.sleep(0.25)
        if not os.path.exists(report_path):
            check(f"{scenario}: probe wrote its report", False, f"no report after {args.timeout} s")
        else:
            report = json.load(open(report_path))
            shutil.copy(report_path, os.path.join(args.out, f"probe-report-{scenario}-{mode}.json"))
            evaluate_fn(report, project, args.release)
    finally:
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
    parser.add_argument("--release", action="store_true")
    parser.add_argument("--no-build", action="store_true")
    parser.add_argument("--scenario", action="append", help="main, background-tab (default: all)")
    parser.add_argument("--fixture", default=os.path.join(REPO, "audit/intellij/fixture-project"))
    parser.add_argument("--out", default=os.path.join(REPO, "audit/intellij/logs"))
    parser.add_argument("--timeout", type=int, default=240)
    args = parser.parse_args()
    os.makedirs(args.out, exist_ok=True)

    bin_dir = bin_path(args.release) if args.no_build else build(args.release)
    mode = "release" if args.release else "debug"
    git = subprocess.run(["git", "-C", REPO, "rev-parse", "--short", "HEAD"], capture_output=True, text=True).stdout.strip()
    log(f"{mode} build, git {git} + working tree")
    for scenario, steps_fn, evaluate_fn in SCENARIOS:
        if args.scenario and scenario not in args.scenario:
            continue
        run_scenario(scenario, steps_fn, evaluate_fn, args, bin_dir, mode)

    open(os.path.join(args.out, f"probe-{mode}.log"), "w").write("\n".join(log_lines) + "\n")
    log(f"{failures} failure(s)")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
