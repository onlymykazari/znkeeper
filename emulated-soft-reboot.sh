#!/system/bin/sh
# KernelSU runs this at the very start of `ksud soft-reboot`, before anything
# is stopped. A Vector daemon left alive here is still there when the replayed
# service.sh starts another, and the two forward every transaction to each
# other until both die - after which system_server has no framework (Vector
# issue #878, Vector 2.2 and earlier). Stopping it here is the whole fix: the
# replay starts exactly one.

case $0 in
  */*) ZNK=${0%/*}/znkeeper.sh ;;
  *) ZNK=$PWD/znkeeper.sh ;;
esac
/system/bin/sh "$ZNK" pre-softreboot
exit 0
