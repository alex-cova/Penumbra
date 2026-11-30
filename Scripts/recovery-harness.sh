#!/bin/bash
# Full-app recovery harness: runs the real Umbra (Debug) in a disposable, fully isolated profile,
# edits disposable files, kills the process with SIGKILL before saving, relaunches it and checks
# that the edits came back; then external-change conflicts, an unwritable recovery folder, a full
# disk, and kills in the middle of recovery writes.
#
# Isolation: HOME and CFFIXED_USER_HOME point into the harness root (Application Support, caches,
# trust files, local history), `--session-dir` too (session and recovery files), and the binary is
# a copy named UmbraRecoveryHarness-<id>, which is its own UserDefaults domain (deleted at the end).
# The app refuses to run the harness otherwise (`IDERecoveryHarness.isolationProblem`). Nothing is
# read from or written to the user's own profile, projects or settings.
#
# Usage: Scripts/recovery-harness.sh [output-dir]   (needs a logged-in session with the display on)
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$REPO/docs/audit/core-editor/evidence/full-app-recovery}"
mkdir -p "$OUT"
LOG="$OUT/harness.log"
: > "$LOG"
: > "$OUT/app-stdout.log"
log() { echo "[$(date '+%H:%M:%S')] $*" | tee -a "$LOG"; }
fail_count=0
check() { # check <description> <python expression over r (report) and d (docs by name)> <report>
    local description="$1" expression="$2" report="$3"
    if python3 -I - "$report" "$expression" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
d = {doc["displayName"]: doc for doc in r.get("documents", [])}
ok = eval(sys.argv[2])
sys.exit(0 if ok else 1)
PY
    then log "PASS  $description"; else log "FAIL  $description"; fail_count=$((fail_count + 1)); fi
}

log "Building Umbra (Debug)…"
swift build --package-path "$REPO/Umbra" --product Umbra >> "$LOG" 2>&1 || { log "build failed"; exit 1; }
BIN_DIR="$(swift build --package-path "$REPO/Umbra" --show-bin-path)"
ID="$(uuidgen | tr -d - | cut -c1-12)"
NAME="UmbraRecoveryHarness-$ID"
cp "$BIN_DIR/Umbra" "$BIN_DIR/$NAME"
ROOT="$(mktemp -d /tmp/umbra-recovery-harness.XXXXXX)"
ROOT="$(cd "$ROOT" && pwd -P)"
log "binary $BIN_DIR/$NAME ($(shasum -a 256 "$BIN_DIR/Umbra" | cut -c1-16)), root $ROOT, git $(git -C "$REPO" rev-parse --short HEAD) + working tree"
case "$ROOT" in
    /private/tmp/umbra-recovery-harness.?*) ;;
    *) echo "refusing: unexpected harness root '$ROOT'"; exit 1 ;;
esac
cleanup() {
    pkill -9 -f "$BIN_DIR/$NAME" 2>/dev/null
    [ -n "${MOUNT:-}" ] && hdiutil detach "$MOUNT" -force >> "$LOG" 2>&1
    # Only the folder mktemp made for this run (checked above), never anything else.
    case "$ROOT" in
        /private/tmp/umbra-recovery-harness.?*) chmod -R u+w "$ROOT" 2>/dev/null; rm -rf "$ROOT" ;;
    esac
    rm -f "$BIN_DIR/$NAME"
    defaults delete "$NAME" >> "$LOG" 2>&1
    rm -f "$HOME/Library/Preferences/$NAME.plist"
}
trap cleanup EXIT

PROJECT="$ROOT/project"
mkdir -p "$ROOT/home" "$PROJECT"
printf 'before\n' > "$PROJECT/sample.txt"
printf 'caf\xe9 latin\n' > "$PROJECT/latin.txt"

# launch <session dir> <step json> <report path>: starts the app, waits for its report.
launch() {
    local session="$1" step="$2" report="$3"
    rm -f "$report"
    env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" HOME="$ROOT/home" CFFIXED_USER_HOME="$ROOT/home" \
        TMPDIR="$ROOT/tmp/" USER="$USER" LOGNAME="$LOGNAME" \
        UMBRA_RECOVERY_HARNESS_ROOT="$ROOT" UMBRA_RECOVERY_HARNESS_STEP="$step" \
        "$BIN_DIR/$NAME" --session-dir "$session" >> "$OUT/app-stdout.log" 2>&1 &
    APP_PID=$!
    for _ in $(seq 1 300); do
        [ -f "$report" ] && break
        if ! kill -0 "$APP_PID" 2>/dev/null; then log "app $APP_PID exited early"; return 1; fi
        sleep 0.2
    done
    [ -f "$report" ] || { log "no report from $APP_PID"; return 1; }
    log "app $APP_PID reported $(basename "$report")"
}
crash() { kill -9 "$APP_PID" 2>/dev/null; wait "$APP_PID" 2>/dev/null; log "SIGKILL $APP_PID"; }
# verify_store <recovery root> <label> [display name] [expected text]: every manifest's body matches
# its size and SHA-256; with a name, that document's copy holds exactly the expected text.
verify_store() {
    if python3 -I - "$@" >> "$LOG" 2>&1 <<'PY'
import hashlib, json, os, sys
root, label = sys.argv[1], sys.argv[2]
name = sys.argv[3] if len(sys.argv) > 3 else None
expected = sys.argv[4].encode().decode("unicode_escape").encode("latin-1").decode("utf-8") if len(sys.argv) > 4 else None
good = bad = 0
found = None
for window in os.listdir(root):
    folder = os.path.join(root, window)
    for entry in os.listdir(folder):
        if not entry.endswith(".json"): continue
        m = json.load(open(os.path.join(folder, entry)))
        body = open(os.path.join(folder, m["bodyFile"]), "rb").read()
        if len(body) == m["byteCount"] and hashlib.sha256(body).hexdigest() == m["sha256"]:
            good += 1
            if m["displayName"] == name: found = body.decode("utf-8")
        else:
            bad += 1
print("%s: %d valid, %d invalid copies%s" % (label, good, bad, "" if name is None else ", %s = %r" % (name, found)))
sys.exit(1 if bad or (name is not None and found != expected) else 0)
PY
    then log "PASS  recovery copies verify ($2)"; else log "FAIL  recovery copies ($2)"; fail_count=$((fail_count + 1)); fi
}
step() { # step <file> <json>
    printf '%s' "$2" > "$1"
}
mkdir -p "$ROOT/tmp"

# 1. Edit, kill before saving, relaunch.
S1="$ROOT/session-1"
step "$ROOT/edit.json" "{\"phase\":\"edit\",\"report\":\"$OUT/1-edit.json\",\"waitSeconds\":4,
  \"files\":[{\"path\":\"$PROJECT/sample.txt\",\"edits\":[{\"location\":0,\"length\":6,\"text\":\"edited ünï 👩🏽‍💻\"}],\"selection\":[2,3]},
             {\"path\":\"$PROJECT/latin.txt\",\"edits\":[{\"location\":0,\"length\":0,\"text\":\"à la \"}]}],
  \"untitled\":[\"scratch\nline two\"]}"
launch "$S1" "$ROOT/edit.json" "$OUT/1-edit.json" || exit 1
check "profile is isolated (home, Application Support, session folder, defaults domain)" \
  "all(r[k].replace('/private/tmp/','/tmp/',1).startswith('${ROOT#/private}') for k in ['home','applicationSupport','sessionDirectory']) and r['processName']=='$NAME' and r['isSessionPersistenceEnabled']" "$OUT/1-edit.json"
check "typing made all three tabs dirty" "all(e['dirtyAfterTyping'] for e in r['edited'])" "$OUT/1-edit.json"
check "sample.txt is file-backed" "r['edited'][0]['isFileBacked']" "$OUT/1-edit.json"
check "three recovery copies were written before the kill" "len(r['recoveryEntries'])==3" "$OUT/1-edit.json"
[ "$(cat "$PROJECT/sample.txt")" = "before" ] && log "PASS  original file unchanged before save" || { log "FAIL  original file changed"; fail_count=$((fail_count+1)); }
crash
cp -R "$S1" "$OUT/1-session-after-kill" 2>/dev/null
step "$ROOT/inspect.json" "{\"phase\":\"inspect\",\"report\":\"$OUT/2-relaunch.json\",\"waitSeconds\":2}"
launch "$S1" "$ROOT/inspect.json" "$OUT/2-relaunch.json" || exit 1
check "sample.txt edits recovered exactly" "d['sample.txt']['text']=='edited ünï 👩🏽‍💻\n' and d['sample.txt']['isDirty']" "$OUT/2-relaunch.json"
check "the relaunch put the copies back into their stored tabs (session written with the copies)" "len(r['restoredIntoTabs'])==3 and r['reopened']==[]" "$OUT/2-relaunch.json"
check "sample.txt selection recovered" "d['sample.txt']['selection']==[2,3]" "$OUT/2-relaunch.json"
check "latin.txt edits and encoding recovered" "d['latin.txt']['text']=='à la café latin\n' and d['latin.txt']['encoding']!='utf8'" "$OUT/2-relaunch.json"
check "untitled buffer recovered" "any(doc['path'] is None and doc['text'].startswith('scratch') and doc['isDirty'] for doc in r['documents'])" "$OUT/2-relaunch.json"
check "no conflicts, nothing invalid" "r['conflicts']==[] and r['invalid']==[]" "$OUT/2-relaunch.json"
check "the user was told what was recovered" "any(n['title'].startswith('Recovered unsaved changes') for n in r['notifications'])" "$OUT/2-relaunch.json"
check "full-app AX: the editor's text area is under a scroll area whose parents reach the window" "r['accessibility'].get('path',[None])[-1]=='AXTextArea' or (r['accessibility'].get('upwardFromTextArea',[''])[0].startswith('TextView children: AXTextArea') and 'AXWindow' in r['accessibility']['upwardFromTextArea'])" "$OUT/2-relaunch.json"
python3 -I -c "import json,sys; a=json.load(open(sys.argv[1]))['accessibility']; print('INFO  full-app AX downward walk from the window: ' + ('reached the text area' if 'path' in a else 'did not list the text area (in-process walk; no AX client available: AXIsProcessTrusted is false)'))" "$OUT/2-relaunch.json" | tee -a "$LOG"
[ "$(cat "$PROJECT/sample.txt")" = "before" ] && log "PASS  original file still unchanged after recovery" || { log "FAIL  original file changed by recovery"; fail_count=$((fail_count+1)); }
crash

# 2. The file changes on disk while Umbra is not running: both versions must survive.
printf 'theirs\n' > "$PROJECT/sample.txt"
step "$ROOT/inspect3.json" "{\"phase\":\"inspect\",\"report\":\"$OUT/3-conflict.json\",\"waitSeconds\":2}"
launch "$S1" "$ROOT/inspect3.json" "$OUT/3-conflict.json" || exit 1
check "conflict detected for sample.txt" "any(p.endswith('/sample.txt') for p in r['conflicts'])" "$OUT/3-conflict.json"
check "buffer keeps the recovered edits" "d['sample.txt']['text']=='edited ünï 👩🏽‍💻\n'" "$OUT/3-conflict.json"
check "the changed-on-disk banner is up (Reload · Keep Mine · Compare)" "d['sample.txt']['externalChange']=='changedOnDisk'" "$OUT/3-conflict.json"
[ "$(cat "$PROJECT/sample.txt")" = "theirs" ] && log "PASS  disk keeps the external version" || { log "FAIL  disk version lost"; fail_count=$((fail_count+1)); }
crash

# 3. Recovery and session folders cannot be written: visible error, last copy survives.
check "the relaunch put the copies back into the stored tabs (the session was written)" "len(r['restoredIntoTabs'])==3 and r['reopened']==[]" "$OUT/3-conflict.json"
step "$ROOT/more.json" "{\"phase\":\"editMore\",\"report\":\"$OUT/4-unwritable.json\",\"waitSeconds\":4,\"delayBeforeEdit\":5,
  \"files\":[{\"path\":\"$PROJECT/latin.txt\",\"edits\":[{\"location\":0,\"length\":0,\"text\":\"MORE \"}]}]}"
# The window adopts a new folder at each launch when no session named it, so every folder goes read-only.
( sleep 3; chmod 0500 "$S1/Recovery"/* "$S1/Recovery" "$S1"; echo "[$(date '+%H:%M:%S')] recovery and session folders made read-only" >> "$LOG" ) &
launch "$S1" "$ROOT/more.json" "$OUT/4-unwritable.json" || exit 1
check "the failed recovery write is reported as an error notification" "any(n['title']==\"Umbra couldn't back up unsaved changes\" and n['severity']=='error' for n in r['notifications'])" "$OUT/4-unwritable.json"
check "the journal knows it failed (permission)" "r['recoveryFailure'] is not None and 'permission' in r['recoveryFailure']" "$OUT/4-unwritable.json"
check "the buffer itself has the newest edit" "d['latin.txt']['text'].startswith('MORE ')" "$OUT/4-unwritable.json"
crash
chmod 0700 "$S1" "$S1/Recovery" "$S1/Recovery"/*
verify_store "$S1/Recovery" "after the unwritable run" "latin.txt" "à la café latin\n"
step "$ROOT/inspect5.json" "{\"phase\":\"inspect\",\"report\":\"$OUT/5-after-unwritable.json\",\"waitSeconds\":2}"
launch "$S1" "$ROOT/inspect5.json" "$OUT/5-after-unwritable.json" || exit 1
check "after the failure, the last valid copy restores (edit made while unwritable is lost, as reported)" "d['latin.txt']['text']=='à la café latin\n'" "$OUT/5-after-unwritable.json"
crash

# 4. A full disk: the session folder on a 2 MB disk image, filled up.
IMG="$ROOT/small.dmg"
hdiutil create -size 2m -fs HFS+ -volname UmbraHarnessSmall "$IMG" >> "$LOG" 2>&1
MOUNT="$ROOT/small"
mkdir -p "$MOUNT"
if hdiutil attach "$IMG" -mountpoint "$MOUNT" -nobrowse >> "$LOG" 2>&1; then
    S2="$MOUNT/session"
    printf 'disk\n' > "$PROJECT/disk.txt"
    step "$ROOT/edit6.json" "{\"phase\":\"edit\",\"report\":\"$OUT/6-diskfull.json\",\"waitSeconds\":5,\"delayBeforeEdit\":4,
      \"files\":[{\"path\":\"$PROJECT/disk.txt\",\"edits\":[{\"location\":0,\"length\":4,\"text\":\"full\"}]}]}"
    # Fill to the last block: 16 KB writes, then 512 bytes, until the volume refuses.
    ( sleep 2; dd if=/dev/zero of="$MOUNT/filler" bs=16k 2>/dev/null; dd if=/dev/zero of="$MOUNT/filler2" bs=512 2>/dev/null
      echo "[$(date '+%H:%M:%S')] disk image filled" >> "$LOG" ) &
    launch "$S2" "$ROOT/edit6.json" "$OUT/6-diskfull.json"
    df -k "$MOUNT" >> "$LOG"
    check "disk full is reported as an error (recovery or session)" "any(n['severity']=='error' and ('full' in n['detail']) for n in r['notifications'])" "$OUT/6-diskfull.json"
    crash
    hdiutil detach "$MOUNT" -force >> "$LOG" 2>&1 && MOUNT=""
else
    log "SKIP  disk-full scenario: hdiutil attach failed (see log)"
fi

# 5. Kills in the middle of recovery writes: every surviving copy must verify.
big="$PROJECT/big.txt"
python3 -I -c "import sys; open(sys.argv[1],'w').write(('x'*79+'\n')*50000)" "$big"
S3="$ROOT/session-3"
for i in 1 2 3 4 5 6 7 8; do
    step "$ROOT/edit7.json" "{\"phase\":\"edit\",\"report\":\"$OUT/7-kill-$i.json\",\"waitSeconds\":30,
      \"files\":[{\"path\":\"$big\",\"edits\":[{\"location\":0,\"length\":1,\"text\":\"kill$i\"}]}]}"
    env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" HOME="$ROOT/home" CFFIXED_USER_HOME="$ROOT/home" \
        TMPDIR="$ROOT/tmp/" USER="$USER" LOGNAME="$LOGNAME" \
        UMBRA_RECOVERY_HARNESS_ROOT="$ROOT" UMBRA_RECOVERY_HARNESS_STEP="$ROOT/edit7.json" \
        "$BIN_DIR/$NAME" --session-dir "$S3" >> "$OUT/app-stdout.log" 2>&1 &
    APP_PID=$!
    delay="$((RANDOM % 25 + 25))"   # 2.5 to 4.9 s: around the first copy of the 4 MB buffer
    sleep "$((delay / 10)).$((delay % 10))"
    crash
done
verify_store "$S3/Recovery" "after 8 kills during writes"
step "$ROOT/inspect8.json" "{\"phase\":\"inspect\",\"report\":\"$OUT/8-after-kills.json\",\"waitSeconds\":2}"
launch "$S3" "$ROOT/inspect8.json" "$OUT/8-after-kills.json" || exit 1
check "after the kills the big buffer restores to one of its edited states" "d['big.txt']['text'].startswith('kill') and r['invalid']==[]" "$OUT/8-after-kills.json"
crash

log "Done: $fail_count failure(s). Reports in $OUT"
exit $fail_count
