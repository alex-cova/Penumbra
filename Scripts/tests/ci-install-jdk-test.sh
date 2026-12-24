#!/usr/bin/env bash
# Scripts/ci-install-jdk.sh with a small stand-in archive: it installs from a download, works with the site
# down once the archive is cached, and refuses an archive that is not the pinned one.
set -euo pipefail

cd "$(dirname "$0")/../.."
work="$(mktemp -d "${TMPDIR:-/tmp}/ci-jdk-test.XXXXXX")"
trap 'rm -rf "${work}"' EXIT

mkdir -p "${work}/jdk-24/Contents/Home/bin"
printf '#!/bin/sh\n' > "${work}/jdk-24/Contents/Home/bin/javac"
chmod +x "${work}/jdk-24/Contents/Home/bin/javac"
tar -czf "${work}/jdk.tar.gz" -C "${work}" jdk-24
good="$(shasum -a 256 "${work}/jdk.tar.gz" | cut -d' ' -f1)"

fail() { echo "FAIL: $*" >&2; exit 1; }
# install URL SHA256 CACHE
install() {
    CI_JDK_URL="$1" CI_JDK_SHA256="$2" CI_JDK_CACHE="$3" CI_JDK_INSTALL="${work}/installed" CI_JDK_RETRY_DELAY=1 \
        GITHUB_ENV="${work}/env" GITHUB_PATH="${work}/path" Scripts/ci-install-jdk.sh > "${work}/out" 2>&1
}
up="file://${work}/jdk.tar.gz"
down="file://${work}/missing.tar.gz"

install "${up}" "${good}" "${work}/cache" || fail "a download did not install: $(cat "${work}/out")"
grep -qx "JAVA_HOME=${work}/installed/Contents/Home" "${work}/env" || fail "JAVA_HOME was not exported"
grep -qx "${work}/installed/Contents/Home/bin" "${work}/path" || fail "bin was not put on PATH"

install "${down}" "${good}" "${work}/cache" || fail "the cached archive was not used with the site down"

if install "${up}" "0000" "${work}/other"; then fail "an archive with the wrong checksum was installed"; fi
[ -z "$(ls -A "${work}/other")" ] || fail "an archive with the wrong checksum was kept"

echo "ci-install-jdk: ok"
