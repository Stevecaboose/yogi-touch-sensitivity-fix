#!/system/bin/sh
# BakaSU / KernelSU module installer script (sourced by installer in BusyBox ash)

SYSFS_NODE="/sys/devices/virtual/goog_touch_interface/gti.1/screen_protector_mode_enabled"

ui_print "**************************************************"
ui_print "  Pixel 11 Pro Fold (yogi) Touch Sensitivity Fix  "
ui_print "  Author: Stevecaboose                            "
ui_print "  Upstream Bug: issuetracker.google.com/553380906 "
ui_print "**************************************************"

# Detect root manager environment
if [ "${BAKASU:-}" = "true" ]; then
    ui_print "- Environment: BakaSU (${KSU_VER:-unknown})"
elif [ "${KSU:-}" = "true" ]; then
    ui_print "- Environment: KernelSU-compatible (${KSU_VER:-unknown})"
else
    ui_print "! Warning: Non-BakaSU/KernelSU installer detected; continuing"
fi

# Verify device / target GTI sysfs node
DEVICE="$(/system/bin/getprop ro.product.device 2>/dev/null)"
VENDOR_DEVICE="$(/system/bin/getprop ro.product.vendor.device 2>/dev/null)"
ui_print "- Detected device: ${DEVICE:-unknown} (vendor: ${VENDOR_DEVICE:-unknown})"

if [ -e "$SYSFS_NODE" ]; then
    ui_print "- Found cover touch sysfs node:"
    ui_print "  $SYSFS_NODE"
    if [ "$DEVICE" != "yogi" ] && [ "$VENDOR_DEVICE" != "yogi" ]; then
        ui_print "! Notice: Device prop is not 'yogi', but gti.1 node exists (prop spoofing?)."
        ui_print "  Proceeding with installation."
    fi
elif [ "$DEVICE" = "yogi" ] || [ "$VENDOR_DEVICE" = "yogi" ]; then
    ui_print "! Warning: Target sysfs node not present yet; it will be monitored after boot."
else
    abort "! Unsupported device (${DEVICE:-unknown}) and $SYSFS_NODE not found. Aborting."
fi

# Preserve persisted lifetime statistics and user config across module updates
OLD_MODDIR="/data/adb/modules/yogi_touch_sensitivity_fix"
if [ -d "$OLD_MODDIR/stats" ] && [ "$OLD_MODDIR/stats" != "$MODPATH/stats" ]; then
    mkdir -p "$MODPATH/stats"
    cp -a "$OLD_MODDIR/stats/." "$MODPATH/stats/" 2>/dev/null || true
    ui_print "- Preserved lifetime statistics from previous install"
fi
if [ -d "$OLD_MODDIR/config" ] && [ "$OLD_MODDIR/config" != "$MODPATH/config" ]; then
    mkdir -p "$MODPATH/config"
    cp -a "$OLD_MODDIR/config/." "$MODPATH/config/" 2>/dev/null || true
    ui_print "- Preserved module configuration from previous install"
fi

# Set executable permissions on scripts
set_perm "$MODPATH/boot-completed.sh" 0 0 0755
set_perm "$MODPATH/hotinstall.sh" 0 0 0755
set_perm "$MODPATH/emulated-soft-reboot.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/bin/touch_fix_daemon.sh" 0 0 0755

# No /system overlay is used, so hot-install can activate immediately without a reboot
if [ "${KSU_HAS_HOT_INSTALL:-}" = "true" ]; then
    ui_print "- Requesting hot install (no reboot required)"
    export MODULE_HOT_INSTALL_REQUEST=true
    export MODULE_HOT_RUN_SCRIPT=hotinstall.sh
else
    ui_print "- Reboot to activate the touch sensitivity daemon"
fi

ui_print "- Installation complete!"
