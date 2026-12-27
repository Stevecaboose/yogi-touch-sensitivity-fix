#!/system/bin/sh
# BakaSU / KernelSU boot-completed stage script
MODDIR="${0%/*}"
export KSU_MODULE="${KSU_MODULE:-yogi_touch_sensitivity_fix}"

exec sh "$MODDIR/bin/touch_fix_daemon.sh" start
