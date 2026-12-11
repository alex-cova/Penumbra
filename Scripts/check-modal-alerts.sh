#!/usr/bin/env bash
# Every alert goes through IDEAlert, which declines under XCTest. A raw NSAlert reached by a test
# blocks the run forever, with nobody there to click it.
set -uo pipefail

cd "$(dirname "$0")/.."

hits="$(grep -rnE '\bNSAlert\(' Umbra/Sources/Umbra --include='*.swift' \
  | grep -v '^Umbra/Sources/Umbra/SharedUI/IDEAlert.swift:')"
if [ -n "${hits}" ]; then
  echo "error: build alerts with IDEAlert (SharedUI/IDEAlert.swift), not NSAlert:" >&2
  echo "${hits}" >&2
  exit 1
fi
echo "No raw NSAlert outside IDEAlert."
