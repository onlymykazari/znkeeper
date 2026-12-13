#!/system/bin/sh
# lib/health.sh - what state is the framework in.
#
# Vector injects system_server exactly once, while it is being forked from the
# primary zygote. If that handshake fails the system_server carries on without
# Xposed and nothing ever retries it, so "is the framework there" is asked of
# the system_server itself:
#
#   healthy   its memory map holds Vector's zygisk library. The module is
#             only kept loaded when the handshake succeeded; on failure it
#             lets Zygisk unload it.
#   broken    no mapping: zygote was not injected, or the daemon was missing
#             or dying at the handshake.
#
# A missing daemon on its own is a lesser fault: apps already running keep
# their hooks, and starting one closes nothing.
#
# H_* is filled here and read by the other lib files
# shellcheck disable=SC2034,SC2153

H_BACKEND=
H_ZYGOTES=
H_ZG_KIND=
H_ZG_DAEMON_N=0
H_VEC_ID=
H_VEC_VER=
H_VD_N=0
H_VD_CLI=skipped
H_VD_LINKED=unknown
H_SS_PID=
H_SS_AGE=0
H_SS_VEC_MAPS=0
H_PRIMARY_PID=
H_PRIMARY_NAME=
H_PRIMARY_OK=0
H_BOOT_COMPLETED=
H_VERDICT=UNKNOWN
H_REASON=
H_UNSTABLE=0

health_collect() {  # health_collect [light] : light skips the Vector CLI, for the watchdog
  backend_detect
  zygisk_detect
  vector_detect
  H_BACKEND=$BACKEND
  H_ZG_KIND=$ZG_KIND
  H_ZG_DAEMON_N=0
  H_VEC_ID=$VEC_ID
  H_VEC_VER=$VEC_VER
  H_BOOT_COMPLETED=$(getprop sys.boot_completed)

  zygisk_status || true
  zygisk_daemon_refresh
  H_ZG_DAEMON_N=$ZG_DAEMON_N

  H_VD_PIDS=$(vector_daemon_pids)
  H_VD_N=$(znk_count "$H_VD_PIDS")
  H_VD_CLI=skipped
  H_VD_LINKED=unknown
  if [ "${1:-}" != light ] && [ "$H_VD_N" = 1 ]; then
    if vector_cli status >/dev/null 2>&1; then H_VD_CLI=ok; else H_VD_CLI=fail; fi
    H_VD_LINKED=$(vector_daemon_linked "$H_VD_PIDS")
  fi

  H_SS_PID=$(pidof system_server 2>/dev/null)
  H_SS_PID=${H_SS_PID%% *}
  H_SS_AGE=0
  H_SS_VEC_MAPS=0
  H_ZYGOTES=
  H_PRIMARY_PID=
  H_PRIMARY_NAME=
  H_PRIMARY_OK=0
  H_SS_PARENT=
  if [ -n "$H_SS_PID" ]; then
    H_SS_PARENT=$(znk_pid_ppid "$H_SS_PID")
    H_SS_AGE=$(znk_pid_age "$H_SS_PID")
    if [ -n "$VEC_DIR" ]; then
      H_SS_VEC_MAPS=$(grep -c -F "$VEC_DIR/zygisk/" "/proc/$H_SS_PID/maps" 2>/dev/null)
      H_SS_VEC_MAPS=${H_SS_VEC_MAPS:-0}
    fi
  fi

  # A real zygote runs app_process as root straight from init. That leaves out
  # app zygotes (not targets) and vendor extras that merely borrow the name,
  # such as OPPO's 32-bit translator "zygote_tango".
  for _hz_p in $(znk_pids '^zygote'); do
    _hz_exe=$(znk_pid_exe "$_hz_p")
    _hz_exe=${_hz_exe##*/}
    case $_hz_exe in
      app_process | app_process64) ;;
      *) continue ;;
    esac
    if [ "$(znk_pid_uid "$_hz_p")" != 0 ]; then continue; fi
    _hz_name=$(znk_pid_arg0 "$_hz_p")
    _hz_name=${_hz_name:-$_hz_exe}
    _hz_vec=0
    if [ -n "$VEC_DIR" ]; then
      _hz_vec=$(grep -c -F "$VEC_DIR/zygisk/" "/proc/$_hz_p/maps" 2>/dev/null)
      _hz_vec=${_hz_vec:-0}
    fi
    _hz_inj=0
    if zygisk_is_injected "$_hz_p"; then _hz_inj=1; fi
    H_ZYGOTES="$H_ZYGOTES $_hz_p:$_hz_name:$_hz_inj:$_hz_vec"
    if [ "$_hz_p" = "$H_SS_PARENT" ]; then
      H_PRIMARY_PID=$_hz_p
      H_PRIMARY_NAME=$_hz_name
      if [ "$_hz_vec" -gt 0 ]; then H_PRIMARY_OK=1; fi
    fi
  done
  health_verdict
}

health_verdict() {
  H_VERDICT=UNKNOWN
  H_REASON=
  if [ "$(id -u)" != 0 ]; then H_VERDICT=NO_ROOT; H_REASON="not running as root"; return; fi
  if [ -z "$VEC_DIR" ]; then H_VERDICT=NO_FRAMEWORK; H_REASON="no Vector module under $ZNK_MODULES"; return; fi
  if ! vector_is_enabled; then H_VERDICT=DISABLED; H_REASON="the Vector module is disabled or marked for removal"; return; fi
  if [ -z "$H_SS_PID" ]; then H_VERDICT=NO_SYSTEM_SERVER; H_REASON="system_server is not running"; return; fi

  H_SS_OK=0
  if [ "$H_SS_VEC_MAPS" -gt 0 ]; then H_SS_OK=1; fi
  H_DAEMON_OK=0
  if [ "$H_VD_N" = 1 ] && [ "$H_VD_CLI" != fail ] && [ "$H_VD_LINKED" != no ]; then H_DAEMON_OK=1; fi

  if [ "$H_SS_OK$H_PRIMARY_OK" = 11 ] && [ "$H_DAEMON_OK" = 1 ]; then H_VERDICT=HEALTHY; return; fi

  # A system_server that is still starting has not had its chance yet: the
  # module is not in its maps yet, and the daemon that has to come up in
  # parallel has not linked yet.
  if [ "$H_SS_AGE" -lt "$CFG_BOOT_SETTLE" ] || [ "$H_BOOT_COMPLETED" != 1 ]; then
    H_VERDICT=PENDING
    return
  fi

  if [ "$H_SS_OK$H_PRIMARY_OK" = 11 ]; then
    H_VERDICT=BROKEN_DAEMON
    if [ "$H_VD_N" = 0 ]; then H_REASON="the framework is in system_server but the Vector daemon is gone"
    elif [ "$H_VD_N" -gt 1 ]; then H_REASON="$H_VD_N Vector daemons are running and will kill each other (Vector issue #878)"
    else H_REASON="the Vector daemon is up but not answering, or not connected to system_server"
    fi
    return
  fi

  H_VERDICT=BROKEN_SYSTEM_SERVER
  if [ "$H_PRIMARY_OK" = 0 ]; then
    H_REASON="zygote ${H_PRIMARY_NAME:-?} does not carry the Vector module, so system_server started without Xposed"
  else
    H_REASON="zygote is injected but system_server started without Xposed"
  fi
}

health_zygotes_text() {  # "zygote64[31362] zygisk+vector (primary), zygote64[31372] zygisk+vector, "
  for _ht_z in $H_ZYGOTES; do
    _ht_rest=${_ht_z#*:}
    _ht_pid=${_ht_z%%:*}
    _ht_name=${_ht_rest%%:*}
    _ht_rest=${_ht_rest#*:}
    _ht_inj=${_ht_rest%%:*}
    _ht_vec=${_ht_rest#*:}
    _ht_s=no-zygisk
    if [ "$_ht_inj" = 1 ]; then _ht_s=zygisk; fi
    if [ "$_ht_vec" -gt 0 ]; then _ht_s=zygisk+vector; fi
    if [ "$_ht_pid" = "$H_PRIMARY_PID" ]; then _ht_s="$_ht_s (primary)"; fi
    printf '%s[%s] %s, ' "$_ht_name" "$_ht_pid" "$_ht_s"
  done
  echo
}

health_report() {
  if [ "$H_VERDICT" = NO_ROOT ]; then
    echo "RESULT : NO_ROOT -- $H_REASON; run znkeeper through su"
    return
  fi
  echo "device : znkeeper $ZNK_VERSION on $(getprop ro.product.manufacturer) $(getprop ro.product.model), Android $(getprop ro.build.version.release) (SDK $(getprop ro.build.version.sdk)), root: $(backend_name)"
  echo "zygisk : ${H_ZG_KIND}${ZG_VER:+ $ZG_VER} | daemons: $H_ZG_DAEMON_N | $(health_zygotes_text)"
  echo "vector : ${H_VEC_VER:-not installed} | daemons: $H_VD_N (cli $H_VD_CLI, bridge $H_VD_LINKED) | system_server ${H_SS_PID:-none} age ${H_SS_AGE}s, framework maps: $H_SS_VEC_MAPS"
  echo "RESULT : $H_VERDICT${H_REASON:+ -- $H_REASON}"
}

# _hp_v is assigned through eval inside the loop.
# shellcheck disable=SC2154
health_report_plain() {  # KEY=VALUE, for scripts
  for _hp_k in BACKEND ZG_KIND ZG_DAEMON_N VEC_ID VEC_VER VD_N VD_CLI VD_LINKED SS_PID SS_AGE SS_VEC_MAPS PRIMARY_PID PRIMARY_OK BOOT_COMPLETED VERDICT; do
    eval "_hp_v=\$H_$_hp_k"
    echo "$_hp_k=$_hp_v"
  done
  echo "ZYGOTES=$H_ZYGOTES"
  echo "REASON=$H_REASON"
}

health_exit_code() {
  case $H_VERDICT in
    HEALTHY) return 0 ;;
    NO_ROOT | NO_FRAMEWORK | DISABLED) return 2 ;;
    *) return 1 ;;
  esac
}

health_advise() {
  case $H_VERDICT in
    NO_ROOT) echo "Run it as root: su -c \"sh $ZNK_SELF_FULL $ZNK_CMD\"" ;;
    NO_FRAMEWORK) echo "Install Vector (https://github.com/JingMatrix/Vector) first." ;;
    DISABLED) echo "'znkeeper enable' turns the Zygisk Next and Vector modules back on." ;;
    PENDING) echo "system_server is still starting; look again in a minute." ;;
    BROKEN_DAEMON) echo "'znkeeper repair' restarts the daemon; nothing is closed." ;;
    BROKEN_SYSTEM_SERVER)
      if [ "$H_PRIMARY_OK" = 0 ]; then
        # No Zygisk in the zygote at all: what a root taken after boot looks like.
        echo "'znkeeper bringup --yes' restarts system_server from a zygote that carries the modules (every app closes for about a minute; no reboot, root stays)."
      else
        echo "'znkeeper repair --yes' restarts system_server (every app closes for about a minute; no reboot, root stays)."
      fi ;;
  esac
}
