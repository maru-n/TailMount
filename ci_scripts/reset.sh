#!/bin/bash
#
# Full local reset. Run this to get a machine back to a "never had TailMount installed"
# state for testing.

set -uo pipefail

BUNDLE=app.tailmount.TailMount
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Support/lsregister

echo "==> 1. Quit running TailMount app + extension"
pkill -f 'TailMount.app/Contents/MacOS/TailMount'          2>/dev/null || true
pkill -f 'TailMount.app/Contents/PlugIns/Extension.appex/Contents/MacOS/Extension' 2>/dev/null || true

echo "==> 2. Delete this checkout's build artifacts"
TAILMOUNT_REPO="$(cd -- "$(dirname -- "$0")/.." && pwd)"
rm -rf "$TAILMOUNT_REPO/build"
# The scheme is still SSHadow; do not delete matching global DerivedData because
# it can also belong to a separately installed upstream checkout.

echo "==> 3. Unregister every TailMount copy from LaunchServices"
$LSREGISTER -dump \
    | awk -F'path: *' '/^[[:space:]]*path:.*TailMount\.app/{p=$2; sub(/ \([0-9a-fx]+\)$/,"",p); print p}' \
    | sort -u \
    | while IFS= read -r app; do
        [ -n "$app" ] || continue
        echo "    unregister: $app"
        $LSREGISTER -u "$app"
    done

echo "==> 5. Remove FileProvider extension plug-in registration"
pluginkit -r "$(pluginkit -m -v -i ${BUNDLE}.Extension 2>/dev/null | awk '{print $NF}')" 2>/dev/null || true

echo "==> 6. Wipe on-disk data (containers, group data, app scripts, FileProvider state, TCC)"
tccutil reset All ${BUNDLE} 2>/dev/null || true

rm -rf ~/Library/Containers/${BUNDLE}* 2>/dev/null
rm -rf ~/Library/Group\ Containers/group.${BUNDLE}*
rm -rf ~/Library/Application\ Scripts/${BUNDLE}*
rm -rf ~/Library/Application\ Scripts/group.${BUNDLE}*
rm -rf ~/Library/Application\ Support/FileProvider/${BUNDLE}*
rm -rf ~/Library/Logs/DiagnosticReports/TailMount*

echo "==> Reset complete. Shared system daemons and other File Provider apps were left running."
