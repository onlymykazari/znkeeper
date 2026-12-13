#!/system/bin/sh
# lib/vector.sh - the Vector framework (JingMatrix/Vector).
#
# It installs to /data/adb/modules/zygisk_vector: the Zygisk module in
# zygisk/, a daemon started by service.sh (app_process running daemon.apk),
# a root-only CLI over /data/adb/lspd/.cli_sock, and logs in /data/adb/lspd/log.
#
# VEC_* is filled here and read by the other lib files
# shellcheck disable=SC2034

VEC_DIR=
VEC_ID=
VEC_VER=
VEC_LOGDIR=/data/adb/lspd/log
# "vectord" is the nice-name the daemon gives itself; until it does, its
# cmdline still carries the class name.
VEC_DAEMON_RE='^vectord|org\.matrix\.vector\.daemon\.VectorDaemon'

vector_detect() {
  VEC_DIR=
  VEC_ID=
  VEC_VER=
  if [ -f "$ZNK_MODULES/zygisk_vector/module.prop" ]; then
    VEC_DIR=$ZNK_MODULES/zygisk_vector
  else
    for _vd in "$ZNK_MODULES"/*/; do
      if [ -d "${_vd}zygisk" ] && [ -f "${_vd}daemon.apk" ]; then VEC_DIR=${_vd%/}; break; fi
    done
  fi
  if [ -n "$VEC_DIR" ]; then
    VEC_ID=${VEC_DIR##*/}
    VEC_VER=$(sed -n 's/^version=//p' "$VEC_DIR/module.prop" 2>/dev/null | head -n 1)
  fi
}

vector_is_enabled() {
  [ -n "$VEC_DIR" ] && [ ! -f "$VEC_DIR/disable" ] && [ ! -f "$VEC_DIR/remove" ]
}

vector_daemon_pids() {
  # The daemon forks short-lived helpers that share its cmdline. A candidate
  # whose parent is also a candidate is one of those, not a daemon.
  _vp_all=$(znk_pids "$VEC_DAEMON_RE")
  _vp_out=
  for _vp_p in $_vp_all; do
    _vp_pp=$(znk_pid_ppid "$_vp_p")
    if [ -n "$_vp_pp" ]; then
      case " $_vp_all " in
        *" $_vp_pp "*) continue ;;
      esac
    fi
    _vp_out="$_vp_out $_vp_p"
  done
  # a list of pids
  # shellcheck disable=SC2086
  echo $_vp_out
}

# "Successfully injected Vector IPC binder for applications." is the daemon
# reporting to system_server after a system_server start. A daemon that has
# not said it since it started is up but not connected.
vector_daemon_linked() {  # PID -> yes | no | unknown
  _vl_any=0
  _vl_hits=no
  # Newest first is the point, and find cannot sort.
  # shellcheck disable=SC2012
  for _vl_f in $(ls -t "$VEC_LOGDIR"/verbose_*.log 2>/dev/null | head -n 2); do
    _vl_any=1
    if grep -a -q -E "^[^]]* +0: +$1: +[0-9]+ [VDIWE]/VectorDaemon +\] Successfully injected Vector IPC binder" "$_vl_f" 2>/dev/null; then
      _vl_hits=yes
      break
    fi
  done
  if [ "$_vl_any" = 0 ]; then echo unknown; else echo "$_vl_hits"; fi
}

# Whether this daemon was started with its own system_server restarts turned
# off. The arguments cannot be read back - the daemon renames itself to
# "vectord" and the cmdline goes with them - so the pid znkeeper started is
# remembered instead.
vector_daemon_is_managed() {
  [ "$(cat "$ZNK_DATA/vector_daemon.pid" 2>/dev/null)" = "$1" ]
}

vector_cli() { timeout 25 sh "$VEC_DIR/cli" "$@" 2>/dev/null; }

vector_daemon_ready() {
  _vr_p=$(vector_daemon_pids)
  if [ "$(znk_count "$_vr_p")" = 1 ] && vector_cli status >/dev/null 2>&1; then return 0; fi
  return 1
}

# The daemon and the CLI are both app_process. When that does not start at all,
# waiting for the daemon can only end in a timeout, so it is asked first and
# the linker's complaint is passed on.
vector_app_process_starts() {
  _va_out=$(timeout 25 sh "$VEC_DIR/cli" status 2>&1 | head -n 1)
  case $_va_out in
    *'CANNOT LINK EXECUTABLE'*)
      warn "app_process does not start from here, so neither will the Vector daemon: $_va_out"
      return 1 ;;
  esac
  return 0
}

vector_daemon_start() {
  # service.sh starts the daemon with up to three system_server restarts of
  # its own, and those skip the rescue counter. Vector takes the last value
  # it is given, so this turns them off and leaves restarting to repair.sh.
  # The daemon itself logs to /data/adb/lspd/log; what lands here is what the
  # two scripts around it have to say, so a start that dies on the way leaves
  # a line behind.
  : >"$ZNK_DATA/vector_daemon.out" 2>/dev/null
  backend_spawn_script "$ZNK_DATA/vector_daemon.out" "$VEC_DIR/service.sh" --system-server-max-retry=0
}

vector_daemon_stop_all() {
  _vs_p=$(vector_daemon_pids)
  if [ -n "$_vs_p" ]; then
    log "stopping Vector daemon $_vs_p"
    znk_kill_all "$_vs_p" || warn "the Vector daemon would not die"
  fi
  return 0
}

# vector_daemon_ensure_single [managed]
# Exactly one daemon, answering. "managed" additionally restarts a daemon that
# was started some other way, so that nothing else restarts system_server
# behind this tool's back. Vector 2.2 cannot hold its own lock (issue #878),
# so there is never a moment where two are allowed to exist.
vector_daemon_ensure_single() {
  _ve_p=$(vector_daemon_pids)
  _ve_n=$(znk_count "$_ve_p")
  if [ "$_ve_n" = 1 ]; then
    _ve_ready=0
    if vector_daemon_ready; then _ve_ready=1
    elif znk_wait_for 20 "vector daemon ready" vector_daemon_ready; then _ve_ready=1
    fi
    # Up and answering, but not telling system_server about itself since it
    # started, means apps asking for the framework are handed a dead binder.
    # That is only a fault in the daemon while system_server has a framework.
    _ve_linked=yes
    if [ "$_ve_ready" = 1 ] && [ "$H_SS_VEC_MAPS" -gt 0 ]; then _ve_linked=$(vector_daemon_linked "$_ve_p"); fi
    if [ "${1:-}" = managed ] && ! vector_daemon_is_managed "$_ve_p"; then
      log "restarting the Vector daemon so that this tool owns the restarts"
    elif [ "$_ve_ready" = 1 ] && [ "$_ve_linked" != no ]; then
      log "Vector daemon ok (pid $_ve_p)"
      return 0
    else
      log "the Vector daemon (pid $_ve_p) is not answering or not connected to system_server; restarting it"
    fi
  elif [ "$_ve_n" -gt 1 ]; then
    log "$_ve_n Vector daemons are running ($_ve_p); replacing them with one"
  else
    log "the Vector daemon is not running; starting it"
  fi
  if ! vector_app_process_starts; then return 1; fi
  vector_daemon_stop_all
  vector_daemon_start
  if ! znk_wait_for 40 "vector daemon ready" vector_daemon_ready; then
    warn "the Vector daemon did not come up"
    return 1
  fi
  _ve_p=$(vector_daemon_pids)
  echo "$_ve_p" >"$ZNK_DATA/vector_daemon.pid" 2>/dev/null
  log "Vector daemon ready (pid $_ve_p)"
  return 0
}
