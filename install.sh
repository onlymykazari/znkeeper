#!/usr/bin/env bash
# Host side of znkeeper: installs the module over adb, and runs znkeeper
# commands on the device in a way that survives the adb drop that a soft
# reboot causes. Needs adb in PATH and a device that is already rooted.
#
#   ./install.sh                      install the module, then show its status
#   ./install.sh status [-p]|doctor|journal [N]|enable|action
#   ./install.sh repair [--yes]       fix the framework; --yes lets it close apps
#   ./install.sh bringup [--yes]      the same, for a root that was just re-taken
#   ./install.sh softreboot --yes     a guarded soft reboot
#   ./install.sh uninstall [--yes]
#
# ANDROID_SERIAL picks the device when more than one is connected.

set -euo pipefail

# Git Bash on Windows rewrites arguments that look like paths; these must reach
# the device as written.
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

DIR=$(cd "$(dirname "$0")" && pwd)
MODDIR=/data/adb/modules/znkeeper

adb_() {
  if [ -n "${ANDROID_SERIAL:-}" ]; then adb -s "$ANDROID_SERIAL" "$@"; else adb "$@"; fi
}

znk() {  # znk ARGS... : run znkeeper on the device, as root
  adb_ shell su -c "sh $MODDIR/znkeeper.sh $*"
}

# A repair that restarts system_server closes the apps, and can take the adb
# connection with them. So the device runs it detached, and this side follows
# the run over whatever connection there is, until the device reports its status.
follow_run() {  # follow_run CMD [ARGS...]
  local id out tries=0
  id=$(znk "$* --detach" | sed -n 's/^RUN_ID=//p' | tail -n 1)
  if [ -z "$id" ]; then
    echo "install.sh: the device did not start the run. Is the module installed? Is adb authorized?" >&2
    exit 1
  fi
  echo "install.sh: run $id started on the device"
  while :; do
    out=$(adb_ wait-for-device && znk "result $id" 2>&1) || true
    if [[ $out == *"RUN_STATUS="* ]]; then break; fi
    tries=$((tries + 1))
    if [ "$tries" -gt 60 ]; then
      echo "install.sh: gave up waiting for run $id. Last output:" >&2
      printf '%s\n' "$out" >&2
      exit 1
    fi
    echo "install.sh: connection dropped while the device was restarting, reconnecting..."
    sleep 5
  done
  printf '%s\n' "$out" | sed '$d'
  return "${out##*RUN_STATUS=}"
}

cmd_install() {
  local stage stage_adb f
  stage=$(mktemp -d)
  # adb.exe cannot read the MSYS path mktemp hands out (and path conversion is
  # switched off above so that the device paths survive); Git Bash's cygpath makes a Windows one.
  stage_adb=$stage
  if command -v cygpath >/dev/null 2>&1; then stage_adb=$(cygpath -m "$stage"); fi

  # A Windows checkout with core.autocrlf=true has CRLF everywhere, and every
  # line of a shell script with a carriage return at the end is a syntax error
  # on the device. They are stripped here rather than trusted to git.
  cp -R "$DIR/." "$stage/"
  rm -rf "$stage/.git" "$stage/install.sh"
  while IFS= read -r -d '' f; do
    tr -d '\r' <"$f" >"$f.lf" && mv -f "$f.lf" "$f"
  done < <(find "$stage" -type f -print0)
  find "$stage" -name '*.sh' -exec chmod 755 {} +

  adb_ shell rm -rf /data/local/tmp/znkeeper.pkg
  if ! adb_ push "$stage_adb" /data/local/tmp/znkeeper.pkg >/dev/null; then
    echo "install.sh: could not push to the device" >&2
    rm -rf "$stage"
    exit 1
  fi
  rm -rf "$stage"
  adb_ shell su -c sh <<'EOF'
set -e
src=/data/local/tmp/znkeeper.pkg
dst=/data/adb/modules/znkeeper
rm -rf "$dst.new"
mkdir -p "$dst.new"
cp -r "$src/." "$dst.new/"
rm -rf "$src"
chown -R 0:0 "$dst.new"
find "$dst.new" -type d -exec chmod 755 {} +
find "$dst.new" -type f -exec chmod 644 {} +
find "$dst.new" -name '*.sh' -exec chmod 755 {} +
chcon -R u:object_r:system_file:s0 "$dst.new" 2>/dev/null || true
rm -rf "$dst"
mv "$dst.new" "$dst"
mkdir -p /data/adb/znkeeper
# The watchdog keeps running across an install, with the old code in memory.
# Stop it so that watch-start brings up the new one.
_p=$(cat /data/adb/znkeeper/watch.pid 2>/dev/null)
if [ -n "$_p" ] && [ -d "/proc/$_p" ]; then kill "$_p" 2>/dev/null || true; sleep 1; fi
sh "$dst/znkeeper.sh" watch-start
echo "installed znkeeper $(sed -n 's/^version=//p' "$dst/module.prop") in $dst"
EOF
}

cmd_uninstall() {
  if [ "${2:-}" != "--yes" ]; then
    echo "uninstall removes the module and /data/adb/znkeeper (journal, config). Rerun with --yes."
    exit 3
  fi
  adb_ shell su -c sh <<'EOF'
_p=$(cat /data/adb/znkeeper/watch.pid 2>/dev/null)
[ -n "$_p" ] && kill "$_p" 2>/dev/null
rm -rf /data/adb/modules/znkeeper /data/adb/znkeeper /data/local/tmp/znkeeper.pkg
echo "uninstalled"
EOF
}

case ${1:-install} in
  install)
    cmd_install
    znk status
    ;;
  status) znk "status ${2:-}" ;;
  doctor) znk doctor ;;
  journal) znk "journal ${2:-30}" ;;
  enable) znk enable ;;
  action) znk action ;;
  repair) follow_run repair "${2:-}" ;;
  bringup) follow_run bringup "${2:-}" ;;
  softreboot) follow_run softreboot --yes ;;
  uninstall) cmd_uninstall "$@" ;;
  *)
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit 6
    ;;
esac
