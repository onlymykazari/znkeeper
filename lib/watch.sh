#!/system/bin/sh
# lib/watch.sh - the watchdog.
#
# A quiet loop that restarts a daemon that died, and - once, never in a
# loop - asks for a system_server restart when the framework is not in it.
# It only ever *closes* apps through repair.sh's own budget, it keeps still
# while a soft reboot is under way or a boot is still settling, and with
# AUTO_REPAIR=0 it only reports.

WATCH_LAST=
WATCH_NOTED=0
WATCH_SPAWN_AT=0
WATCH_LEVEL1_AT=0

watch_tick() {
  health_collect light
  if [ "$H_VERDICT" != "$WATCH_LAST" ]; then
    log "watchdog: ${WATCH_LAST:-start} -> $H_VERDICT"
    WATCH_LAST=$H_VERDICT
    WATCH_NOTED=0
    WATCH_LEVEL1_AT=0
  fi
  case $H_VERDICT in
    HEALTHY)
      # Nothing is written while things stay healthy: this runs every few seconds forever.
      if [ "$(auto_streak_get)" != 0 ]; then auto_streak_set 0; fi
      return 0 ;;
    PENDING | NO_ROOT | NO_FRAMEWORK | DISABLED | NO_SYSTEM_SERVER) return 0 ;;
  esac
  if softreboot_hold_active; then return 0; fi
  if znk_lock_held repair; then return 0; fi

  if [ "$H_VERDICT" = BROKEN_DAEMON ]; then
    if [ "$CFG_AUTO_REPAIR" != 1 ]; then
      if [ "$WATCH_NOTED" != 1 ]; then
        log "watchdog: $H_REASON; not acting: automatic repair is off (AUTO_REPAIR=0)"
        WATCH_NOTED=1
      fi
      return 0
    fi
    # Starting a daemon closes nothing, so it is simply done - but a daemon
    # that will not come up is not started again on every tick: each try gets
    # AUTO_MIN_GAP seconds.
    if [ "$WATCH_LEVEL1_AT" != 0 ] && [ $(( $(znk_now) - WATCH_LEVEL1_AT )) -lt "$CFG_AUTO_MIN_GAP" ]; then return 0; fi
    WATCH_LEVEL1_AT=$(znk_now)
    log "watchdog: $H_REASON; restarting the daemon"
    vector_daemon_ensure_single
    health_collect light
    log "watchdog: now $H_VERDICT"
    WATCH_LAST=$H_VERDICT
    return 0
  fi

  # system_server has to start again. Ask first whether that would even be
  # granted: spawning a repair regardless would kill and restart the daemon
  # every tick for nothing. Say why once per fault, not every tick.
  _wt_why=
  # _aa_why is left behind by repair_auto_allowed.
  # shellcheck disable=SC2154
  if [ "$CFG_AUTO_REPAIR" != 1 ]; then _wt_why="automatic repair is off (AUTO_REPAIR=0)"
  elif ! repair_auto_allowed; then _wt_why=$_aa_why
  elif [ $(( $(znk_now) - WATCH_SPAWN_AT )) -lt "$CFG_AUTO_MIN_GAP" ]; then
    _wt_why="the last automatic repair was started less than ${CFG_AUTO_MIN_GAP}s ago"
  fi
  if [ -n "$_wt_why" ]; then
    if [ "$WATCH_NOTED" != 1 ]; then
      log "watchdog: $H_REASON; not acting: $_wt_why. Run 'znkeeper repair --yes' by hand"
      WATCH_NOTED=1
    fi
    return 0
  fi
  log "watchdog: $H_REASON; starting an automatic repair"
  WATCH_SPAWN_AT=$(znk_now)
  znk_spawn_run repair --yes --auto >/dev/null
  return 0
}

watch_loop() {
  # One is enough: a replayed service.sh finds this lock and walks away.
  if ! znk_lock_acquire watch; then exit 0; fi
  trap 'znk_lock_release watch' EXIT
  echo $$ >"$ZNK_DATA/watch.pid" 2>/dev/null
  log "watchdog running (pid $$, every ${CFG_WATCH_INTERVAL}s)"
  while :; do
    sleep "$CFG_WATCH_INTERVAL"
    watch_tick
  done
}

znk_watch_start() {
  if [ "$CFG_WATCHDOG" != 1 ]; then return 0; fi
  if znk_lock_held watch; then return 0; fi
  znk_spawn "$ZNK_DATA/watch.log" /system/bin/sh "$ZNK_SELF_FULL" watch
  return 0
}
