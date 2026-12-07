#!/bin/bash
# Local settings/privacy UI acceptance. Does not use saved hosts.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
case "${1:-}" in
    '') MAC_SCOPE='ConnDockUITests-macOS/PhaseZeroUITests/testPrivacyVersionAndBackgroundRecovery' ;;
    --mac-full) MAC_SCOPE=ConnDockUITests-macOS ;;
    --help) echo 'Usage: test-phase6-ui.sh [--mac-full]'; exit 0 ;;
    *) echo 'Usage: test-phase6-ui.sh [--mac-full]' >&2; exit 2 ;;
esac
mkdir -p build
APPLE_LOCK="${TMPDIR:-/tmp}/ConnDock-Apple-Verification.lock"
mkdir "$APPLE_LOCK" 2>/dev/null || { echo 'Another Apple verification is running.' >&2; exit 1; }
trap 'rmdir "$APPLE_LOCK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
MAC_BUILD_DIR="${MAC_BUILD_DIR:-${TMPDIR:-/tmp}/ConnDock-DerivedData}"
STAMP="$(date +%Y%m%d-%H%M%S)"
COMMON=(-project apple/ConnDock.xcodeproj -configuration Local ENABLE_TESTABILITY=YES ARCHS=arm64 -skipPackagePluginValidation -disableAutomaticPackageResolution -collect-test-diagnostics never)
python3 scripts/generate-permission-localizations.py --output apple/Generated/PermissionLocalizations --force
xcodegen generate --spec apple/project.yml
FAILED=0
xcodebuild "${COMMON[@]}" -scheme ConnDock-macOS -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$MAC_BUILD_DIR" "-only-testing:$MAC_SCOPE" \
    -resultBundlePath "build/phase6-macos-ui-$STAMP.xcresult" test > build/phase6-macos-ui.log 2>&1 || FAILED=1
[[ "$FAILED" == 0 ]] || { echo 'Phase 6 UI checks failed.' >&2; exit 1; }
echo "Phase 6 privacy UI verified on macOS: build/phase6-*-ui-$STAMP.xcresult"
