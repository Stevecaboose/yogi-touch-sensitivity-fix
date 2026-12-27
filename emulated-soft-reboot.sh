#!/system/bin/sh
# BakaSU / KernelSU emulated soft-reboot cleanup script
MODDIR="${0%/*}"
export KSU_MODULE="${KSU_MODULE:-yogi_touch_sensitivity_fix}"

sh "$MODDIR/bin/touch_fix_daemon.sh" stop
