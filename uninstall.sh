#!/system/bin/sh
# Runs when the module is uninstalled.

_p=$(cat /data/adb/znkeeper/watch.pid 2>/dev/null)
if [ -n "$_p" ]; then kill "$_p" 2>/dev/null; fi
rm -rf /data/adb/znkeeper
rm -f /data/adb/emulated-soft-reboot.d/znkeeper.sh
exit 0
