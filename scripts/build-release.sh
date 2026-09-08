#!/usr/bin/env bash
#
# Builds a Release DockSentry.app and packages it as a zip for a GitHub release.
#
# Usage: scripts/build-release.sh [version]
#
# With no argument the version comes from CFBundleShortVersionString in Info.plist.
# Artefacts land in build/release/ (gitignored).
#
# The app is signed ad-hoc ("Sign to Run Locally") because this project has no
# Developer ID certificate, so macOS quarantines it after download. The receiving
# machine clears that with scripts/install.sh.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT="$REPO_ROOT/DockSentry/DockSentry.xcodeproj"
PLIST="$REPO_ROOT/DockSentry/DockSentry/Resources/Info.plist"
OUT_DIR="$REPO_ROOT/build/release"
DERIVED="$REPO_ROOT/build/DerivedData-release"

VERSION="${1:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")}"
ZIP="$OUT_DIR/DockSentry-v${VERSION}.zip"
LOG="$OUT_DIR/build.log"

echo "==> Building DockSentry $VERSION (Release)"
rm -rf "$DERIVED" "$OUT_DIR"
mkdir -p "$OUT_DIR"

if ! xcodebuild \
      -project "$PROJECT" \
      -scheme DockSentry \
      -configuration Release \
      -derivedDataPath "$DERIVED" \
      clean build > "$LOG" 2>&1; then
  echo "error: build failed. Last 40 lines of $LOG:" >&2
  tail -40 "$LOG" >&2
  exit 1
fi

# Surface anything the compiler complained about; AppIntents has a stock
# "no dependency found" note that is not ours.
if grep -E "(error|warning):" "$LOG" | grep -v AppIntents | sort -u | grep .; then
  echo "    (compiler diagnostics above)"
else
  echo "    no warnings"
fi

APP="$DERIVED/Build/Products/Release/DockSentry.app"
[ -d "$APP" ] || { echo "error: no app produced at $APP" >&2; exit 1; }

echo "==> Verifying signature"
codesign --verify --strict --verbose=1 "$APP"

echo "==> Packaging"
# ditto, not zip(1): it preserves the code signature and extended attributes.
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

echo "==> Done"
shasum -a 256 "$ZIP"
du -h "$ZIP" | cut -f1 | xargs echo "    size:"
