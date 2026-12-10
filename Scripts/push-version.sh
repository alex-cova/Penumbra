#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Push a new package version to origin.

Updates VERSION and Umbra's Info.plist, creates a "Bump to X.Y.Z." commit, tags the
release, and pushes the branch and tag to origin. Runs both test suites before releasing
unless skipped (keep the display on; see docs/RELEASE_CHECKLIST.md).

Usage:
  ./Scripts/push-version.sh [OPTIONS] [VERSION]

Arguments:
  VERSION    Explicit semver (e.g. 1.0.11). Defaults to a patch bump from VERSION.

Options:
  --patch       Bump the patch component (default when VERSION is omitted)
  --minor       Bump the minor component
  --major       Bump the major component
  --skip-tests  Do not run the test suites before releasing
  --no-push     Commit and tag locally without pushing
  --dry-run     Print actions without changing git state
  -h, --help    Show this help message

Examples:
  ./Scripts/push-version.sh              # 1.0.10 -> 1.0.11
  ./Scripts/push-version.sh 1.1.0        # release 1.1.0
  ./Scripts/push-version.sh --minor      # 1.0.10 -> 1.1.0
  ./Scripts/push-version.sh --dry-run
EOF
}

die() {
    echo "error: $*" >&2
    exit 1
}

run() {
    if [[ "$DRY_RUN" == true ]]; then
        echo "[dry-run] $*"
    else
        "$@"
    fi
}

version_is_valid() {
    [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

version_gt() {
    local left="$1"
    local right="$2"
    IFS=. read -r left_major left_minor left_patch <<< "$left"
    IFS=. read -r right_major right_minor right_patch <<< "$right"

    if (( left_major > right_major )); then
        return 0
    fi
    if (( left_major < right_major )); then
        return 1
    fi
    if (( left_minor > right_minor )); then
        return 0
    fi
    if (( left_minor < right_minor )); then
        return 1
    fi
    (( left_patch > right_patch ))
}

bump_version() {
    local current="$1"
    local kind="$2"
    IFS=. read -r major minor patch <<< "$current"

    case "$kind" in
        major)
            major=$((major + 1))
            minor=0
            patch=0
            ;;
        minor)
            minor=$((minor + 1))
            patch=0
            ;;
        patch)
            patch=$((patch + 1))
            ;;
        *)
            die "unknown bump kind: $kind"
            ;;
    esac

    echo "${major}.${minor}.${patch}"
}

SKIP_TESTS=false
DRY_RUN=false
NO_PUSH=false
BUMP_KIND="patch"
EXPLICIT_VERSION=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-tests)
            SKIP_TESTS=true
            shift
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --no-push)
            NO_PUSH=true
            shift
            ;;
        --patch)
            BUMP_KIND="patch"
            shift
            ;;
        --minor)
            BUMP_KIND="minor"
            shift
            ;;
        --major)
            BUMP_KIND="major"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            die "unknown option: $1 (try --help)"
            ;;
        *)
            if version_is_valid "$1"; then
                EXPLICIT_VERSION="$1"
                shift
            else
                die "invalid version: $1 (expected MAJOR.MINOR.PATCH)"
            fi
            ;;
    esac
done

if [[ $# -gt 0 ]]; then
    die "unexpected arguments: $*"
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "not inside a git repository"

VERSION_FILE="$ROOT/VERSION"
[[ -f "$VERSION_FILE" ]] || die "missing VERSION file at repository root"

CURRENT_VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
version_is_valid "$CURRENT_VERSION" || die "invalid current version in VERSION: $CURRENT_VERSION"

if [[ -n "$EXPLICIT_VERSION" ]]; then
    NEW_VERSION="$EXPLICIT_VERSION"
else
    NEW_VERSION="$(bump_version "$CURRENT_VERSION" "$BUMP_KIND")"
fi

version_is_valid "$NEW_VERSION" || die "invalid release version: $NEW_VERSION"

if [[ "$NEW_VERSION" == "$CURRENT_VERSION" ]]; then
    die "new version matches current version ($CURRENT_VERSION)"
fi

if ! version_gt "$NEW_VERSION" "$CURRENT_VERSION"; then
    die "new version $NEW_VERSION must be greater than current version $CURRENT_VERSION"
fi

if git rev-parse -q --verify "refs/tags/$NEW_VERSION" >/dev/null; then
    die "tag $NEW_VERSION already exists"
fi

if [[ "$DRY_RUN" == false && -n "$(git status --porcelain)" ]]; then
    die "working tree is not clean; commit or stash changes before releasing"
fi

INFO_PLIST="$ROOT/Umbra/Resources/Info.plist"
APPCAST="$ROOT/website/appcast.xml"

plist_get() {
    /usr/libexec/PlistBuddy -c "Print :$1" "$INFO_PLIST"
}

# The three places a version lives must agree before a new one is written. The appcast is updated by
# the release workflow after the tag, so it may trail but must never be ahead of the new version.
for key in CFBundleShortVersionString CFBundleVersion; do
    value="$(plist_get "$key")"
    [[ "$value" == "$CURRENT_VERSION" ]] || die "Info.plist $key is $value but VERSION is $CURRENT_VERSION"
done
APPCAST_VERSION="$(xmllint --xpath 'string(/rss/channel/item[1]/*[local-name()="shortVersionString"])' "$APPCAST")"
version_is_valid "$APPCAST_VERSION" || die "cannot read the latest version from website/appcast.xml"
if version_gt "$APPCAST_VERSION" "$NEW_VERSION"; then
    die "website/appcast.xml already lists $APPCAST_VERSION, newer than $NEW_VERSION"
fi

BRANCH="$(git branch --show-current)"
if [[ "$BRANCH" != "main" ]]; then
    echo "warning: current branch is '$BRANCH', not 'main'" >&2
fi

if ! git remote get-url origin >/dev/null 2>&1; then
    die "remote 'origin' is not configured"
fi

echo "Releasing $CURRENT_VERSION -> $NEW_VERSION"

if [[ "$SKIP_TESTS" == false ]]; then
    echo "Running tests..."
    # One suite at a time: some Umbra tests count parses and fail on a saturated machine.
    run caffeinate -u -d -i -s swift test
    run caffeinate -u -d -i -s swift test --package-path Umbra
else
    echo "Skipping tests (--skip-tests)"
fi

if [[ "$DRY_RUN" == true ]]; then
    echo "[dry-run] printf '%s' '$NEW_VERSION' > VERSION"
else
    printf '%s\n' "$NEW_VERSION" > "$VERSION_FILE"
fi

if [[ "$DRY_RUN" == true ]]; then
    echo "[dry-run] set CFBundleShortVersionString and CFBundleVersion to $NEW_VERSION in Umbra/Resources/Info.plist"
    echo "[dry-run] git add VERSION Umbra/Resources/Info.plist"
    echo "[dry-run] git commit -m \"Bump to $NEW_VERSION.\""
    echo "[dry-run] git tag -a \"$NEW_VERSION\" -m \"$NEW_VERSION\""
    if [[ "$NO_PUSH" == false ]]; then
        echo "[dry-run] git push origin HEAD"
        echo "[dry-run] git push origin \"$NEW_VERSION\""
    fi
else
    for key in CFBundleShortVersionString CFBundleVersion; do
        /usr/libexec/PlistBuddy -c "Set :$key $NEW_VERSION" "$INFO_PLIST"
    done
    git add VERSION "$INFO_PLIST"
    git commit -m "Bump to $NEW_VERSION."
    git tag -a "$NEW_VERSION" -m "$NEW_VERSION"

    if [[ "$NO_PUSH" == false ]]; then
        git push origin HEAD
        git push origin "$NEW_VERSION"
    else
        echo "Created local commit and tag (--no-push); push manually when ready."
    fi
fi

echo "Done. Released $NEW_VERSION."
