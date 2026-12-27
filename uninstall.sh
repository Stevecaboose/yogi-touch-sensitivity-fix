#!/system/bin/sh
# BakaSU / KernelSU uninstall cleanup script
MODDIR="${0%/*}"
export KSU_MODULE="${KSU_MODULE:-yogi_touch_sensitivity_fix}"

sh "$MODDIR/bin/touch_fix_daemon.sh" stop
rm -rf /dev/yogi_touch_fix 2>/dev/null || true
