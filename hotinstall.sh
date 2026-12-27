#!/system/bin/sh
# BakaSU / KernelSU hot-install runner script (stops previous instance and starts new daemon immediately)
MODDIR="${0%/*}"
export KSU_MODULE="${KSU_MODULE:-yogi_touch_sensitivity_fix}"

sh "$MODDIR/bin/touch_fix_daemon.sh" restart
sh "$MODDIR/bin/touch_fix_daemon.sh" status
