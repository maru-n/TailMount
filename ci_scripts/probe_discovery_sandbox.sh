#!/bin/bash
# Verify the production discovery code with real macOS App Sandbox entitlements.
# This reads Tailscale status only; it does not register domains or authenticate SSH.
set -euo pipefail

cd "$(dirname "$0")/.."
swift build --product tailmount-discover
TAILMOUNT_BIN_DIR="$(swift build --show-bin-path)"
TAILMOUNT_PROBE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tailmount-sandbox.XXXXXX")"
trap 'rm -rf "$TAILMOUNT_PROBE_DIR"' EXIT
TAILMOUNT_PROBE_APP="$TAILMOUNT_PROBE_DIR/TailMountDiscoveryProbe.app"
mkdir -p "$TAILMOUNT_PROBE_APP/Contents/MacOS"
cp "$TAILMOUNT_BIN_DIR/tailmount-discover" "$TAILMOUNT_PROBE_APP/Contents/MacOS/DiscoveryProbe"
cat > "$TAILMOUNT_PROBE_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>app.tailmount.DiscoveryProbe</string>
<key>CFBundleExecutable</key><string>DiscoveryProbe</string>
<key>CFBundleName</key><string>TailMount Discovery Probe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
cat > "$TAILMOUNT_PROBE_DIR/entitlements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.app-sandbox</key><true/>
<key>com.apple.security.network.client</key><true/>
</dict></plist>
PLIST
codesign --force --sign - --entitlements "$TAILMOUNT_PROBE_DIR/entitlements.plist" "$TAILMOUNT_PROBE_APP"
codesign --verify --strict "$TAILMOUNT_PROBE_APP"
"$TAILMOUNT_PROBE_APP/Contents/MacOS/DiscoveryProbe" "$@"
