#!/system/bin/sh
# lib/backend.sh - the root solution: KernelSU, Magisk, APatch, or plain su.
#
# This is the only file that knows which root solution it is talking to;
# nothing here depends on who made the phone. Everything else works on what
# every Android has: /proc, init properties, /data/adb/modules.
#
# Only KernelSU has been run for real. The Magisk and APatch branches follow
# their documented command lines and are marked untested in the README.

BACKEND=generic
BACKEND_BIN=
BACKEND_BUSYBOX=
BACKEND_VER=

backend_detect() {
  BACKEND=generic
  BACKEND_BIN=
  BACKEND_VER=
  if [ -x /data/adb/ksud ]; then
    BACKEND=ksu
    BACKEND_BIN=/data/adb/ksud
  elif [ -x /data/adb/apd ] || [ -d /data/adb/ap ]; then
    BACKEND=apatch
    BACKEND_BIN=/data/adb/apd
  elif [ -x /data/adb/magisk/magisk ] || command -v magisk >/dev/null 2>&1; then
    BACKEND=magisk
    BACKEND_BIN=$(command -v magisk 2>/dev/null)
    if [ -x /data/adb/magisk/magisk ]; then BACKEND_BIN=/data/adb/magisk/magisk; fi
  fi
  BACKEND_BUSYBOX=
  for _bb in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
    if [ -x "$_bb" ]; then BACKEND_BUSYBOX=$_bb; break; fi
  done
}

backend_version() {
  if [ -z "$BACKEND_VER" ]; then
    case $BACKEND in
      ksu) BACKEND_VER=$("$BACKEND_BIN" -V 2>/dev/null | sed -n 's/^ksud //p' | head -n 1) ;;
      magisk) BACKEND_VER=$("$BACKEND_BIN" -v 2>/dev/null | head -n 1) ;;
      apatch) BACKEND_VER=$("$BACKEND_BIN" -V 2>/dev/null | head -n 1) ;;
    esac
  fi
  if [ -n "$BACKEND_VER" ]; then echo "$BACKEND_VER"; else echo "version unknown"; fi
}

backend_name() {
  case $BACKEND in
    ksu) echo "KernelSU ($(backend_version))" ;;
    magisk) echo "Magisk ($(backend_version))" ;;
    apatch) echo "APatch ($(backend_version))" ;;
    *) echo "su only" ;;
  esac
}

# backend_spawn_script LOGFILE /abs/script.sh [ARG...]
# Run a module script detached, the way the root solution runs it at a boot
# stage: busybox ash in standalone mode with its applets first in PATH, and
# called by absolute path. Both matter. Under plain /system/bin/sh Vector's
# service.sh gets toybox's unshare (no --propagation), and called by a
# relative path its daemon is handed a relative classpath and dies on it.
backend_spawn_script() {
  _bs_log=$1
  _bs_script=$2
  shift 2
  if [ -n "$BACKEND_BUSYBOX" ]; then
    (
      PATH=${BACKEND_BUSYBOX%/*}:$PATH; export PATH
      ASH_STANDALONE=1; export ASH_STANDALONE
      if [ "$BACKEND" = ksu ]; then
        KSU=true; export KSU
        KSU_VER=$(su -v 2>/dev/null | cut -d: -f1); export KSU_VER
        KSU_VER_CODE=$(su -V 2>/dev/null); export KSU_VER_CODE
      fi
      znk_spawn "$_bs_log" "$BACKEND_BUSYBOX" sh "$_bs_script" "$@"
    )
  else
    znk_spawn "$_bs_log" sh "$_bs_script" "$@"
  fi
  return 0
}

backend_apply_sepolicy() {  # backend_apply_sepolicy RULEFILE
  case $BACKEND in
    ksu) "$BACKEND_BIN" sepolicy apply "$1" ;;
    apatch) "$BACKEND_BIN" sepolicy patch --live "$1" 2>/dev/null || "$BACKEND_BIN" sepolicy patch "$1" ;;
    *)
      if [ -x /data/adb/magisk/magiskpolicy ]; then /data/adb/magisk/magiskpolicy --live "$1"
      elif command -v magiskpolicy >/dev/null 2>&1; then magiskpolicy --live "$1"
      else return 1; fi ;;
  esac
}

# backend_stage_replay: a full soft reboot as the root solution itself does
# it. KernelSU has a command for it (sepolicy, module mounts, every stage
# script); elsewhere stop/start of the zygote services is all there is.
backend_stage_replay() {
  case $BACKEND in
    ksu) znk_spawn "$ZNK_RUN_DIR/replay.log" "$BACKEND_BIN" soft-reboot ;;
    *) stop; sleep 3; start ;;
  esac
  return 0
}

backend_module_enable() {  # backend_module_enable ID: all three use the same flag files
  rm -f "$ZNK_MODULES/$1/disable" "$ZNK_MODULES/$1/remove" 2>/dev/null
}
