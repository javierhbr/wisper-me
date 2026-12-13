#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
PYTHON="${PYTHON:-python3}"
"$PYTHON" -c 'import sys; sys.exit(0 if sys.version_info[:2] in ((3,12),(3,13)) else "wisprM requires Python 3.12 or 3.13. Set PYTHON=/path/to/python3.12.")'
xcrun swift build -c release
BIN="$(xcrun swift build -c release --show-bin-path)"
APP="$PWD/dist/wisprM.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/wisprM" "$APP/Contents/MacOS/wisprM"
cp "$BIN/WisprParakeetWorker" "$APP/Contents/MacOS/WisprParakeetWorker"
# These optional LuxTTS assets are not used by Parakeet ASR; keep resources in macOS's sealed resource directory.
for RESOURCE in "$BIN"/*.bundle; do
    [ -d "$RESOURCE" ] || continue
    RESOURCE_DESTINATION="$APP/Contents/Resources/$(basename "$RESOURCE")"
    if [ -d "$RESOURCE_DESTINATION" ]; then
        chmod -R u+w "$RESOURCE_DESTINATION"
    fi
    cp -R "$RESOURCE" "$APP/Contents/Resources/"
done
cp Resources/Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources/runtime"
cp runtime/*.py runtime/requirements*.txt runtime/models.lock.json runtime/setup-runtime.sh "$APP/Contents/Resources/runtime/"
xcrun swift scripts/make-icon.swift "$APP/Contents/Resources"
"$PYTHON" -c 'import pathlib,shutil; p=pathlib.Path("dist/wisprM.app/Contents/Resources/runtime/__pycache__"); shutil.rmtree(p,ignore_errors=True)'
SIGNING_IDENTITY="${WISPRM_SIGNING_IDENTITY:--}"
SIGNING_ENTITLEMENTS="Resources/entitlements.plist"
if [ -n "${WISPRM_PROVISIONING_PROFILE:-}" ]; then
    if [ "$SIGNING_IDENTITY" = "-" ]; then
        echo "Set WISPRM_SIGNING_IDENTITY for a provisioned iCloud build." >&2
        exit 1
    fi
    SIGNING_ENTITLEMENTS="$PWD/.build/icloud-signing.entitlements"
    "$PYTHON" scripts/configure-cloud-signing.py "$APP" "$WISPRM_PROVISIONING_PROFILE" "$SIGNING_ENTITLEMENTS"
else
    # Remove only an artifact left by a previous provisioned build.
    "$PYTHON" -c 'from pathlib import Path; Path("dist/wisprM.app/Contents/embedded.provisionprofile").unlink(missing_ok=True)'
fi
codesign --force --sign "$SIGNING_IDENTITY" "$APP/Contents/MacOS/WisprParakeetWorker"
codesign --force --sign "$SIGNING_IDENTITY" --entitlements "$SIGNING_ENTITLEMENTS" "$APP"
codesign --verify --strict "$APP"
"$PYTHON" scripts/check-bundle.py "$APP"
echo "Built $APP"
