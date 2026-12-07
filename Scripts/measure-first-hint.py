#!/usr/bin/env python3
"""Time to first inlay hint in the real app, read from Umbra's signposts.

    swift build -c release --package-path Umbra --product Umbra
    Scripts/measure-first-hint.py [--runs 5] [--events]

Opens and closes Umbra windows on screen. It uses a generated Java project and an empty session folder
(`--session-dir`), and passes settings as launch arguments, so nothing of yours is changed. The Java
index caches are the ones the unbundled build always uses.

Reported: the open request (`openDocument`) to the first hints on screen (`InlayHints.firstPublish`),
and the launch to the same. The first run of each file is left out of the median.
"""
import argparse, json, os, shutil, signal, statistics, subprocess, tempfile, time
from datetime import datetime

FILES = {"Small": 20, "Medium": 500, "Large": 5000}  # methods; five lines each
SETTINGS = ["javaInlayHints", "javaInlayVariableTypes", "inlayHintsEnabled", "hasCompletedFirstRunGuide"]


def make_project(root):
    package = os.path.join(root, "demo")
    os.makedirs(package)
    with open(os.path.join(package, "Library.java"), "w") as out:
        out.write("package demo;\npublic final class Library {\n"
                  "    public static int combine(int firstValue, String label) { return firstValue + label.length(); }\n}\n")
    for name, methods in FILES.items():
        body = "".join(
            f"    void method{i}(java.util.List<String> names) {{\n"
            f"        var total = Library.combine({i}, \"name\");\n"
            f"        var first = names.get(0);\n"
            f"        Math.max(total, first.length());\n    }}\n" for i in range(methods))
        with open(os.path.join(package, f"{name}.java"), "w") as out:
            out.write(f"package demo;\n\nclass {name} {{\n{body}}}\n")


def run(binary, project, session, name, seconds):
    shutil.rmtree(session, ignore_errors=True)
    log = subprocess.Popen(
        ["log", "stream", "--signpost", "--style", "ndjson", "--predicate",
         'subsystem == "Umbra" || (subsystem == "Penumbra" && signpostName BEGINSWITH "InlayHints")'],
        stdout=subprocess.PIPE, text=True)
    time.sleep(1.5)
    start = time.time()
    arguments = [binary, "--session-dir", session, "--open-folder", project, "--open", f"{project}/demo/{name}.java"]
    for setting in SETTINGS:
        arguments += [f"-com.umbra.editor.{setting}", "YES"]
    app = subprocess.Popen(arguments, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(seconds)
    app.send_signal(signal.SIGTERM)
    try:
        app.wait(10)
    except subprocess.TimeoutExpired:
        app.kill()
    log.send_signal(signal.SIGINT)
    output, _ = log.communicate(timeout=20)
    events = []
    for line in output.splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if event.get("processID") == app.pid:
            stamp = datetime.strptime(event["timestamp"], "%Y-%m-%d %H:%M:%S.%f%z").timestamp()
            events.append((round(stamp - start, 3), event.get("signpostName"), event.get("signpostType")))
    return sorted(events)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--seconds", type=float, default=12, help="how long each launch stays open")
    parser.add_argument("--events", action="store_true", help="print every signpost of every run")
    parser.add_argument("--files", nargs="*", default=list(FILES), choices=list(FILES))
    parser.add_argument("--binary", default="Umbra/.build/out/Products/Release/Umbra")
    options = parser.parse_args()
    binary = os.path.abspath(options.binary)
    if not os.access(binary, os.X_OK):
        parser.error(f"build Umbra first: no executable at {binary}")
    with tempfile.TemporaryDirectory() as root:
        project, session = os.path.join(root, "project"), os.path.join(root, "session")
        make_project(project)
        for name in options.files:
            measured = []
            for index in range(options.runs):
                events = run(binary, project, session, name, options.seconds)
                opened = next((t for t, n, _ in events if n == "openDocument"), None)
                shown = next((t for t, n, k in events if n == "InlayHints.firstPublish" and k == "end"), None)
                if opened is None or shown is None:
                    print(f"{name} run {index}: no first hint; events {events}", flush=True)
                    continue
                print(f"{name} run {index}: open→hint {shown - opened:.3f} s, launch→hint {shown:.3f} s", flush=True)
                if options.events:
                    print(f"    {events}", flush=True)
                if index > 0:
                    measured.append((shown - opened, shown))
            if measured:
                print(f"{name} median: open→hint {statistics.median(m[0] for m in measured):.3f} s, "
                      f"launch→hint {statistics.median(m[1] for m in measured):.3f} s", flush=True)


if __name__ == "__main__":
    main()
