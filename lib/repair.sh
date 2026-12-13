#!/system/bin/sh
# lib/repair.sh - what to do about a broken framework, least disruptive first.
#
#   daemon   start exactly one Vector daemon. Nothing is closed.
#   zygote   restart the primary zygote, so that system_server is forked again
#            from a zygote that carries the module. The daemons stay up and
#            attach to the new system_server by themselves.
#   stage    replay the root solution's boot stages (KernelSU's soft-reboot).
#
# A real reboot is never issued: on a temporary-root device it costs the root.

REPAIR_ALLOW_RESTART=0
REPAIR_AUTO=0
REPAIR_FRESH=0
R_RESTARTS=0
R_AUTO_TAKEN=0

# --- soft reboot in progress ------------------------------------------------
# While a soft reboot is under way the watchdog must keep its hands off:
# between the old daemons being stopped and the old system_server going down,
# "framework present, daemon gone" is true and means nothing. The hold names
# that system_server; it lapses once that one is gone, or after five minutes.

softreboot_hold() {
  echo "${H_SS_PID:-} $(znk_now)" >"$ZNK_FLAGS/softreboot.hold" 2>/dev/null
}

softreboot_hold_active() {
  _sh=$(cat "$ZNK_FLAGS/softreboot.hold" 2>/dev/null)
  if [ -z "$_sh" ]; then return 1; fi
  _sh_pid=${_sh%% *}
  _sh_t=${_sh##* }
  if [ "$_sh_pid" != "${H_SS_PID:-}" ] || [ $(( $(znk_now) - ${_sh_t:-0} )) -gt 300 ]; then
    rm -f "$ZNK_FLAGS/softreboot.hold" 2>/dev/null
    return 1
  fi
  return 0
}

# Everything a soft reboot has to be preceded by, whoever asked for it.
softreboot_prepare() {
  softreboot_hold
  # The replayed service.sh starts a daemon of its own. Two of them forward
  # every transaction to each other until both die (Vector issue #878).
  vector_daemon_stop_all
  znk_rescue_reset
}

# --- SELinux ----------------------------------------------------------------
# The rules live in the kernel, so a real reboot drops them. Zygisk Next and
# Vector keep theirs in sepolicy.rule and their boot stages re-apply it; on a
# temporary-root device there is no boot stage, so it is done here, once per
# kernel boot (the stamp carries the boot id).

sepolicy_ensure() {
  _se_files=
  if [ -n "$ZG_DIR" ] && [ -f "$ZG_DIR/sepolicy.rule" ]; then _se_files="$_se_files $ZG_DIR/sepolicy.rule"; fi
  if [ -n "$VEC_DIR" ] && [ -f "$VEC_DIR/sepolicy.rule" ]; then _se_files="$_se_files $VEC_DIR/sepolicy.rule"; fi
  if [ -z "$_se_files" ]; then return 0; fi
  _se_sum=$( { znk_boot_id; for _se_f in $_se_files; do cksum <"$_se_f"; done; } | cksum)
  for _se_old in "$ZNK_FLAGS"/sepolicy.*; do
    if [ "$_se_old" != "$ZNK_FLAGS/sepolicy.$_se_sum" ]; then rm -f "$_se_old" 2>/dev/null; fi
  done
  if [ -f "$ZNK_FLAGS/sepolicy.$_se_sum" ]; then
    log "SELinux rules were already applied in this boot"
    return 0
  fi
  for _se_f in $_se_files; do
    backend_apply_sepolicy "$_se_f" >>"$ZNK_DATA/sepolicy.log" 2>&1
    _se_rc=$?
    # A non-zero status is mostly KernelSU reporting rules that already exist.
    log "applied $(basename "$(dirname "$_se_f")") SELinux rules (status $_se_rc)"
  done
  znk_stamp >"$ZNK_FLAGS/sepolicy.$_se_sum" 2>/dev/null
  return 0
}

# --- waiting ----------------------------------------------------------------

# 0 once the verdict says something final. HEALTHY is final at once; a fault
# only counts once system_server has had its CFG_BOOT_SETTLE seconds.
repair_wait_settled() {
  _ws_end=$(( $(znk_now) + CFG_RESTART_TIMEOUT ))
  while [ "$H_VERDICT" = PENDING ]; do
    if [ "$(znk_now)" -ge "$_ws_end" ]; then return 1; fi
    sleep 3
    health_collect
  done
  return 0
}

# wait_new_system_server OLD_PID: 0 once a new system_server is up and the
# system reports boot completed; 1 otherwise, with H_UNSTABLE=1 when it died
# again or never came. Needs sys.boot_completed reset to 0 beforehand.
wait_new_system_server() {
  _wn_t0=$(znk_now)
  _wn_new=
  H_UNSTABLE=0
  while [ $(( $(znk_now) - _wn_t0 )) -lt "$CFG_RESTART_TIMEOUT" ]; do
    sleep 2
    _wn_ss=$(pidof system_server 2>/dev/null)
    _wn_ss=${_wn_ss%% *}
    if [ -n "$_wn_ss" ] && [ "$_wn_ss" != "$1" ]; then
      if [ -z "$_wn_new" ]; then
        _wn_new=$_wn_ss
      elif [ "$_wn_ss" != "$_wn_new" ]; then
        H_UNSTABLE=1 # it died again, and not because of us
        break
      fi
      if [ "$(getprop sys.boot_completed)" = 1 ]; then break; fi
    fi
  done
  if [ -z "$_wn_new" ]; then
    H_UNSTABLE=1
    warn "no new system_server within ${CFG_RESTART_TIMEOUT}s"
    return 1
  fi
  if [ "$H_UNSTABLE" = 1 ]; then
    warn "system_server did not stay up"
    return 1
  fi
  if [ "$(getprop sys.boot_completed)" != 1 ]; then
    H_UNSTABLE=1
    warn "the system did not finish booting within ${CFG_RESTART_TIMEOUT}s"
    return 1
  fi
  log "system_server is back (pid $_wn_new, $(( $(znk_now) - _wn_t0 ))s)"
  return 0
}

# --- levels -----------------------------------------------------------------

# repair_level1 [managed]: everything short of restarting zygote. Returns 1
# when there is no Zygisk daemon, because a zygote restarted without one
# comes back un-injected - worse than it is now.
repair_level1() {
  if ! zygisk_ensure_daemon; then
    warn "leaving zygote alone: without a Zygisk daemon it would come back un-injected"
    return 1
  fi
  vector_daemon_ensure_single "$@"
}

# init service of the zygote system_server is forked from. It is called
# "zygote" on every Android, 64-bit-only or not.
primary_zygote_service() {
  if [ "$(getprop init.svc.zygote)" = running ]; then echo zygote; return 0; fi
  getprop 2>/dev/null | sed -n 's/^\[init\.svc\.\(zygote[0-9_]*\)\]: \[running\]$/\1/p' | head -n 1 | grep .
}

repair_restart_zygote() {
  _rz_svc=$(primary_zygote_service)
  if [ -z "$_rz_svc" ]; then warn "no running zygote init service found"; return 2; fi
  znk_rescue_reset
  # ksud's soft reboot does the same: boot_completed going back to 0 and then
  # to 1 is the one signal that the new system_server really finished starting.
  _rz_bc=0
  if setprop sys.boot_completed 0 2>/dev/null && [ "$(getprop sys.boot_completed)" = 0 ]; then _rz_bc=1; fi
  log "restarting $_rz_svc (system_server $H_SS_PID); every app closes for about a minute"
  if ! setprop "ctl.restart" "$_rz_svc"; then
    warn "ctl.restart $_rz_svc was refused"
    if [ "$_rz_bc" = 1 ]; then setprop sys.boot_completed 1; fi
    return 2
  fi
  if ! wait_new_system_server "$H_SS_PID"; then
    if [ "$_rz_bc" = 1 ] && [ "$(pidof system_server 2>/dev/null)" = "$H_SS_PID" ]; then setprop sys.boot_completed 1; fi
    return 1
  fi
  sleep 3 # the last services of boot
  health_collect
  return 0
}

repair_replay_stages() {
  log "last resort: replaying the $(backend_name) boot stages (a full soft reboot; every app closes)"
  softreboot_prepare
  backend_stage_replay
  if ! wait_new_system_server "$H_SS_PID"; then return 1; fi
  sleep 5
  health_collect
  return 0
}

# --- budget -----------------------------------------------------------------
# Automatic restarts are bounded twice over: so many failed attempts in a row
# (any success resets it), and so far apart. A repair asked for by hand has
# its own fixed count and needs none of this.

# The count of failed automatic restarts in a row, kept per kernel boot. A
# real reboot ends the episode - and on a temporary-root device it ends the
# root as well - so a failure from before it must not keep the first repair
# after the device has been rooted again from ever starting.
auto_streak_get() {
  znk_num "$(cat "$ZNK_FLAGS/auto_streak.$ZNK_BOOT_ID" 2>/dev/null)" 0
}

auto_streak_set() {  # auto_streak_set N
  for _as_f in "$ZNK_FLAGS"/auto_streak.*; do
    if [ "$_as_f" != "$ZNK_FLAGS/auto_streak.$ZNK_BOOT_ID" ]; then rm -f "$_as_f" 2>/dev/null; fi
  done
  rm -f "$ZNK_FLAGS/auto_streak" 2>/dev/null
  echo "$1" >"$ZNK_FLAGS/auto_streak.$ZNK_BOOT_ID" 2>/dev/null
  return 0
}

# repair_auto_allowed: would an automatic restart be granted right now? It
# only asks - repair_take_budget is what consumes - and leaves the reason in
# _aa_why when the answer is no.
repair_auto_allowed() {
  _aa_why=
  if [ "$CFG_AUTO_ZYGOTE_RESTART" != 1 ]; then
    _aa_why="automatic repair is not allowed to close apps (AUTO_ZYGOTE_RESTART=0)"
    return 1
  fi
  _aa_streak=$(auto_streak_get)
  _aa_last=$(znk_num "$(cat "$ZNK_FLAGS/auto_last" 2>/dev/null)" 0)
  if [ "$_aa_streak" -ge "$CFG_AUTO_RESTART_MAX" ]; then
    _aa_why="the last automatic restart ended with the framework still broken"
    return 1
  fi
  if [ $(( $(znk_now) - _aa_last )) -lt "$CFG_AUTO_MIN_GAP" ]; then
    _aa_why="the last automatic restart was less than ${CFG_AUTO_MIN_GAP}s ago"
    return 1
  fi
  return 0
}

repair_take_budget() {
  if [ "$R_RESTARTS" -ge "$CFG_MAX_RESTARTS" ]; then return 1; fi
  if [ "$REPAIR_AUTO" != 1 ]; then R_RESTARTS=$((R_RESTARTS + 1)); return 0; fi
  if ! repair_auto_allowed; then
    log "no automatic restart now: $_aa_why. Run 'znkeeper repair --yes' by hand"
    return 1
  fi
  znk_now >"$ZNK_FLAGS/auto_last" 2>/dev/null
  R_AUTO_TAKEN=1
  R_RESTARTS=$((R_RESTARTS + 1))
  return 0
}

# repair_auto_result ok|fail: a failed automatic restart counts against the
# next one; any success, automatic or not, clears the count.
repair_auto_result() {
  _br_streak=$(auto_streak_get)
  if [ "$1" = ok ]; then
    if [ "$_br_streak" = 0 ]; then return 0; fi
    _br_streak=0
  else
    if [ "$R_AUTO_TAKEN" != 1 ]; then return 0; fi
    _br_streak=$((_br_streak + 1))
  fi
  auto_streak_set "$_br_streak"
  return 0
}

# --- the whole thing --------------------------------------------------------

repair_run() {
  R_RESTARTS=0
  R_AUTO_TAKEN=0
  # Before anything reads ZG_DIR, VEC_DIR or BACKEND - sepolicy_ensure does.
  backend_detect
  zygisk_detect
  vector_detect
  log "repair start: root=$(backend_name), automatic=$REPAIR_AUTO, may restart=$REPAIR_ALLOW_RESTART, fresh root=$REPAIR_FRESH"
  if [ "$REPAIR_FRESH" = 1 ]; then sepolicy_ensure; fi

  health_collect
  if ! repair_wait_settled; then
    warn "system_server did not settle within ${CFG_RESTART_TIMEOUT}s; leaving it alone"
    health_report
    return 4
  fi
  health_report
  case $H_VERDICT in
    HEALTHY) log "the framework is healthy; nothing to do"; return 0 ;;
    NO_ROOT | NO_FRAMEWORK | DISABLED | NO_SYSTEM_SERVER) health_advise; return 2 ;;
  esac

  repair_level1
  health_collect
  if [ "$H_VERDICT" = HEALTHY ]; then
    health_report
    log "fixed without closing anything"
    return 0
  fi

  if [ "$REPAIR_ALLOW_RESTART" != 1 ]; then
    health_advise
    log "nothing else can be done without closing apps; rerun with --yes to allow it"
    return 3
  fi

  while repair_take_budget; do
    if ! repair_level1 managed; then break; fi
    repair_restart_zygote
    repair_wait_settled || true
    if [ "$H_VERDICT" = HEALTHY ] || [ "$H_UNSTABLE" = 1 ]; then break; fi
  done

  if [ "$H_VERDICT" = HEALTHY ]; then
    health_report
    repair_auto_result ok
    log "fixed ($R_RESTARTS system_server restart(s))"
    return 0
  fi

  # Replaying the boot stages runs every module's scripts and applies pending
  # module updates: not something to do to someone who only tapped "Action".
  if [ "$CFG_ALLOW_REPLAY" = 1 ] && [ "$REPAIR_AUTO" != 1 ] && [ "$H_UNSTABLE" != 1 ]; then
    repair_replay_stages
    repair_wait_settled || true
    if [ "$H_VERDICT" = HEALTHY ]; then
      health_report
      log "fixed by replaying the boot stages"
      return 0
    fi
  fi

  health_report
  health_advise
  repair_auto_result fail
  log "the framework is still not up"
  return 1
}

# `znkeeper softreboot`: the user asked for the soft reboot itself, so it is
# done the safe way and what comes out of it is checked.
repair_softreboot() {
  log "soft reboot through $(backend_name); every app closes for about a minute"
  health_collect
  softreboot_prepare
  backend_stage_replay
  wait_new_system_server "$H_SS_PID" || true
  health_collect
  repair_wait_settled || true
  if [ "$H_VERDICT" = HEALTHY ]; then
    health_report
    log "the framework came up from the soft reboot"
    return 0
  fi
  log "the framework did not come up from the soft reboot; repairing"
  REPAIR_AUTO=0
  repair_run
}
