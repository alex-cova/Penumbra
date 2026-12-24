#!/usr/bin/env bash
# Installs the JDK the Java suites index and compile against, and exports JAVA_HOME to later steps.
#
# It replaces actions/setup-java, which asks api.adoptium.net where to download from on every run: when
# that site was down, the job failed before a test ran. The version is pinned here instead, the archive
# comes from Adoptium's GitHub release, and the workflow caches it (~/Library/Caches/umbra-ci-jdk).
#
# To change the JDK, change VERSION and SHA256 (the release has a .sha256.txt next to the archive).
set -euo pipefail

VERSION="${CI_JDK_VERSION:-24.0.2+12}"
SHA256="${CI_JDK_SHA256:-db2ba6f72c19ad8b742303a504f58474bceeb94174a185de5f095c1d45577f1c}"
CACHE="${CI_JDK_CACHE:-${HOME}/Library/Caches/umbra-ci-jdk}"
INSTALL="${CI_JDK_INSTALL:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/jdk}"

major="${VERSION%%.*}"
name="OpenJDK${major}U-jdk_aarch64_mac_hotspot_${VERSION/+/_}.tar.gz"
url="${CI_JDK_URL:-https://github.com/adoptium/temurin${major}-binaries/releases/download/jdk-${VERSION/+/%2B}/${name}}"
archive="${CACHE}/${name}"

is_intact() { [ -f "$1" ] && [ "$(shasum -a 256 "$1" | cut -d' ' -f1)" = "${SHA256}" ]; }

mkdir -p "${CACHE}"
if is_intact "${archive}"; then
    echo "Using the cached ${name}."
else
    echo "Downloading ${url}"
    # A partial or wrong file never gets the archive's name, so it is never cached as good.
    curl -fsSL --retry 5 --retry-delay "${CI_JDK_RETRY_DELAY:-5}" --retry-all-errors -o "${archive}.part" "${url}"
    is_intact "${archive}.part" || { echo "error: ${name} does not match its pinned checksum" >&2; rm -f "${archive}.part"; exit 1; }
    mv "${archive}.part" "${archive}"
fi

rm -rf "${INSTALL}"
mkdir -p "${INSTALL}"
tar -xzf "${archive}" -C "${INSTALL}" --strip-components 1
home="${INSTALL}/Contents/Home"
[ -x "${home}/bin/javac" ] || { echo "error: no javac in ${home}" >&2; exit 1; }

echo "JAVA_HOME=${home}" >> "${GITHUB_ENV:-/dev/null}"
echo "${home}/bin" >> "${GITHUB_PATH:-/dev/null}"
echo "JAVA_HOME=${home}"
