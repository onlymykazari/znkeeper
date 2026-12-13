#!/system/bin/sh
# "boot-completed" stage: one bounded look at what came up, in the background
# so that the stage is not held up by it. Does nothing while the framework is
# healthy; restarts a missing daemon; restarts system_server once at most.

case $0 in
  */*) ZNK=${0%/*}/znkeeper.sh ;;
  *) ZNK=$PWD/znkeeper.sh ;;
esac
exec /system/bin/sh "$ZNK" ensure --detach
