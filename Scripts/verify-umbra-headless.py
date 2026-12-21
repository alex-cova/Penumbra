#!/usr/bin/env python3
"""Probe a signed app bundle without a checkout, provider keys, prompts or network calls."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile


def initialize(command, version, env):
    request = {"jsonrpc": "2.0", "id": 1, "method": "initialize",
               "params": {"protocolVersion": version, "clientCapabilities": {}, "capabilities": {},
                          "clientInfo": {"name": "umbra-package-check", "version": "1"}}}
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env) as child:
        try:
            child.stdin.write(json.dumps(request).encode() + b"\n")
            child.stdin.flush()
            signal.alarm(15)
            reply = json.loads(child.stdout.readline(1024 * 1024))
            if reply.get("id") != 1 or reply.get("result", {}).get("protocolVersion") != version:
                raise RuntimeError(f"{command[0]} failed to initialize: {reply}")
        finally:
            signal.alarm(0)
            child.terminate()
            try:
                child.wait(timeout=3)
            except subprocess.TimeoutExpired:
                child.kill()


def timed_out(signum, frame):
    raise TimeoutError("Headless initialization timed out")


def verify(app):
    signal.signal(signal.SIGALRM, timed_out)
    binaries = app / "Contents" / "MacOS"
    for name in ("UmbraACP", "umbra-agent", "umbra-conversation-mcp", "umbra-mcp"):
        executable = binaries / name
        if executable.is_symlink() or not os.access(executable, os.X_OK):
            raise RuntimeError(f"Missing standalone executable: {executable}")
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", executable], check=True)

    with tempfile.TemporaryDirectory(prefix="Umbra package ") as home:
        env = {"HOME": home, "CFFIXED_USER_HOME": home, "TMPDIR": home, "PATH": "/usr/bin:/bin"}
        os.chdir(home)
        cli = subprocess.run([binaries / "umbra-agent", "--help"], capture_output=True, env=env, timeout=15)
        if cli.returncode not in (0, 1) or b"Usage: umbra-agent run" not in cli.stdout + cli.stderr:
            raise RuntimeError("umbra-agent did not print usage")
        initialize([binaries / "UmbraACP", "--provider", "openai", "--model", "offline"], 1,
                   dict(env, UMBRA_ACP_API_KEY="offline-package-probe"))
        Path("archive.json").write_text("[]")
        initialize([binaries / "umbra-conversation-mcp", "archive.json"], "2025-06-18", env)
        initialize([binaries / "umbra-mcp"], "2025-11-25", env)
        os.chdir("/")
    print("Verified Umbra CLI usage and ACP and MCP initialization")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: verify-umbra-headless.py path/to/Umbra.app")
    verify(Path(sys.argv[1]).resolve())
