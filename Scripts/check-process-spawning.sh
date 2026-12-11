#!/usr/bin/env bash
# Child processes start through SubprocessKit (posix_spawn, bounded output, group kill), not
# Foundation.Process. Tools/ and tests are exempt: dev tools and fixtures.
set -uo pipefail

cd "$(dirname "$0")/.."

hits="$(grep -rnE '\bProcess\(\)' Sources Umbra/Sources Packages/*/Sources --include='*.swift' \
  | grep -v '^Packages/SubprocessKit/')"
if [ -n "${hits}" ]; then
  echo "error: start child processes with SubprocessKit's SubprocessRunner, not Process():" >&2
  echo "${hits}" >&2
  exit 1
fi
echo "No Process() outside SubprocessKit."
