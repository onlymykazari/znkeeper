#!/system/bin/sh
# znkeeper - shared helpers.
#
# This runs under two shells: mksh (/system/bin/sh, from a terminal) and the
# root solution's busybox ash in standalone mode (module stage scripts, the
# KernelSU Action button). POSIX sh plus /proc and the toybox/busybox tools
# only. In particular: no `ps -o` (busybox rejects the column names) and no
# flock on an fd (toybox rejects it).
#
# The lib/*.sh files are sourced together by znkeeper.sh, so a variable set
# here is read there:
# shellcheck disable=SC2034

ZNK_VERSION=2.0
ZNK_DATA=/data/adb/znkeeper
ZNK_MODULES=/data/adb/modules
ZNK_JOURNAL=$ZNK_DATA/journal.log
ZNK_RUN_DIR=$ZNK_DATA/run
ZNK_FLAGS=$ZNK_DATA/flags
ZNK_LOCKS=$ZNK_DATA/locks

znk_stamp() { date '+%Y-%m-%d %H:%M:%S'; }
znk_now() { date +%s; }
znk_boot_id() { cat /proc/sys/kernel/random/boot_id 2>/dev/null; }

# log MESSAGE... : one line to the caller and to the journal.
log() {
  echo "[znkeeper] $*"
  znk_journal INFO "$*"
}

warn() {
  echo "[znkeeper] warning: $*"
  znk_journal WARN "$*"
}

znk_journal() {  # znk_journal LEVEL MESSAGE
  mkdir -p "$ZNK_DATA" 2>/dev/null
  echo "$(znk_stamp) $1 $2" >>"$ZNK_JOURNAL" 2>/dev/null || return 0
  _j_size=$(wc -c <"$ZNK_JOURNAL" 2>/dev/null)
  [ "$(( ${_j_size:-0} ))" -gt 262144 ] || return 0
  tail -n 400 "$ZNK_JOURNAL" >"$ZNK_JOURNAL.1" 2>/dev/null && mv -f "$ZNK_JOURNAL.1" "$ZNK_JOURNAL"
  return 0
}

# --- config -----------------------------------------------------------------
# Defaults are the second argument of znk_config below; /data/adb/znkeeper/config
# (KEY=VALUE lines) overrides them.

znk_config() {  # znk_config NAME DEFAULT -> value from the config file, else DEFAULT
  _c=$(sed -n "s/^$1=//p" "$ZNK_DATA/config" 2>/dev/null | tail -n 1)
  if [ -n "$_c" ]; then echo "$_c"; else echo "$2"; fi
}

znk_num() {  # znk_num VALUE DEFAULT -> VALUE if it is a non-negative integer, else DEFAULT
  case $1 in '' | *[!0-9]*) echo "$2" ;; *) echo "$1" ;; esac
}

znk_load_config() {
  CFG_WATCHDOG=$(znk_config WATCHDOG 1)                     # 0: service.sh does not start the watchdog
  CFG_WATCH_INTERVAL=$(znk_num "$(znk_config WATCH_INTERVAL 20)" 20)
  CFG_AUTO_REPAIR=$(znk_config AUTO_REPAIR 1)               # 0: hooks and watchdog only report
  CFG_AUTO_ZYGOTE_RESTART=$(znk_config AUTO_ZYGOTE_RESTART 1) # 0: automatic repair never closes apps
  CFG_AUTO_RESTART_MAX=$(znk_num "$(znk_config AUTO_RESTART_MAX 1)" 1) # failed automatic restarts in a row
  CFG_AUTO_MIN_GAP=$(znk_num "$(znk_config AUTO_MIN_GAP 120)" 120)     # seconds between automatic restarts
  CFG_MAX_RESTARTS=$(znk_num "$(znk_config MAX_RESTARTS 2)" 2)         # per `znkeeper repair --yes`
  CFG_ALLOW_REPLAY=$(znk_config ALLOW_REPLAY 1)             # 0: never fall back to a full soft reboot
  CFG_RESTART_TIMEOUT=$(znk_num "$(znk_config RESTART_TIMEOUT 180)" 180)
  CFG_BOOT_SETTLE=$(znk_num "$(znk_config BOOT_SETTLE 45)" 45)        # seconds before a start counts as failed
  CFG_FOLLOW_TIMEOUT=$(( CFG_RESTART_TIMEOUT * 3 + 240 ))
}

# The kernel boot this process belongs to. Nothing here survives a reboot, so
# it is read once: it keys what is true only until the next one.
ZNK_BOOT_ID=

znk_init() {
  umask 077
  mkdir -p "$ZNK_DATA" "$ZNK_RUN_DIR" "$ZNK_FLAGS" "$ZNK_LOCKS" 2>/dev/null
  znk_load_config
  ZNK_BOOT_ID=$(znk_boot_id)
}

# --- processes --------------------------------------------------------------

znk_count() {  # znk_count "WORDS..." -> number of words
  # The words are the point.
  # shellcheck disable=SC2086
  ( set -f; set -- $1; echo $# )
}

# znk_pids ERE -> pids whose kernel cmdline matches. One grep over every
# /proc/<pid>/cmdline takes about 30ms for a thousand processes, where
# reading each in its own subshell means a thousand forks. The cmdline is NUL
# separated and grep cannot be relied on to match the NUL, so anchor on the
# first argument and nothing else.
znk_pids() {
  grep -a -l -E -- "$1" /proc/[0-9]*/cmdline 2>/dev/null | sed -e 's#^/proc/##' -e 's#/cmdline$##'
}

znk_pid_ppid() {
  while read -r _pr_a _pr_b _pr_rest; do
    if [ "$_pr_a" = PPid: ]; then echo "$_pr_b"; return 0; fi
  done <"/proc/$1/status" 2>/dev/null
  return 1
}

znk_pid_uid() {  # real uid
  while read -r _pr_a _pr_b _pr_rest; do
    if [ "$_pr_a" = Uid: ]; then echo "$_pr_b"; return 0; fi
  done <"/proc/$1/status" 2>/dev/null
  return 1
}

znk_pid_exe() { readlink "/proc/$1/exe" 2>/dev/null; }

znk_pid_arg0() { tr '\0' '\n' <"/proc/$1/cmdline" 2>/dev/null | head -n 1; }

znk_pid_age() {  # seconds since the process started (CLK_TCK is 100 on Android)
  _pa_start=$(sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f20)
  case $_pa_start in '' | *[!0-9]*) echo 0; return 1 ;; esac
  _pa_up=$(cut -d. -f1 /proc/uptime 2>/dev/null)
  echo $(( ${_pa_up:-0} - _pa_start / 100 ))
}

znk_pids_alive() {  # any of these pids still exists?
  for _pa_p in $1; do
    if [ -d "/proc/$_pa_p" ]; then return 0; fi
  done
  return 1
}

# znk_kill_all "PID..." : TERM, give it 5s, then KILL, and make sure it is gone.
# Both kills take a list of pids.
# shellcheck disable=SC2086
znk_kill_all() {
  [ -n "$1" ] || return 0
  kill -TERM $1 2>/dev/null
  _ka_end=$(( $(znk_now) + 5 ))
  while znk_pids_alive "$1"; do
    if [ "$(znk_now)" -ge "$_ka_end" ]; then break; fi
    sleep 0.5
  done
  if znk_pids_alive "$1"; then kill -KILL $1 2>/dev/null; fi
  _ka_end=$(( $(znk_now) + 5 ))
  while znk_pids_alive "$1"; do
    if [ "$(znk_now)" -ge "$_ka_end" ]; then return 1; fi
    sleep 0.5
  done
  return 0
}

# znk_wait_for SECONDS WHAT COMMAND... -> 0 once COMMAND succeeds; 1 on
# timeout, after saying what was waited for. 1s polls.
znk_wait_for() {
  _wf_secs=$1
  _wf_what=$2
  shift 2
  _wf_end=$(( $(znk_now) + _wf_secs ))
  while :; do
    if "$@" >/dev/null 2>&1; then return 0; fi
    if [ "$(znk_now)" -ge "$_wf_end" ]; then
      warn "gave up waiting ${_wf_secs}s for $_wf_what"
      return 1
    fi
    sleep 1
  done
}

# znk_spawn LOGFILE CMD [ARG...] : start CMD in a session of its own. It
# outlives this shell, the adb connection, and any soft reboot we cause.
znk_spawn() {
  _sp_log=$1
  shift
  if [ -z "$_sp_log" ]; then _sp_log=/dev/null; fi
  setsid "$@" </dev/null >>"$_sp_log" 2>&1 &
}

# --- locks ------------------------------------------------------------------
# mkdir is the one atomic primitive every shell here has, so a lock is a
# directory holding its owner's pid. One left behind by a dead owner is taken
# over; one whose pid is not written yet was taken a moment ago and counts as
# held.

znk_lock_held() {  # znk_lock_held NAME
  [ -d "$ZNK_LOCKS/$1" ] || return 1
  _lk_p=$(cat "$ZNK_LOCKS/$1/pid" 2>/dev/null)
  if [ -z "$_lk_p" ]; then return 0; fi
  [ -d "/proc/$_lk_p" ]
}

znk_lock_acquire() {  # znk_lock_acquire NAME -> 0 if this process now owns it
  _lk=${ZNK_LOCKS:?}/$1
  if mkdir "$_lk" 2>/dev/null; then echo $$ >"$_lk/pid" 2>/dev/null; return 0; fi
  if znk_lock_held "$1"; then return 1; fi
  rm -rf "${_lk:?}" 2>/dev/null
  if mkdir "$_lk" 2>/dev/null; then echo $$ >"$_lk/pid" 2>/dev/null; return 0; fi
  return 1
}

znk_lock_release() {  # znk_lock_release NAME
  _lr_p=$(cat "$ZNK_LOCKS/$1/pid" 2>/dev/null)
  if [ "$_lr_p" = "$$" ]; then rm -rf "${ZNK_LOCKS:?}/$1" 2>/dev/null; fi
  return 0
}

# --- rescue party -----------------------------------------------------------
# Every system_server start is one tick on RescueParty's counter, and enough
# ticks close together end in a reboot or worse. On a temporary-root device a
# reboot is the root gone, so a restart we ask for is taken back out of the
# count first. Vector's own `softReboot` does the same, for the same reason.

znk_resetprop() {
  for _rp in /data/adb/ksu/bin/resetprop /data/adb/magisk/resetprop; do
    if [ -x "$_rp" ]; then "$_rp" "$1" "$2" >/dev/null 2>&1; return 0; fi
  done
  if command -v resetprop >/dev/null 2>&1; then resetprop "$1" "$2" >/dev/null 2>&1; fi
  return 0
}

znk_rescue_reset() {
  for _rr_k in crashrecovery.rescue_boot_count sys.rescue_boot_count; do
    _rr_v=$(getprop "$_rr_k")
    if [ -z "$_rr_v" ]; then continue; fi
    setprop "$_rr_k" 0 2>/dev/null || znk_resetprop "$_rr_k" 0
    log "rescue counter $_rr_k: $_rr_v -> $(getprop "$_rr_k")"
  done
  return 0
}
