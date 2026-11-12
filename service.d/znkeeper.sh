#!/system/bin/sh
# Auto(re)start Zygisk Next daemon during ksud service stage (soft-reboot/late-load/boot)
if ! /data/adb/ksu/bin/znctl status >/dev/null 2>&1; then
    cd /data/adb/modules/zygisksu
    setsid ./bin/zygiskd daemon </dev/null >/dev/null 2>&1 &
fi
