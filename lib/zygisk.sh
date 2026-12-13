#!/system/bin/sh
# lib/zygisk.sh - whatever provides Zygisk.
#
# Zygisk Next is the one this was built against. Its `zygiskd status` is the
# best evidence there is - it names every zygote and says whether it injected
# it - and its daemon outlives a zygote restart and injects the new one. With
# Magisk's built-in Zygisk there is no daemon to manage; with anything else
# the zygote's memory map has to do.
#
# ZG_* is filled here and read by the other lib files
# shellcheck disable=SC2034

ZG_KIND=none
ZG_DIR=
ZG_CTL=
ZG_VER=
ZG_TEXT=
ZG_INJECT=
ZG_DAEMON_PIDS=
ZG_DAEMON_N=0

zygisk_detect() {
  ZG_KIND=none
  ZG_DIR=
  ZG_CTL=
  ZG_VER=
  if [ -f "$ZNK_MODULES/zygisksu/module.prop" ]; then
    ZG_KIND=zygisk-next
    ZG_DIR=$ZNK_MODULES/zygisksu
  else
    for _zd in "$ZNK_MODULES"/*/; do
      if ls "${_zd}bin/zygiskd"* >/dev/null 2>&1; then ZG_KIND=other; ZG_DIR=${_zd%/}; break; fi
    done
  fi
  if [ -n "$ZG_DIR" ]; then
    ZG_VER=$(sed -n 's/^version=//p' "$ZG_DIR/module.prop" 2>/dev/null | head -n 1)
    if [ "$ZG_KIND" = zygisk-next ] && [ -x /data/adb/ksu/bin/znctl ]; then ZG_CTL=/data/adb/ksu/bin/znctl
    elif [ -x "$ZG_DIR/bin/zygiskd" ]; then ZG_CTL=$ZG_DIR/bin/zygiskd
    fi
  elif [ "$BACKEND" = magisk ]; then
    ZG_KIND=magisk
  fi
}

# "zn-daemon" since Zygisk Next 1.5, "zygiskd" before that and elsewhere.
zygisk_daemon_refresh() {
  ZG_DAEMON_PIDS=
  if [ "$ZG_KIND" = zygisk-next ] || [ "$ZG_KIND" = other ]; then
    ZG_DAEMON_PIDS=$(znk_pids '^zn-daemon|^zygiskd')
  fi
  ZG_DAEMON_N=$(znk_count "$ZG_DAEMON_PIDS")
}

zygisk_daemon_running() {
  zygisk_daemon_refresh
  [ "$ZG_DAEMON_N" -gt 0 ]
}

zygisk_status() {  # fills ZG_TEXT; fails where there is no controller to ask
  ZG_TEXT=
  ZG_INJECT=
  if [ -z "$ZG_CTL" ]; then return 1; fi
  ZG_TEXT=$(timeout 10 "$ZG_CTL" status 2>/dev/null) || return 1
  ZG_INJECT=$(printf '%s\n' "$ZG_TEXT" | sed -n 's/^inject_state://p' | head -n 1)
  return 0
}

zygisk_state() {  # zygisk_state PID -> Zygisk Next's own verdict for that zygote, "" if none
  printf '%s\n' "$ZG_TEXT" | grep -E "^zygote_state_[0-9]+:[^,]*,[^,]*,$1," | head -n 1 | cut -d: -f2- | cut -d, -f1
}

zygisk_is_injected() {  # does this zygote carry the Zygisk runtime?
  _zi_s=$(zygisk_state "$1")
  if [ -n "$_zi_s" ]; then
    if [ "$_zi_s" = 1 ]; then return 0; fi
    return 1
  fi
  grep -q -E '/libzygisk\.so|/libzn_loader\.so|/zygisk/[^/]+\.so' "/proc/$1/maps" 2>/dev/null
}

zygisk_ensure_daemon() {  # 0 once a Zygisk daemon is running
  zygisk_daemon_refresh
  if [ "$ZG_DAEMON_N" -gt 0 ] || [ "$ZG_KIND" = magisk ]; then return 0; fi
  if [ -z "$ZG_DIR" ] || [ ! -x "$ZG_DIR/bin/zygiskd" ]; then
    warn "no Zygisk daemon to start ($ZG_KIND); a restarted zygote will not be injected"
    return 1
  fi
  log "starting the $ZG_KIND daemon"
  # What its own post-fs-data.sh does, minus the log rotation around it.
  ( cd "$ZG_DIR" && znk_spawn /dev/null "$ZG_DIR/bin/zygiskd" daemon )
  if ! znk_wait_for 15 "zygisk daemon" zygisk_daemon_running; then
    warn "the $ZG_KIND daemon did not start"
    return 1
  fi
  return 0
}
