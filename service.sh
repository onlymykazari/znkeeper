#!/system/bin/sh
# "services" stage of every boot and soft reboot (KernelSU, Magisk, APatch):
# make sure the watchdog is there. It survives soft reboots itself, so most
# times this finds the lock and walks away.

case $0 in
  */*) ZNK=${0%/*}/znkeeper.sh ;;
  *) ZNK=$PWD/znkeeper.sh ;;
esac
exec /system/bin/sh "$ZNK" watch-start
