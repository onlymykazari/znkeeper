#!/usr/bin/env bash
# Host-side installer for znkeeper: pushes module files to the device via adb
# and installs them with root. Requires: adb connected, device already rooted.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"

adb push "$DIR/action.sh" /data/local/tmp/znkeeper_action.sh
adb push "$DIR/module.prop" /data/local/tmp/znkeeper_module.prop
adb push "$DIR/service.d/znkeeper.sh" /data/local/tmp/znkeeper_watchdog.sh

adb shell 'su -c "
set -e
mkdir -p /data/adb/modules/znkeeper /data/adb/service.d
cp /data/local/tmp/znkeeper_action.sh   /data/adb/modules/znkeeper/action.sh
cp /data/local/tmp/znkeeper_module.prop /data/adb/modules/znkeeper/module.prop
cp /data/local/tmp/znkeeper_watchdog.sh /data/adb/service.d/znkeeper.sh
chmod 0744 /data/adb/modules/znkeeper/action.sh /data/adb/service.d/znkeeper.sh
chmod 0644 /data/adb/modules/znkeeper/module.prop
chcon u:object_r:magisk_file:s0 /data/adb/modules/znkeeper/action.sh \
      /data/adb/modules/znkeeper/module.prop /data/adb/service.d/znkeeper.sh
rm -f /data/local/tmp/znkeeper_action.sh /data/local/tmp/znkeeper_module.prop /data/local/tmp/znkeeper_watchdog.sh
echo znkeeper installed
"'

echo "Done. Verify on device:"
adb shell 'su -c "sh /data/adb/modules/znkeeper/action.sh"'
