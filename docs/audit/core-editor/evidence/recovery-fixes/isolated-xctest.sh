#!/bin/zsh
# Runs a built XCTest bundle with HOME and CFFIXED_USER_HOME in a disposable root, then reports
# what changed in the real profile. Used for every log in this folder (2026-11-30).
#
#   isolated-xctest.sh <bundle.xctest> <log> <XCTest filter | ALL>
#
# CFFIXED_USER_HOME moves Application Support, Caches and the home directory (so Umbra's session
# files, trust files, local history and caches land in the root). It does NOT move UserDefaults:
# preferences still go through cfprefsd to the real ~/Library/Preferences. The script exports the
# test runner's domain (com.apple.dt.xctest.tool) and Umbra's (com.umbra.editor) before and after
# and prints any difference, and lists real-profile files named *umbra*/*penumbra*/*xctest* that
# changed during the run. It never writes to either domain itself.
set -u
REAL_HOME=$HOME
BUNDLE=$1; LOG=$2; FILTER=$3
ROOT=$(mktemp -d /tmp/umbra-tests-iso.XXXXXX); mkdir -p $ROOT/home
touch $ROOT/marker; sleep 1
defaults export com.apple.dt.xctest.tool $ROOT/xctest-before.plist 2>/dev/null
defaults export com.umbra.editor $ROOT/umbra-before.plist 2>/dev/null
{
  echo "# isolated run: $(date -u +%FT%TZ) root=$ROOT"
  echo "# HOME=CFFIXED_USER_HOME=$ROOT/home; filter=$FILTER"
} > $LOG
args=()
[ "$FILTER" = ALL ] || args=(-XCTest "$FILTER")
(cd $ROOT && env HOME=$ROOT/home CFFIXED_USER_HOME=$ROOT/home caffeinate -u -d -i -s xcrun xctest "${args[@]}" $BUNDLE) >> $LOG 2>&1
STATUS=$?
echo "# xctest exit status: $STATUS" >> $LOG
defaults export com.apple.dt.xctest.tool $ROOT/xctest-after.plist 2>/dev/null
defaults export com.umbra.editor $ROOT/umbra-after.plist 2>/dev/null
for d in xctest umbra; do
  if [ -f $ROOT/$d-before.plist ] || [ -f $ROOT/$d-after.plist ]; then
    plutil -convert xml1 -o $ROOT/$d-b.xml $ROOT/$d-before.plist 2>/dev/null
    plutil -convert xml1 -o $ROOT/$d-a.xml $ROOT/$d-after.plist 2>/dev/null
    if cmp -s $ROOT/$d-b.xml $ROOT/$d-a.xml; then echo "# defaults domain [$d]: unchanged" >> $LOG
    else echo "# defaults domain [$d]: CHANGED" >> $LOG; diff $ROOT/$d-b.xml $ROOT/$d-a.xml >> $LOG; fi
  else echo "# defaults domain [$d]: absent before and after" >> $LOG; fi
done
echo "# real-profile files named umbra/penumbra/xctest modified during the run:" >> $LOG
find "$REAL_HOME/Library/Application Support" "$REAL_HOME/Library/Caches" "$REAL_HOME/Library/Preferences" \
  "$REAL_HOME/Library/Saved Application State" -maxdepth 3 -newer $ROOT/marker \
  \( -iname '*umbra*' -o -iname '*penumbra*' -o -iname '*xctest*' \) 2>/dev/null >> $LOG
rm -rf $ROOT
exit $STATUS
