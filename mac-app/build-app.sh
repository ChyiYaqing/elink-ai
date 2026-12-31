#!/bin/sh
set -eu

cd "$(dirname "$0")"

if [ -n "${ELINK_BINARY:-}" ]; then
    BINARY="$ELINK_BINARY"
else
    swift build -c release
    BINARY="$PWD/.build/release/ElinkAIBridge"
fi

SERVICE="$(dirname "$BINARY")/ElinkWorkflowService"
if [ ! -f "$BINARY" ] || [ ! -f "$SERVICE" ]; then
    echo "Both ElinkAIBridge and ElinkWorkflowService must be built: $BINARY, $SERVICE" >&2
    exit 1
fi
for ARCH in $(lipo -archs "$BINARY"); do
    lipo "$SERVICE" -verify_arch "$ARCH"
done

APP="$PWD/.build/ElinkAIBridge.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Library/LaunchAgents"
mkdir -p "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
cp "$BINARY" "$APP/Contents/MacOS/ElinkAIBridge"
cp "$SERVICE" "$APP/Contents/MacOS/ElinkWorkflowService"
cp Resources/local.elink-ai.workflow.plist "$APP/Contents/Library/LaunchAgents/"
cp Resources/ElinkAIBridge.icns "$APP/Contents/Resources/ElinkAIBridge.icns"
cp Resources/THIRD-PARTY-LICENSES.txt "$APP/Contents/Resources/THIRD-PARTY-LICENSES.txt"
cp Resources/cloud-sync.svg "$APP/Contents/Resources/cloud-sync.svg"
cp Resources/elink-ai-menubar.png "$APP/Contents/Resources/elink-ai-menubar.png"
chmod 0755 "$APP/Contents/MacOS/ElinkAIBridge" "$APP/Contents/MacOS/ElinkWorkflowService"
codesign --force --sign - --identifier local.elink-ai.workflow "$APP/Contents/MacOS/ElinkWorkflowService"
codesign --force --sign - "$APP"
codesign --verify --strict --deep "$APP"
APP_PROTOCOL=$("$APP/Contents/MacOS/ElinkAIBridge" --workflow-protocol)
SERVICE_PROTOCOL=$("$APP/Contents/MacOS/ElinkWorkflowService" --verify-package)
if [ -z "$APP_PROTOCOL" ] || [ "$APP_PROTOCOL" != "$SERVICE_PROTOCOL" ]; then
    echo "Incompatible workflow binaries" >&2
    exit 1
fi
echo "$APP"
