#!/system/bin/sh
# The manager's Action button: status when healthy, repair when not.

case $0 in
  */*) ZNK=${0%/*}/znkeeper.sh ;;
  *) ZNK=$PWD/znkeeper.sh ;;
esac
exec /system/bin/sh "$ZNK" action
