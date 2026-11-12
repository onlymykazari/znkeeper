#!/system/bin/sh
# ZN Keeper v1.2 - one-tap repair / restore for the Vector framework.
# Runs from KernelSU manager Action button, or any terminal: su -c sh <this file>
#
# Flow: healthy -> print status and exit.
#       unhealthy -> show diagnosis, then volume-key menu (30s timeout = cancel):
#         VOLUME UP   = soft-reboot framework (kill vectord + ksud soft-reboot)
#         VOLUME DOWN = activate/restore (sepolicy + stage triggers + zygote restart)
#       Both paths close all apps (~1 min). Verify runs automatically afterwards.

MODDIR="${0%/*}"
VEC=/data/adb/modules/zygisk_vector
ZNCTL=/data/adb/ksu/bin/znctl
KSUD=/data/adb/ksud
[ -x "$KSUD" ] || KSUD=/data/local/tmp/ksud
CLI="$VEC/cli"

log() { echo "[keeper] $*"; }

zn_ok() { "$ZNCTL" status >/dev/null 2>&1; }
cli_ok() { timeout 20 sh "$CLI" status >/dev/null 2>&1; }
zy_maps() {
    m=0
    for p in $(pidof zygote64); do
        c=$(grep -ac zygisk_vector "/proc/$p/maps" 2>/dev/null)
        [ -n "$c" ] && [ "$c" -gt "$m" ] && m=$c
    done
    echo "$m"
}
ss_maps() {
    m=0
    for p in $(pidof system_server); do
        c=$(grep -ac zygisk_vector "/proc/$p/maps" 2>/dev/null)
        [ -n "$c" ] && [ "$c" -gt "$m" ] && m=$c
    done
    echo "$m"
}
healthy() {
    zn_ok && cli_ok && [ "$(zy_maps)" -ge 1 ] && [ "$(ss_maps)" -ge 1 ]
}

# Safety: ZN/Vector must never carry stray disable/remove flags (blocks stage scripts)
for m in /data/adb/modules/zygisksu "$VEC"; do
    if [ -f "$m/disable" ]; then rm -f "$m/disable"; log "removed stray disable flag: $m"; fi
    if [ -f "$m/remove" ]; then rm -f "$m/remove"; log "removed stray remove flag: $m"; fi
done

if healthy; then
    log "framework healthy, nothing to do"
    "$ZNCTL" status 2>/dev/null | grep -aE "zygote_state|inject_state|modules64"
    sh "$CLI" status 2>/dev/null | head -5
    exit 0
fi

echo "======================================="
log "framework unhealthy, detected state:"
if zn_ok; then
    log "  ZN daemon: alive | vectord/injection: broken  -> recommended: soft-reboot"
else
    log "  ZN daemon: missing (fresh re-root?)          -> recommended: activate/restore"
fi
log "BOTH options close all apps for ~1 minute."
log "  VOLUME UP   = soft-reboot framework"
log "  VOLUME DOWN = activate/restore (stages + zygote restart)"
log "  no key in 30s = cancel (nothing happens)"

wait_choice() {
    deadline=$(( $(date +%s) + 30 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        ev=$(timeout 5 getevent -ql 2>/dev/null | grep -a -m1 -E "KEY_VOLUMEUP.*DOWN|KEY_VOLUMEDOWN.*DOWN")
        case "$ev" in
            *KEY_VOLUMEUP*) echo B; return ;;
            *KEY_VOLUMEDOWN*) echo C; return ;;
        esac
    done
    echo none
}

MODE=$(wait_choice)
if [ "$MODE" = "none" ]; then
    log "timeout, cancelled - framework untouched"
    exit 2
fi

if [ "$MODE" = "B" ]; then
    log "executing: soft-reboot framework"
    kill $(pidof vectord) 2>/dev/null
    "$KSUD" soft-reboot >/dev/null 2>&1
    log "waiting for framework restart..."
    n=0
    while [ $n -lt 24 ] && [ "$(getprop sys.boot_completed)" != "1" ]; do
        sleep 5; n=$((n+1))
    done
    sleep 5
else
    log "executing: activate/restore"
    log "step 1/5: sepolicy"
    "$KSUD" sepolicy apply /data/adb/modules/zygisksu/sepolicy.rule >/dev/null 2>&1 \
        && log "  zygisksu sepolicy applied"
    "$KSUD" sepolicy apply "$VEC/sepolicy.rule" >/dev/null 2>&1 \
        && log "  vector sepolicy applied"
    chcon -R u:object_r:magisk_file:s0 "$VEC" 2>/dev/null
    chcon -R u:object_r:xposed_file:s0 "$VEC/bin" 2>/dev/null
    kill $(pidof vectord) 2>/dev/null
    log "step 2/5: post-fs-data stage (start ZN daemon)"
    "$KSUD" post-fs-data >/dev/null 2>&1
    log "step 3/5: service stage (start vectord)"
    "$KSUD" services >/dev/null 2>&1
    log "step 4/5: restart zygote for injection"
    setprop ctl.restart zygote
    sleep 45
fi

log "step 5/5: verify"
sleep 5
FAIL=0
if zn_ok; then log "[ok] ZN daemon running"; else log "[FAIL] ZN daemon not running"; FAIL=1; fi
if [ "$(zy_maps)" -ge 1 ]; then log "[ok] zygote injected"; else log "[FAIL] zygote not injected"; FAIL=1; fi
if [ "$(ss_maps)" -ge 1 ]; then
    log "[ok] system_server injected"
else
    log "[..] system_server missed injection, retrying zygote restart once"
    setprop ctl.restart zygote
    sleep 45
    if [ "$(ss_maps)" -ge 1 ]; then log "[ok] system_server injected (retry)"; else log "[FAIL] system_server not injected"; FAIL=1; fi
fi
if cli_ok; then log "[ok] vectord serving"; else log "[FAIL] vectord not serving (bug #996 may have killed it; rerun this action)"; FAIL=1; fi

if [ $FAIL -eq 0 ]; then
    log "ALL GREEN - framework active"
else
    log "issues remain - rerun this action once more"
fi
exit $FAIL
