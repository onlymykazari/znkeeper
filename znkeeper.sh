#!/system/bin/sh
# znkeeper - keeps Zygisk and the Vector framework alive on a temporary-root
# device, without ever rebooting it. See README.md.
#
# Call it by absolute path, as root:
#   su -c sh /data/adb/modules/znkeeper/znkeeper.sh status
#
# Exit codes: 0 healthy / fixed, 1 still broken, 2 refused (not root, module
# disabled or missing), 3 needs --yes, 4 system_server would not settle,
# 5 another repair is running, 6 usage.
#
# It works in init's own mount namespace, and moves there itself if it was
# called from somewhere else (see znk_enter_init_ns below).
#
# The lib/*.sh files are sourced below: what is set here is read there, and
# the other way round.
# shellcheck disable=SC2034

case $0 in
  /*) ZNK_SELF_FULL=$0 ;;
  */*) ZNK_SELF_FULL=$PWD/${0#./} ;;
  *) ZNK_SELF_FULL=$PWD/$0 ;;
esac
ZNK_SELF_FULL=$(readlink -f "$ZNK_SELF_FULL" 2>/dev/null || echo "$ZNK_SELF_FULL")
ZNK_DIR=${ZNK_SELF_FULL%/*}

# Nothing here reads standard input, and a tool that is called from other
# scripts and stage hooks must never eat theirs.
exec </dev/null

. "$ZNK_DIR/lib/common.sh"
. "$ZNK_DIR/lib/backend.sh"
. "$ZNK_DIR/lib/zygisk.sh"
. "$ZNK_DIR/lib/vector.sh"
. "$ZNK_DIR/lib/health.sh"
. "$ZNK_DIR/lib/repair.sh"
. "$ZNK_DIR/lib/watch.sh"

# znk_enter_init_ns "$@" : from here on, be in init's mount namespace.
#
# Root that was taken after boot can leave the module boot stage scripts, and
# everything they started, in a mount namespace that is missing things.
# KernelSU's late-load runs them in init's first one, the bootstrap namespace,
# where only a few APEXes are mounted. app_process does not even start there -
# its libnativeloader.so lives in the ART APEX - and Vector's daemon and CLI
# are both app_process. So unless this already is the namespace init is in now
# (the one every ordinary native service runs in, and the one the scripts run
# in after a normal boot) the script is started again there. It keeps its pid,
# so locks and pid files hold; the guard variable keeps it from trying twice.
znk_enter_init_ns() {
  [ -z "$ZNK_NS_ENTERED" ] || return 0
  _ns_self=$(readlink /proc/self/ns/mnt 2>/dev/null)
  _ns_init=$(readlink /proc/1/ns/mnt 2>/dev/null)
  if [ -z "$_ns_self" ] || [ -z "$_ns_init" ] || [ "$_ns_self" = "$_ns_init" ]; then return 0; fi
  if [ "$(znk_pid_exe 1)" != /system/bin/init ]; then return 0; fi
  if [ -z "$BACKEND_BUSYBOX" ] || ! "$BACKEND_BUSYBOX" --list 2>/dev/null | grep -x -q nsenter; then
    znk_journal WARN "mount namespace $_ns_self is not init's ($_ns_init) and there is no way in; app_process may not start here"
    return 0
  fi
  # Only the journal: `status -p` is read by scripts.
  znk_journal INFO "mount namespace $_ns_self -> $_ns_init (init's), where the APEXes are mounted"
  ZNK_NS_ENTERED=1
  export ZNK_NS_ENTERED
  # The single quotes are the point: $0 and $@ belong to the shell this opens.
  # shellcheck disable=SC2016
  exec "$BACKEND_BUSYBOX" sh -c 'nsenter -m -t 1 "$0" "$@" || exec "$0" "$@"' "$ZNK_SELF_FULL" "$@"
}

znk_usage() {
  cat <<'EOF'
znkeeper 2.0 - Zygisk + Vector keeper for temporary root

  status [-p]        health of the framework; -p prints KEY=VALUE
  doctor             everything it can see, for a bug report
  repair [--yes]     bring the framework back, least disruptive step first.
                     Without --yes nothing is closed. With it, system_server may
                     be restarted: every app closes for about a minute. The
                     device is never rebooted and root stays.
  bringup [--yes]    repair, after re-applying the SELinux rules - for a fresh root
  softreboot --yes   a soft reboot with the stale daemons stopped first, verified
  enable             turn the Zygisk Next and Vector modules back on
  watch-start        start the watchdog if it is not running
  watch              run the watchdog in the foreground
  journal [N]        the last N journal lines (default 30)
  result [RUN]       follow a background run, exit with its status (default: latest)

Used by the module scripts: action, ensure, pre-softreboot.
repair/bringup/softreboot/ensure also take --auto (watchdog budget) and --detach.
EOF
}

# --- background runs --------------------------------------------------------
# Anything that may restart system_server runs detached in its own session,
# because the adb connection can drop when it does. It logs to
# run/ID.log and leaves its exit status in run/ID.rc; the caller follows the
# log if it is still there to do so.

znk_spawn_run() {  # znk_spawn_run CMD [ARG...] -> prints the run id
  _sr_id=$(date '+%Y%m%d-%H%M%S')-$$
  echo "$_sr_id" >"$ZNK_RUN_DIR/LATEST" 2>/dev/null
  znk_spawn_logged "$ZNK_RUN_DIR/$_sr_id.log" "$_sr_id" "$@" &
  echo "$_sr_id"
}

# The body of znk_spawn_run. It runs as a background function, so the two
# variables it exports reach the child and nothing else.
znk_spawn_logged() {  # znk_spawn_logged LOGFILE RUN_ID CMD [ARG...]
  _sl_log=$1
  ZNK_RUN_ID=$2
  shift 2
  ZNK_DETACHED=1
  export ZNK_RUN_ID ZNK_DETACHED
  znk_spawn "$_sl_log" /system/bin/sh "$ZNK_SELF_FULL" "$@"
}

znk_follow_run() {  # znk_follow_run RUN_ID -> exits with the run's status
  _fo_log=$ZNK_RUN_DIR/$1.log
  _fo_rc=$ZNK_RUN_DIR/$1.rc
  _fo_n=1
  _fo_end=$(( $(znk_now) + CFG_FOLLOW_TIMEOUT ))
  while :; do
    if [ -f "$_fo_log" ]; then
      _fo_total=$(( $(wc -l <"$_fo_log" 2>/dev/null) + 0 ))
      if [ "$_fo_total" -ge "$_fo_n" ]; then
        sed -n "${_fo_n},${_fo_total}p" "$_fo_log"
        _fo_n=$((_fo_total + 1))
      fi
    fi
    if [ -f "$_fo_rc" ]; then
      # The last line is a marker install.sh on the host reads the status from.
      _fo_status=$(cat "$_fo_rc" 2>/dev/null)
      echo "RUN_STATUS=${_fo_status:-1}"
      return "${_fo_status:-1}"
    fi
    if [ "$(znk_now)" -ge "$_fo_end" ]; then
      warn "gave up waiting for run $1"
      return 1
    fi
    sleep 1
  done
}

repair_worker() {
  if [ -z "$ZNK_RUN_ID" ]; then ZNK_RUN_ID=adhoc-$$; fi
  _wk_rc=$ZNK_RUN_DIR/$ZNK_RUN_ID.rc
  if ! znk_lock_acquire repair; then
    log "another repair is running; this one steps aside"
    echo 5 >"$_wk_rc.tmp" 2>/dev/null && mv -f "$_wk_rc.tmp" "$_wk_rc"
    exit 5
  fi
  trap 'znk_lock_release repair; echo $? >"$_wk_rc.tmp" 2>/dev/null; mv -f "$_wk_rc.tmp" "$_wk_rc" 2>/dev/null' EXIT
  log "run $ZNK_RUN_ID starts (pid $$)"
  case $ZNK_CMD in
    bringup) REPAIR_FRESH=1; repair_run ;;
    softreboot) repair_softreboot ;;
    *) repair_run ;;
  esac
  _wk_status=$?
  log "run $ZNK_RUN_ID ends with status $_wk_status"
  exit "$_wk_status"
}

znk_dispatch() {
  if [ "$(id -u)" != 0 ]; then echo "znkeeper: $ZNK_CMD has to run as root" >&2; exit 2; fi
  if [ "$ZNK_CMD" = ensure ]; then
    if [ "$CFG_AUTO_REPAIR" != 1 ]; then exit 0; fi
    _m_auto=1
    _m_detach=1
    _m_yes=1
  fi
  if [ "$ZNK_CMD" = softreboot ] && [ "$_m_yes" != 1 ]; then
    echo "znkeeper: softreboot closes every app; pass --yes to mean it" >&2
    exit 3
  fi
  if [ "$ZNK_DETACHED" = 1 ]; then
    REPAIR_ALLOW_RESTART=$_m_yes
    REPAIR_AUTO=$_m_auto
    repair_worker
  fi
  _di_args=
  if [ "$_m_yes" = 1 ]; then _di_args="$_di_args --yes"; fi
  if [ "$_m_auto" = 1 ]; then _di_args="$_di_args --auto"; fi
  # The flags are separate words on purpose.
  # shellcheck disable=SC2086
  _di_id=$(znk_spawn_run "$ZNK_CMD" $_di_args)
  if [ "$_m_detach" = 1 ]; then
    echo "RUN_ID=$_di_id"
    exit 0
  fi
  znk_follow_run "$_di_id"
  exit $?
}

# --- one-shot commands ------------------------------------------------------

znk_doctor() {
  health_collect
  health_report_plain
  _dc_ns=$(readlink /proc/self/ns/mnt 2>/dev/null)
  _dc_init=$(readlink /proc/1/ns/mnt 2>/dev/null)
  if [ -z "$_dc_init" ] || [ "$_dc_ns" = "$_dc_init" ]; then echo "MNT_NS=$_dc_ns (init's)"
  else echo "MNT_NS=$_dc_ns (init is in $_dc_init)"; fi
  echo "--- zygisk status ---"
  if [ -n "$ZG_TEXT" ]; then printf '%s\n' "$ZG_TEXT"; else echo "(no controller to ask: $ZG_KIND)"; fi
  echo "--- vector cli ---"
  if [ "$H_VD_N" = 1 ]; then vector_cli status 2>&1 | head -n 10; else echo "(daemon count: $H_VD_N)"; fi
  echo "--- rescue party ---"
  getprop | grep -E 'rescue_boot|disable_rescue' || echo "(no rescue properties)"
  echo "--- modules ---"
  for _dc_d in "$ZNK_MODULES"/*/; do
    _dc_s=enabled
    if [ -f "${_dc_d}disable" ]; then _dc_s=disabled; fi
    if [ -f "${_dc_d}remove" ]; then _dc_s="$_dc_s,remove"; fi
    if [ -f "${_dc_d}update" ]; then _dc_s="$_dc_s,update pending"; fi
    _dc_v=$(sed -n 's/^version=//p' "${_dc_d}module.prop" 2>/dev/null | head -n 1)
    _dc_id=${_dc_d%/}; _dc_id=${_dc_id##*/}
    echo "$_dc_id: $_dc_s${_dc_v:+ ($_dc_v)}"
  done
  echo "--- last Vector daemon / system_server lines ---"
  # Newest first is the point, and find cannot sort.
  # shellcheck disable=SC2012
  _dc_logs=$(ls -t "$VEC_LOGDIR"/verbose_*.log 2>/dev/null | head -n 2)
  if [ -n "$_dc_logs" ]; then
    # shellcheck disable=SC2086
    grep -h -a -E '[VDIWE]/(VectorDaemon|VectorNative|VectorZygiskBridge|VectorNativeDaemon|VectorDex2Oat)[^a-zA-Z]*\]' $_dc_logs 2>/dev/null | tail -n 40 | cut -c1-220
  else
    echo "(no Vector logs)"
  fi
}

znk_enable() {
  zygisk_detect
  vector_detect
  for _en_d in "$ZG_DIR" "$VEC_DIR"; do
    if [ -z "$_en_d" ]; then continue; fi
    if [ -f "$_en_d/disable" ] || [ -f "$_en_d/remove" ]; then
      log "enabling ${_en_d##*/}"
      backend_module_enable "${_en_d##*/}"
    fi
  done
  echo "Then: znkeeper repair --yes"
}

znk_pre_softreboot() {
  H_SS_PID=$(pidof system_server 2>/dev/null)
  H_SS_PID=${H_SS_PID%% *}
  softreboot_prepare
  return 0
}

# The manager's Action button. Whatever closes apps has to run in the
# background: the manager is an app, and it closes with the rest.
znk_action() {
  health_collect
  health_report
  case $H_VERDICT in
    HEALTHY) echo "Nothing to do."; return 0 ;;
    NO_ROOT | NO_FRAMEWORK | DISABLED | NO_SYSTEM_SERVER | PENDING) health_advise; return 2 ;;
  esac
  if [ "$H_VERDICT" = BROKEN_DAEMON ]; then
    repair_level1
    health_collect
    health_report
    if [ "$H_VERDICT" = HEALTHY ]; then echo "Fixed; nothing was closed."; return 0; fi
  fi
  if [ "$CFG_AUTO_REPAIR" != 1 ]; then health_advise; return 2; fi
  echo "The framework is not active. Fixing it means restarting system_server: every app closes"
  echo "for about a minute (no reboot, root stays). This window closes with them -"
  echo "tap Action again afterwards to see the result."
  znk_spawn_run repair --yes >/dev/null
  return 0
}

# --- entry ------------------------------------------------------------------

znk_main() {
  ZNK_CMD=${1:-help}
  _m_yes=0
  _m_auto=0
  _m_detach=0
  _m_plain=0
  _m_n=
  if [ $# -gt 0 ]; then shift; fi
  while [ $# -gt 0 ]; do
    case $1 in
      --yes | -y) _m_yes=1 ;;
      --auto) _m_auto=1 ;;
      --detach) _m_detach=1 ;;
      --plain | -p) _m_plain=1 ;;
      [0-9]*) _m_n=$1 ;;
      *) echo "znkeeper: unknown argument $1" >&2; znk_usage >&2; exit 6 ;;
    esac
    shift
  done

  case $ZNK_CMD in
    status)
      health_collect
      if [ "$_m_plain" = 1 ]; then health_report_plain; else health_report; fi
      health_exit_code ;;
    doctor) znk_doctor ;;
    journal) if [ -f "$ZNK_JOURNAL" ]; then tail -n "${_m_n:-30}" "$ZNK_JOURNAL"; else echo "(no journal yet)"; fi ;;
    enable) znk_enable ;;
    pre-softreboot) znk_pre_softreboot ;;
    watch-start) znk_watch_start ;;
    watch) watch_loop ;;
    action) znk_action ;;
    result)
      _rs_id=${_m_n:-$(cat "$ZNK_RUN_DIR/LATEST" 2>/dev/null)}
      if [ -z "$_rs_id" ]; then echo "znkeeper: no run to follow" >&2; exit 6; fi
      znk_follow_run "$_rs_id" ;;
    repair | bringup | softreboot | ensure) znk_dispatch ;;
    help | -h | --help) znk_usage ;;
    *) echo "znkeeper: unknown command $ZNK_CMD" >&2; znk_usage >&2; exit 6 ;;
  esac
}

znk_init
backend_detect
znk_enter_init_ns "$@"
znk_main "$@"
