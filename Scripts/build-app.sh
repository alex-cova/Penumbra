#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

APP_NAME="Umbra"
BUNDLE_ID="com.umbra.editor"
VERSION="$(tr -d '[:space:]' < VERSION)"
CONFIGURATION="${CONFIGURATION:-release}"
DIST_DIR="${DIST_DIR:-$root/dist}"
FINAL_APP_DIR="$DIST_DIR/$APP_NAME.app"
# Assemble and sign in a hidden staging folder, then move the finished bundle into place. Launch
# Services routes document opens to any registered copy of com.umbra.editor, including a dev dist; a
# launch that lands between `cp` of the binary and `codesign` dies in dyld with
# "CODESIGNING, Invalid Page" before main.
STAGING_DIR="$DIST_DIR/.staging"
APP_DIR="$STAGING_DIR/$APP_NAME.app"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
ENTITLEMENTS="$root/Umbra/Resources/Umbra.entitlements"
INFO_PLIST_TEMPLATE="$root/Umbra/Resources/Info.plist"
ICON_SOURCE="$root/Umbra/UmbraIcon.icon"

# The generated `Bundle.module` accessor depends on the build system. The native one only looks in
# `Bundle.main.bundleURL` (the .app root, where codesign rejects loose bundles) and then in the build
# directory baked into the binary, so every resource lookup traps on a user's machine (1.6.11 shipped
# this way from CI and crashed opening a .rs file). Swift Build looks in `Contents/Resources`.
BUILD_SYSTEM="${BUILD_SYSTEM:-swiftbuild}"
# Umbra is its own package (Umbra/Package.swift) on top of the root library package.
PACKAGE_PATH="$root/Umbra"
BUILD_ARGS=(--package-path "$PACKAGE_PATH" -c "$CONFIGURATION" --build-system "$BUILD_SYSTEM" --product Umbra)

echo "==> Building Umbra ($CONFIGURATION, $BUILD_SYSTEM)…"
swift build "${BUILD_ARGS[@]}"

BIN_PATH="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"
BINARY="$BIN_PATH/Umbra"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

# The native accessor's failure message; the Swift Build accessor never contains it.
if strings -a "$BINARY" | grep -q "could not load resource bundle: from"; then
  echo "error: $BINARY uses the app-root Bundle.module accessor, which cannot find the bundles in Contents/Resources; build with --build-system swiftbuild" >&2
  exit 1
fi

cp "$BINARY" "$APP_DIR/Contents/MacOS/$APP_NAME"
chmod +x "$APP_DIR/Contents/MacOS/$APP_NAME"

# Ship all four stdio/CLI entry points beside Umbra. Sign them before sealing the app.
HELPERS=(umbra-conversation-mcp umbra-mcp UmbraACP umbra-agent)
for helper in "${HELPERS[@]}"; do
  echo "==> Building ${helper}…"
  swift build --package-path "$PACKAGE_PATH" -c "$CONFIGURATION" --build-system "$BUILD_SYSTEM" --product "$helper"
  install -m 755 "$BIN_PATH/$helper" "$APP_DIR/Contents/MacOS/$helper"
done

SPARKLE_FRAMEWORK="$(find "$PACKAGE_PATH/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework" -path '*/Sparkle.framework' -print -quit)"
if [[ -z "$SPARKLE_FRAMEWORK" || ! -d "$SPARKLE_FRAMEWORK" ]]; then
  echo "error: Sparkle.framework not found; run 'swift build --package-path Umbra -c $CONFIGURATION --product Umbra' first" >&2
  exit 1
fi
mkdir -p "$APP_DIR/Contents/Frameworks"
ditto "$SPARKLE_FRAMEWORK" "$APP_DIR/Contents/Frameworks/Sparkle.framework"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP_DIR/Contents/MacOS/$APP_NAME" 2>/dev/null || true

# On-device models (MLX) need their compiled Metal kernels at run time. SwiftPM builds them into a
# resource bundle next to the binary; Umbra looks for `Contents/Resources/mlx.metallib` and tells MLX
# where it is, and without it the on-device provider reports "this build has no MLX shaders".
MLX_METALLIB="$BIN_PATH/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"
if [[ -f "$MLX_METALLIB" ]]; then
  cp "$MLX_METALLIB" "$APP_DIR/Contents/Resources/mlx.metallib"
else
  echo "warning: $MLX_METALLIB not found; on-device models will be unavailable in this build" >&2
fi

# SwiftPM puts each target's resources (Penumbra's Localizable.strings, the tree-sitter .scm queries,
# Theme assets, …) in a `<Package>_<Target>.bundle` next to the binary, and the generated `Bundle.module`
# accessor looks for it in the app's Resources. Without them the accessor falls back to the build
# directory baked into the binary, which does not exist on a user's machine, and `Bundle.module`
# traps (e.g. on the first Backspace, via `L10n.Undo.ActionName.typing`).
shopt -s nullglob
resource_bundles=("$BIN_PATH"/*.bundle)
shopt -u nullglob
if [[ ${#resource_bundles[@]} -eq 0 ]]; then
  echo "error: no SwiftPM resource bundles found in $BIN_PATH" >&2
  exit 1
fi
for bundle in "${resource_bundles[@]}"; do
  case "$(basename "$bundle")" in *Tests.bundle) continue ;; esac
  ditto "$bundle" "$APP_DIR/Contents/Resources/$(basename "$bundle")"
done
if ! ls "$APP_DIR"/Contents/Resources/*_Penumbra.bundle >/dev/null 2>&1; then
  echo "error: Penumbra resource bundle missing from $APP_DIR/Contents/Resources" >&2
  exit 1
fi

cp "$INFO_PLIST_TEMPLATE" "$APP_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.umbra.editor' "$APP_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$APP_DIR/Contents/Info.plist"

if [[ -n "${UMBRA_GITHUB_CLIENT_ID:-}" ]]; then
  plutil -replace UmbraGitHubClientID -string "$UMBRA_GITHUB_CLIENT_ID" "$APP_DIR/Contents/Info.plist"
else
  plutil -remove UmbraGitHubClientID "$APP_DIR/Contents/Info.plist"
fi
if [[ -n "${UMBRA_GITHUB_APP_SLUG:-}" ]]; then
  plutil -replace UmbraGitHubAppSlug -string "$UMBRA_GITHUB_APP_SLUG" "$APP_DIR/Contents/Info.plist"
else
  plutil -remove UmbraGitHubAppSlug "$APP_DIR/Contents/Info.plist"
fi

# PostHog (Settings ▸ Privacy). The project API key (phc_…) is public by design, but it is not
# committed: pass it here. Telemetry stays off until the user turns it on either way.
if [[ -n "${UMBRA_POSTHOG_API_KEY:-}" ]]; then
  plutil -replace UmbraPostHogAPIKey -string "$UMBRA_POSTHOG_API_KEY" "$APP_DIR/Contents/Info.plist"
else
  plutil -remove UmbraPostHogAPIKey "$APP_DIR/Contents/Info.plist"
fi
if [[ -n "${UMBRA_POSTHOG_HOST:-}" ]]; then
  plutil -replace UmbraPostHogHost -string "$UMBRA_POSTHOG_HOST" "$APP_DIR/Contents/Info.plist"
else
  plutil -remove UmbraPostHogHost "$APP_DIR/Contents/Info.plist"
fi

if [[ -d "$ICON_SOURCE" ]]; then
  echo "==> Compiling app icon from UmbraIcon.icon…"
  ICON_STAGING="$(mktemp -d)"
  xcrun actool "$ICON_SOURCE" \
    --compile "$ICON_STAGING" \
    --app-icon UmbraIcon \
    --output-partial-info-plist "$ICON_STAGING/partial.plist" \
    --include-all-app-icons \
    --target-device mac \
    --minimum-deployment-target 26.0 \
    --platform macosx
  for artifact in Assets.car UmbraIcon.icns; do
    if [[ -f "$ICON_STAGING/$artifact" ]]; then
      cp "$ICON_STAGING/$artifact" "$APP_DIR/Contents/Resources/"
    fi
  done
  rm -rf "$ICON_STAGING"
elif [[ -f "$ICON_SOURCE" ]]; then
  cp "$ICON_SOURCE" "$APP_DIR/Contents/Resources/UmbraIcon.icns"
fi

SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "==> Signing with identity: $SIGN_IDENTITY"
  timestamp=--timestamp
  if [[ "$SIGN_IDENTITY" == "-" ]]; then timestamp=--timestamp=none; fi
  # Inside out: loose Mach-O files (Sparkle's `Versions/B/Autoupdate` ships ad-hoc signed and is not
  # a bundle, so the bundle pass below never reaches it), then nested frameworks, XPC services and
  # resource bundles, then the helpers, then the app. `--deep` resigns children with the parent's
  # signature and drops their entitlements.
  while IFS= read -r -d '' item; do
    if file -b "$item" | grep -q 'Mach-O'; then
      codesign --force --options runtime "$timestamp" --sign "$SIGN_IDENTITY" "$item"
    fi
  done < <(find "$APP_DIR/Contents/Frameworks" "$APP_DIR/Contents/Resources" -type f -perm +111 -print0)
  while IFS= read -r -d '' item; do
    codesign --force --options runtime "$timestamp" --sign "$SIGN_IDENTITY" "$item"
  done < <(find "$APP_DIR/Contents" -depth \( -name '*.framework' -o -name '*.xpc' -o -name '*.app' -o -name '*.bundle' -o -name '*.dylib' \) -print0)
  for helper in "${HELPERS[@]}"; do
    codesign --force --options runtime "$timestamp" --sign "$SIGN_IDENTITY" "$APP_DIR/Contents/MacOS/$helper"
    codesign --verify --strict "$APP_DIR/Contents/MacOS/$helper"
  done
  codesign --force --options runtime "$timestamp" \
    --entitlements "$ENTITLEMENTS" \
    --sign "$SIGN_IDENTITY" \
    "$APP_DIR"
  codesign --verify --deep --strict --verbose=2 "$APP_DIR"
  python3 "$root/Scripts/verify-umbra-headless.py" "$APP_DIR"
else
  echo "==> Skipping codesign (set CODESIGN_IDENTITY to sign)"
fi

rm -rf "$FINAL_APP_DIR"
mv "$APP_DIR" "$FINAL_APP_DIR"
rmdir "$STAGING_DIR" 2>/dev/null || true
APP_DIR="$FINAL_APP_DIR"
# A dist build is a release artifact, not the installed app: keep it from claiming .md/.java opens.
"$LSREGISTER" -u "$APP_DIR" >/dev/null 2>&1 || true

ZIP_PATH="$DIST_DIR/${APP_NAME}-${VERSION}-macOS.zip"
rm -f "$ZIP_PATH"
ditto -c -k --keepParent "$APP_DIR" "$ZIP_PATH"
echo "==> Created $ZIP_PATH"

if [[ -n "${APPLE_ID:-}" && -n "${APPLE_NOTARIZATION_PASSWORD:-}" && -n "${APPLE_TEAM_ID:-}" && -n "$SIGN_IDENTITY" ]]; then
  echo "==> Submitting for notarization…"
  NOTARY_AUTH=(--apple-id "$APPLE_ID" --password "$APPLE_NOTARIZATION_PASSWORD" --team-id "$APPLE_TEAM_ID")
  NOTARY_OUT="$(xcrun notarytool submit "$ZIP_PATH" "${NOTARY_AUTH[@]}" --wait 2>&1 | tee /dev/stderr)"
  SUBMISSION_ID="$(awk '/^  id: /{print $2; exit}' <<<"$NOTARY_OUT")"
  # `notarytool --wait` exits 0 on an Invalid submission; stapling would then fail with an unrelated
  # "Record not found". Print Apple's log, which names each rejected file, and stop here.
  if ! grep -q '^  status: Accepted' <<<"$NOTARY_OUT"; then
    echo "error: notarization was not accepted" >&2
    if [[ -n "$SUBMISSION_ID" ]]; then
      xcrun notarytool log "$SUBMISSION_ID" "${NOTARY_AUTH[@]}" >&2 || true
    fi
    exit 1
  fi
  echo "==> Stapling ticket…"
  xcrun stapler staple "$APP_DIR"
  rm -f "$ZIP_PATH"
  ditto -c -k --keepParent "$APP_DIR" "$ZIP_PATH"
  echo "==> Re-packed stapled app to $ZIP_PATH"
fi

echo "Done."
