#!/system/bin/sh
# Pixel 11 Pro Fold (yogi) Cover Display Touch Sensitivity Fix Daemon
# Re-applies /sys/devices/virtual/goog_touch_interface/gti.1/screen_protector_mode_enabled
# after cover-display wake, fold transitions, and reboot whenever Screen protector mode is enabled.
#
# Event-driven (zero polling, zero wakelocks):
#   1. Android logcat watcher (-b system -b events): catches display power ON, screen wake,
#      and fold transitions (even when the screen stays ON across a fold).
#   2. Kernel /dev/kmsg watcher: catches gti.1 resume events directly from goog_touch_interface.

set -u

SELF="$0"
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$SELF")" 2>/dev/null && pwd)"
MODDIR="$(CDPATH='' cd -- "$SCRIPT_DIR/.." 2>/dev/null && pwd)"

MODID="${KSU_MODULE:-yogi_touch_sensitivity_fix}"
export KSU_MODULE="$MODID"

GTI_ROOT="${YOGI_GTI_ROOT:-/sys/devices/virtual/goog_touch_interface}"
SYSFS_NODE="${YOGI_SYSFS_NODE:-$GTI_ROOT/gti.1/screen_protector_mode_enabled}"
RUN_DIR="${YOGI_RUN_DIR:-/dev/yogi_touch_fix}"
GETPROP_BIN="${YOGI_GETPROP_BIN:-/system/bin/getprop}"
SETTINGS_BIN="${YOGI_SETTINGS_BIN:-/system/bin/settings}"
LOGCAT_BIN="${YOGI_LOGCAT_BIN:-/system/bin/logcat}"
KMSG_PATH="${YOGI_KMSG_PATH:-/dev/kmsg}"
UPTIME_PATH="${YOGI_UPTIME_PATH:-/proc/uptime}"

SETTLE_FIRST="${YOGI_SETTLE_FIRST:-0.20}"
SETTLE_SECOND="${YOGI_SETTLE_SECOND:-0.55}"
SETTLE_THIRD="${YOGI_SETTLE_THIRD:-1.25}"
COOLDOWN="${YOGI_COOLDOWN:-0.25}"
WATCHER_BACKOFF="${YOGI_WATCHER_BACKOFF:-2}"
GUARD_INTERVAL="${YOGI_GUARD_INTERVAL:-15}"

DAEMON_PID_FILE="$RUN_DIR/daemon.pid"
LOGCAT_WATCHER_PID_FILE="$RUN_DIR/logcat_watcher.pid"
LOGCAT_PID_FILE="$RUN_DIR/logcat.pid"
KMSG_WATCHER_PID_FILE="$RUN_DIR/kmsg_watcher.pid"
KMSG_CAT_PID_FILE="$RUN_DIR/kmsg_cat.pid"
KMSG_GREP_PID_FILE="$RUN_DIR/kmsg_grep.pid"
GUARD_WATCHER_PID_FILE="$RUN_DIR/guard_watcher.pid"
LOGCAT_FIFO="$RUN_DIR/logcat.fifo"
KMSG_FIFO="$RUN_DIR/kmsg.fifo"
LOCK_DIR="$RUN_DIR/apply.lock"
PENDING_FLAG="$RUN_DIR/apply.pending"
TEST_RESET_UNTIL_FILE="$RUN_DIR/test_reset_until"
COUNT_FILE="$RUN_DIR/apply.count"
LAST_FILE="$RUN_DIR/apply.last"
LOG_FILE="$RUN_DIR/daemon.log"
SESSION_STATS_DIR="$RUN_DIR/stats"
LIFETIME_STATS_DIR="${YOGI_STATS_DIR:-$MODDIR/stats}"
CONFIG_DIR="${YOGI_CONFIG_DIR:-$MODDIR/config}"
FORCE_ON_FILE="$CONFIG_DIR/force_on"
EVENTS_FILE="$RUN_DIR/events.log"
DEVICE_CACHE_FILE="$RUN_DIR/device_meta.cache"
SETTINGS_CACHE_FILE="$RUN_DIR/settings.cache"
EXTRA_PROPS_CACHE_FILE="$RUN_DIR/extra_props.cache"
SETTINGS_CACHE_TTL="${YOGI_SETTINGS_CACHE_TTL:-15}"

CR_CHAR="$(printf '\r')"
NL_CHAR='
'

find_ksud() {
    if [ -n "${YOGI_KSUD_BIN:-}" ] && [ -x "$YOGI_KSUD_BIN" ]; then
        printf '%s\n' "$YOGI_KSUD_BIN"
        return 0
    fi
    if [ -x /data/adb/ksud ]; then
        printf '%s\n' "/data/adb/ksud"
        return 0
    fi
    if command -v ksud >/dev/null 2>&1; then
        command -v ksud
        return 0
    fi
    return 1
}

msleep() {
    sleep "$1" 2>/dev/null || /system/bin/sleep "$1" 2>/dev/null || sleep 1
}

now_stamp() {
    date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf 'unknown'
}

log_msg() {
    local ts lines
    mkdir -p "$RUN_DIR" 2>/dev/null || true
    ts="$(now_stamp)"
    printf '[%s] %s\n' "$ts" "$*" >> "$LOG_FILE" 2>/dev/null || true

    # Keep log bounded to avoid unbounded tmpfs growth
    if [ -f "$LOG_FILE" ]; then
        lines="$(wc -l < "$LOG_FILE" 2>/dev/null || printf '0')"
        lines="${lines##* }"
        case "$lines" in
            ''|*[!0-9]*) ;;
            *)
                if [ "$lines" -gt 200 ]; then
                    tail -n 100 "$LOG_FILE" > "$LOG_FILE.tmp" 2>/dev/null && \
                        mv -f "$LOG_FILE.tmp" "$LOG_FILE" 2>/dev/null || true
                fi
                ;;
        esac
    fi
}

update_module_description() {
    local state="$1"
    local count ksud_bin desc label
    ksud_bin="$(find_ksud 2>/dev/null || true)"
    [ -n "$ksud_bin" ] || return 0

    count=0
    if [ -f "$COUNT_FILE" ]; then
        read -r count < "$COUNT_FILE" 2>/dev/null || count=0
    fi

    label="$state"
    if [ "$state" = "Active" ] && is_force_on_enabled; then
        label="Force ON"
    fi

    desc="[$label | Applied: ${count}x] Re-applies cover display Screen protector mode (gti.1) after wake, fold transitions, and reboot on Pixel 11 Pro Fold (yogi)."
    # Run asynchronously so UI button actions never block waiting for ksud
    "$ksud_bin" module config set --temp override.description "$desc" </dev/null >/dev/null 2>&1 &
}

is_pid_alive() {
    local pid="$1"
    case "$pid" in
        ''|*[!0-9]*) return 1 ;;
    esac
    kill -0 "$pid" 2>/dev/null
}

read_pid_file() {
    local f="$1"
    local pid=""
    if [ -f "$f" ]; then
        read -r pid < "$f" 2>/dev/null || pid=""
    fi
    case "$pid" in
        ''|*[!0-9]*) return 1 ;;
    esac
    printf '%s\n' "$pid"
    return 0
}

is_daemon_running() {
    local pid
    pid="$(read_pid_file "$DAEMON_PID_FILE")" || return 1
    is_pid_alive "$pid"
}

get_uptime_sec() {
    local up="" _rest=""
    if [ -r "$UPTIME_PATH" ]; then
        read -r up _rest < "$UPTIME_PATH" 2>/dev/null || up="0"
    else
        up="0"
    fi
    up="${up%%.*}"
    case "$up" in
        ''|*[!0-9]*) printf '0\n' ;;
        *) printf '%s\n' "$up" ;;
    esac
}

is_force_on_enabled() {
    local val=""
    if [ -f "$FORCE_ON_FILE" ]; then
        read -r val < "$FORCE_ON_FILE" 2>/dev/null || val=""
    fi
    case "$val" in
        1|true|on|enabled) return 0 ;;
        *) return 1 ;;
    esac
}

is_android_setting_enabled() {
    local prop_val="" sec_val=""

    if [ -x "$GETPROP_BIN" ]; then
        prop_val="$("$GETPROP_BIN" persist.vendor.touch_sensitivity_mode 2>/dev/null || true)"
    fi
    case "$prop_val" in
        1|true|on|enabled) return 0 ;;
        0|false|off|disabled) return 1 ;;
    esac

    # Fallback when vendor property is unset/empty (e.g. ExpressiveOS 2.0)
    if [ -x "$SETTINGS_BIN" ]; then
        sec_val="$("$SETTINGS_BIN" get secure touch_sensitivity_enabled 2>/dev/null || true)"
    fi
    case "$sec_val" in
        1|true) return 0 ;;
        *) return 1 ;;
    esac
}

is_screen_protector_mode_enabled() {
    if is_force_on_enabled; then
        return 0
    fi
    is_android_setting_enabled
}

# Normalize Google Touch Interface (GTI) sysfs values such as "result: 1" / "result: 0"
# as well as plain "1" / "0" / boolean strings without spawning external processes.
normalize_gti_val() {
    local v="$1"
    case "$v" in
        [Rr][Ee][Ss][Uu][Ll][Tt]:*)
            v="${v#*:}"
            ;;
    esac
    while :; do
        case "$v" in
            ' '*|'	'*) v="${v#?}" ;;
            *) break ;;
        esac
    done
    while :; do
        case "$v" in
            *' '|*'	') v="${v%?}" ;;
            *) break ;;
        esac
    done
    case "$v" in
        1|[Tt][Rr][Uu][Ee]|[Oo][Nn]|[Ee][Nn][Aa][Bb][Ll][Ee][Dd])
            printf '1'
            ;;
        0|[Ff][Aa][Ll][Ss][Ee]|[Oo][Ff][Ff]|[Dd][Ii][Ss][Aa][Bb][Ll][Ee][Dd])
            printf '0'
            ;;
        *)
            printf '%s' "$v"
            ;;
    esac
}

is_gti_val_on() {
    [ "$(normalize_gti_val "$1")" = "1" ]
}

read_counter() {
    local f="$1"
    local val=0
    if [ -f "$f" ]; then
        read -r val < "$f" 2>/dev/null || val=0
    fi
    case "$val" in
        ''|*[!0-9]*) printf '0\n' ;;
        *) printf '%s\n' "$val" ;;
    esac
}

write_counter() {
    local f="$1"
    local val="$2"
    local dir
    dir="$(dirname "$f")"
    mkdir -p "$dir" 2>/dev/null || return 0
    printf '%s\n' "$val" > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null || true
}

inc_counter() {
    local f="$1"
    local cur
    cur="$(read_counter "$f")"
    write_counter "$f" $((cur + 1))
}

inc_stat() {
    local key="$1"
    local persist="${2:-1}"
    inc_counter "$SESSION_STATS_DIR/$key"
    if [ "$persist" = "1" ]; then
        inc_counter "$LIFETIME_STATS_DIR/$key"
    fi
}

reason_to_trigger_key() {
    local r="$1"
    case "$r" in
        startup|boot*)          printf 'trig_boot' ;;
        logcat:device_state*)   printf 'trig_fold' ;;
        logcat:*)               printf 'trig_wake' ;;
        kmsg:*)                 printf 'trig_kmsg' ;;
        guard:*)                printf 'trig_guard' ;;
        *)                      printf 'trig_manual' ;;
    esac
}

record_event() {
    local reason="$1" before="$2" after="$3" outcome="$4"
    local ts lines
    mkdir -p "$RUN_DIR" 2>/dev/null || true
    ts="$(now_stamp)"
    printf '%s|%s|%s|%s|%s\n' \
        "$ts" \
        "$(sanitize_val "$reason")" \
        "$(sanitize_val "$before")" \
        "$(sanitize_val "$after")" \
        "$(sanitize_val "$outcome")" >> "$EVENTS_FILE" 2>/dev/null || true

    if [ -f "$EVENTS_FILE" ]; then
        lines="$(wc -l < "$EVENTS_FILE" 2>/dev/null || printf '0')"
        lines="${lines##* }"
        case "$lines" in
            ''|*[!0-9]*) ;;
            *)
                if [ "$lines" -gt 40 ]; then
                    tail -n 25 "$EVENTS_FILE" > "$EVENTS_FILE.tmp.$$" 2>/dev/null && \
                        mv -f "$EVENTS_FILE.tmp.$$" "$EVENTS_FILE" 2>/dev/null || true
                fi
                ;;
        esac
    fi
}

increment_apply_counter() {
    local reason="$1"
    local count trig_key
    count="$(read_counter "$COUNT_FILE")"
    count=$((count + 1))
    write_counter "$COUNT_FILE" "$count"
    write_counter "$SESSION_STATS_DIR/applies" "$count"
    inc_counter "$LIFETIME_STATS_DIR/applies"
    trig_key="$(reason_to_trigger_key "$reason")"
    inc_stat "$trig_key" 1
    write_counter "$SESSION_STATS_DIR/last_apply_uptime" "$(get_uptime_sec)"
    printf '%s (%s)\n' "$(now_stamp)" "$reason" > "$LAST_FILE" 2>/dev/null || true
}

write_sysfs_once() {
    local reason="$1"
    local count_it="${2:-1}"
    local before_raw="" before_norm="" after_raw="" after_norm="" outcome=""

    if ! is_screen_protector_mode_enabled; then
        return 2
    fi

    if [ ! -e "$SYSFS_NODE" ]; then
        log_msg "skip ($reason): sysfs node missing ($SYSFS_NODE)"
        inc_stat "write_failures" 1
        record_event "$reason" "<missing>" "<missing>" "MISSING"
        return 1
    fi

    before_raw="$(read_sysfs_val "$SYSFS_NODE" || printf '<unknown>')"
    before_norm="$(normalize_gti_val "$before_raw")"

    # Pass 3 (count_it=2): only write if the driver actually drifted off 1
    if [ "$count_it" = "2" ] && [ "$before_norm" = "1" ]; then
        return 0
    fi

    if printf '1\n' > "$SYSFS_NODE" 2>/dev/null; then
        after_raw="$(read_sysfs_val "$SYSFS_NODE" || printf '1')"
        after_norm="$(normalize_gti_val "$after_raw")"

        # If GTI driver rejected or had not finished resuming yet, retry once briefly
        if [ "$after_norm" != "1" ]; then
            msleep 0.15
            printf '1\n' > "$SYSFS_NODE" 2>/dev/null || true
            after_raw="$(read_sysfs_val "$SYSFS_NODE" || printf '<unknown>')"
            after_norm="$(normalize_gti_val "$after_raw")"
        fi

        if [ "$after_norm" != "1" ]; then
            inc_stat "write_failures" 1
            record_event "$reason" "$before_norm" "$after_norm" "FAILED"
            log_msg "verify failed ($reason): wrote 1 but node reads '$after_raw'"
            return 1
        fi

        if [ "$count_it" = "1" ]; then
            increment_apply_counter "$reason"
            if [ "$before_norm" != "1" ]; then
                inc_stat "resets_caught" 1
                outcome="RESET_FIXED"
            else
                inc_stat "already_on" 0
                outcome="REASSERTED"
            fi
            record_event "$reason" "$before_norm" "$after_norm" "$outcome"
            log_msg "applied screen_protector_mode_enabled=1 ($reason, ${before_norm}->${after_norm}, $outcome)"
            update_module_description "Active"
        else
            # Pass 2 / Pass 3 settle check: track if driver dropped back to 0 after Pass 1
            if [ "$before_norm" != "1" ]; then
                inc_stat "settle_saves" 1
                inc_stat "resets_caught" 1
                record_event "$reason" "$before_norm" "$after_norm" "SETTLE_SAVE"
                log_msg "settle pass caught late reset (${before_norm}->${after_norm}, $reason)"
            fi
        fi
        return 0
    else
        inc_stat "write_failures" 1
        record_event "$reason" "$before_norm" "$before_norm" "FAILED"
        log_msg "write failed ($reason) to $SYSFS_NODE"
        return 1
    fi
}

wait_for_sysfs_node() {
    local tries=0
    while [ ! -e "$SYSFS_NODE" ] && [ "$tries" -lt 30 ]; do
        sleep 1
        tries=$((tries + 1))
    done
    [ -e "$SYSFS_NODE" ]
}

# Coalesced multi-stage apply worker:
#   - Debounces bursts of wake/fold/kmsg events into one clean sequence.
#   - Pass 1 (+0.20s): restores touch sensitivity immediately as cover display comes up.
#   - Pass 2 (+0.75s): guarantees persistence if GTI resume workqueue / TBN handover finishes late.
#   - Pass 3 (+2.00s): verifies node stayed 1; only writes if a very late reset occurred.
#   - If another event arrives after Pass 1 begins, the pending flag schedules one follow-up cycle.
trigger_reapply() {
    local reason="$1"
    local lock_pid="" worker_pid=""

    if ! is_screen_protector_mode_enabled; then
        inc_stat "skipped_off" 0
        return 0
    fi

    # Real wake/fold/resume clears any temporary manual Write-0 test window
    rm -f "$TEST_RESET_UNTIL_FILE" 2>/dev/null || true

    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        # Check for stale lock from a dead worker
        lock_pid="$(read_pid_file "$LOCK_DIR/pid" 2>/dev/null || true)"
        if [ -n "$lock_pid" ] && ! is_pid_alive "$lock_pid"; then
            rm -rf "$LOCK_DIR" 2>/dev/null || true
            mkdir "$LOCK_DIR" 2>/dev/null || {
                inc_stat "coalesced" 1
                printf '%s\n' "$reason" > "$PENDING_FLAG" 2>/dev/null || true
                return 0
            }
        else
            inc_stat "coalesced" 1
            printf '%s\n' "$reason" > "$PENDING_FLAG" 2>/dev/null || true
            return 0
        fi
    fi

    (
        trap 'rm -rf "$LOCK_DIR" 2>/dev/null || true; exit 0' TERM INT EXIT
        cur_reason="$reason"

        while true; do
            msleep "$SETTLE_FIRST"
            rm -f "$PENDING_FLAG" 2>/dev/null || true

            # Pass 1: fast apply right after wake/fold
            write_sysfs_once "$cur_reason" 1 || true

            # Pass 2: settle apply after touch IC firmware resume completes
            msleep "$SETTLE_SECOND"
            write_sysfs_once "${cur_reason}:settle" 0 || true

            # Pass 3: late verification (skip if a newer event is already pending)
            if [ ! -f "$PENDING_FLAG" ]; then
                msleep "$SETTLE_THIRD"
                write_sysfs_once "${cur_reason}:verify" 2 || true
            fi

            msleep "$COOLDOWN"

            if [ -f "$PENDING_FLAG" ]; then
                read -r cur_reason < "$PENDING_FLAG" 2>/dev/null || cur_reason="pending"
                rm -f "$PENDING_FLAG" 2>/dev/null || true
                continue
            fi
            break
        done
    ) </dev/null >/dev/null 2>&1 &
    worker_pid=$!
    [ -d "$LOCK_DIR" ] && printf '%s\n' "$worker_pid" > "$LOCK_DIR/pid" 2>/dev/null || true
}

run_logcat_watcher() {
    local line="" logcat_pid=""

    if [ ! -x "$LOGCAT_BIN" ]; then
        log_msg "logcat binary not found ($LOGCAT_BIN); logcat watcher disabled"
        return 0
    fi

    trap '
        lp="$(read_pid_file "$LOGCAT_PID_FILE" 2>/dev/null || true)"
        [ -n "$lp" ] && kill "$lp" 2>/dev/null || true
        rm -f "$LOGCAT_PID_FILE" "$LOGCAT_FIFO" 2>/dev/null || true
        exit 0
    ' TERM INT

    log_msg "logcat watcher started"

    while true; do
        rm -f "$LOGCAT_FIFO" 2>/dev/null || true
        mkfifo "$LOGCAT_FIFO" 2>/dev/null || {
            sleep "$WATCHER_BACKOFF"
            continue
        }

        # Launch logcat writing directly to FIFO so its exact PID is tracked
        (
            exec "$LOGCAT_BIN" -b system -b events -T 1 -v tag -s \
                DisplayManagerService:I \
                DeviceStateManagerService:I \
                PowerManagerService:I \
                screen_toggled:I \
                power_screen_state:I
        ) > "$LOGCAT_FIFO" 2>/dev/null &
        logcat_pid=$!
        printf '%s\n' "$logcat_pid" > "$LOGCAT_PID_FILE" 2>/dev/null || true

        while IFS= read -r line; do
            case "$line" in
                *"DisplayManagerService"*"changed state:"*"ON"*)
                    trigger_reapply "logcat:display_on"
                    ;;
                *"screen_toggled:"*"1"*)
                    trigger_reapply "logcat:screen_toggled"
                    ;;
                *"power_screen_state:"*"[1,"*)
                    trigger_reapply "logcat:power_screen_state"
                    ;;
                *"PowerManagerService"*"Waking up"*)
                    trigger_reapply "logcat:waking_up"
                    ;;
                *"DeviceStateManagerService"*"CLOSED"*|\
                *"DeviceStateManagerService"*"Committing"*|\
                *"DeviceStateManagerService"*"Transitioning"*)
                    trigger_reapply "logcat:device_state"
                    ;;
            esac
        done < "$LOGCAT_FIFO"

        kill "$logcat_pid" 2>/dev/null || true
        wait "$logcat_pid" 2>/dev/null || true
        rm -f "$LOGCAT_PID_FILE" "$LOGCAT_FIFO" 2>/dev/null || true
        inc_stat "logcat_restarts" 0
        sleep "$WATCHER_BACKOFF"
    done
}

run_kmsg_watcher() {
    local line="" cat_pid="" grep_pid="" use_grep=0 start_sec=0 hdr="" rest="" ts_us="" ts_sec=0 msg=""

    if [ ! -r "$KMSG_PATH" ]; then
        log_msg "kmsg not readable ($KMSG_PATH); kmsg watcher disabled"
        return 0
    fi

    if printf 'gti.1:\n' | grep --line-buffered 'gti\.1:' >/dev/null 2>&1; then
        use_grep=1
    fi

    trap '
        cp="$(read_pid_file "$KMSG_CAT_PID_FILE" 2>/dev/null || true)"
        gp="$(read_pid_file "$KMSG_GREP_PID_FILE" 2>/dev/null || true)"
        [ -n "$cp" ] && kill "$cp" 2>/dev/null || true
        [ -n "$gp" ] && kill "$gp" 2>/dev/null || true
        rm -f "$KMSG_CAT_PID_FILE" "$KMSG_GREP_PID_FILE" "$KMSG_FIFO" 2>/dev/null || true
        exit 0
    ' TERM INT

    log_msg "kmsg watcher started (grep_filter=$use_grep)"

    while true; do
        start_sec="$(get_uptime_sec)"
        rm -f "$KMSG_FIFO" 2>/dev/null || true
        mkfifo "$KMSG_FIFO" 2>/dev/null || {
            sleep "$WATCHER_BACKOFF"
            continue
        }

        # Use cat (large read buffer) because /dev/kmsg rejects 1-byte shell reads with -EINVAL.
        # Pre-filter with native grep --line-buffered when available so unrelated kernel chatter
        # never wakes the shell loop.
        if [ "$use_grep" -eq 1 ]; then
            (
                cat "$KMSG_PATH" 2>/dev/null &
                printf '%s\n' "$!" > "$KMSG_CAT_PID_FILE" 2>/dev/null || true
                wait
            ) | grep --line-buffered 'gti\.1:' > "$KMSG_FIFO" 2>/dev/null &
            grep_pid=$!
            printf '%s\n' "$grep_pid" > "$KMSG_GREP_PID_FILE" 2>/dev/null || true
        else
            (
                exec cat "$KMSG_PATH"
            ) > "$KMSG_FIFO" 2>/dev/null &
            cat_pid=$!
            printf '%s\n' "$cat_pid" > "$KMSG_CAT_PID_FILE" 2>/dev/null || true
        fi

        while IFS= read -r line; do
            case "$line" in
                " "*)
                    # Continuation/dictionary metadata line in /dev/kmsg
                    continue
                    ;;
                *,[0-9]*,[0-9]*\;*)
                    hdr="${line%%;*}"
                    rest="${hdr#*,*,}"
                    ts_us="${rest%%,*}"
                    # Convert microseconds to integer seconds without 32-bit overflow
                    case "$ts_us" in
                        [0-9][0-9][0-9][0-9][0-9][0-9][0-9]*)
                            ts_sec="${ts_us%??????}"
                            ;;
                        *)
                            ts_sec=0
                            ;;
                    esac
                    if [ "$ts_sec" -lt "$start_sec" ]; then
                        continue
                    fi
                    msg="${line#*;}"
                    ;;
                *)
                    msg="$line"
                    ;;
            esac

            case "$msg" in
                *"gti.1:"*"screen-on"*|\
                *"gti.1:"*"screen_on"*|\
                *"gti.1:"*"resume"*|\
                *"gti.1:"*"Restore touch"*|\
                *"gti.1:"*"AP request bus"*|\
                *"gti.1:"*"power_on"*)
                    trigger_reapply "kmsg:gti.1"
                    ;;
            esac
        done < "$KMSG_FIFO"

        kill_pid_from_file "$KMSG_CAT_PID_FILE" TERM
        kill_pid_from_file "$KMSG_GREP_PID_FILE" TERM
        [ -n "$grep_pid" ] && wait "$grep_pid" 2>/dev/null || true
        [ -n "$cat_pid" ] && wait "$cat_pid" 2>/dev/null || true
        rm -f "$KMSG_CAT_PID_FILE" "$KMSG_GREP_PID_FILE" "$KMSG_FIFO" 2>/dev/null || true
        inc_stat "kmsg_restarts" 0
        sleep "$WATCHER_BACKOFF"
    done
}

# Lightweight zero-wakelock drift guard:
# Uses standard sleep (pauses during deep sleep/Doze; never wakes a suspended device).
# While awake, performs one pure-shell read of gti.1 every GUARD_INTERVAL seconds and
# immediately restores 1 if the driver silently dropped without a matching logcat/kmsg event.
run_guard_watcher() {
    local now_up=0 test_until=0 cur_raw="" cur_norm="" sleep_pid=""

    trap '
        [ -n "$sleep_pid" ] && kill "$sleep_pid" 2>/dev/null || true
        exit 0
    ' TERM INT

    log_msg "drift guard started (interval=${GUARD_INTERVAL}s)"

    while true; do
        sleep "$GUARD_INTERVAL" 2>/dev/null &
        sleep_pid=$!
        wait "$sleep_pid" 2>/dev/null || true
        sleep_pid=""

        if ! is_screen_protector_mode_enabled; then
            continue
        fi

        # Respect temporary manual Write-0 test reset window so users can test lock/wake recovery
        if [ -f "$TEST_RESET_UNTIL_FILE" ]; then
            test_until="$(read_counter "$TEST_RESET_UNTIL_FILE")"
            now_up="$(get_uptime_sec)"
            if [ "$test_until" -gt 0 ] && [ "$now_up" -lt "$test_until" ]; then
                continue
            fi
            rm -f "$TEST_RESET_UNTIL_FILE" 2>/dev/null || true
        fi

        [ -r "$SYSFS_NODE" ] || continue
        cur_raw=""
        IFS= read -r cur_raw < "$SYSFS_NODE" 2>/dev/null || true
        cur_norm="$(normalize_gti_val "$cur_raw")"

        if [ "$cur_norm" != "1" ]; then
            log_msg "drift guard detected gti.1='$cur_raw' (norm='$cur_norm'); forcing back to 1"
            write_sysfs_once "guard:drift" 1 || true
        fi
    done
}

kill_pid_from_file() {
    local f="$1"
    local sig="${2:-TERM}"
    local pid=""
    pid="$(read_pid_file "$f" 2>/dev/null || true)"
    if [ -n "$pid" ] && [ "$pid" != "$$" ]; then
        kill "-$sig" "$pid" 2>/dev/null || true
    fi
}

cmd_stop() {
    local f pid remaining=0 tries=0

    # Send SIGTERM to supervisor, watchers, and child streams
    for f in \
        "$DAEMON_PID_FILE" \
        "$LOGCAT_WATCHER_PID_FILE" \
        "$LOGCAT_PID_FILE" \
        "$KMSG_WATCHER_PID_FILE" \
        "$KMSG_CAT_PID_FILE" \
        "$KMSG_GREP_PID_FILE" \
        "$GUARD_WATCHER_PID_FILE" \
        "$LOCK_DIR/pid"; do
        kill_pid_from_file "$f" TERM
    done

    # Wait up to ~1s for clean exit
    while [ "$tries" -lt 10 ]; do
        remaining=0
        for f in \
            "$DAEMON_PID_FILE" \
            "$LOGCAT_WATCHER_PID_FILE" \
            "$LOGCAT_PID_FILE" \
            "$KMSG_WATCHER_PID_FILE" \
            "$KMSG_CAT_PID_FILE" \
            "$KMSG_GREP_PID_FILE" \
            "$GUARD_WATCHER_PID_FILE"; do
            pid="$(read_pid_file "$f" 2>/dev/null || true)"
            if [ -n "$pid" ] && [ "$pid" != "$$" ] && is_pid_alive "$pid"; then
                remaining=1
                break
            fi
        done
        [ "$remaining" -eq 0 ] && break
        msleep 0.1
        tries=$((tries + 1))
    done

    # Force kill any stragglers
    for f in \
        "$LOGCAT_PID_FILE" \
        "$KMSG_CAT_PID_FILE" \
        "$KMSG_GREP_PID_FILE" \
        "$LOGCAT_WATCHER_PID_FILE" \
        "$KMSG_WATCHER_PID_FILE" \
        "$GUARD_WATCHER_PID_FILE" \
        "$DAEMON_PID_FILE" \
        "$LOCK_DIR/pid"; do
        kill_pid_from_file "$f" KILL
    done

    rm -f \
        "$DAEMON_PID_FILE" \
        "$LOGCAT_WATCHER_PID_FILE" \
        "$LOGCAT_PID_FILE" \
        "$KMSG_WATCHER_PID_FILE" \
        "$KMSG_CAT_PID_FILE" \
        "$KMSG_GREP_PID_FILE" \
        "$GUARD_WATCHER_PID_FILE" \
        "$LOGCAT_FIFO" \
        "$KMSG_FIFO" \
        "$PENDING_FLAG" \
        "$TEST_RESET_UNTIL_FILE" 2>/dev/null || true
    rm -rf "$LOCK_DIR" 2>/dev/null || true
}

cmd_run() {
    mkdir -p "$RUN_DIR" "$SESSION_STATS_DIR" "$LIFETIME_STATS_DIR" "$CONFIG_DIR" 2>/dev/null || exit 1
    rm -rf "$LOCK_DIR" "$PENDING_FLAG" "$LOGCAT_FIFO" "$KMSG_FIFO" 2>/dev/null || true
    printf '%s\n' "$$" > "$DAEMON_PID_FILE"
    write_counter "$SESSION_STATS_DIR/daemon_start_uptime" "$(get_uptime_sec)"
    inc_counter "$LIFETIME_STATS_DIR/starts"

    trap '
        log_msg "daemon stopping (pid=$$)"
        kill_pid_from_file "$LOGCAT_PID_FILE" TERM
        kill_pid_from_file "$KMSG_CAT_PID_FILE" TERM
        kill_pid_from_file "$KMSG_GREP_PID_FILE" TERM
        kill_pid_from_file "$LOGCAT_WATCHER_PID_FILE" TERM
        kill_pid_from_file "$KMSG_WATCHER_PID_FILE" TERM
        kill_pid_from_file "$GUARD_WATCHER_PID_FILE" TERM
        kill_pid_from_file "$LOCK_DIR/pid" TERM
        rm -f "$DAEMON_PID_FILE" "$LOGCAT_WATCHER_PID_FILE" "$LOGCAT_PID_FILE" \
              "$KMSG_WATCHER_PID_FILE" "$KMSG_CAT_PID_FILE" "$KMSG_GREP_PID_FILE" \
              "$GUARD_WATCHER_PID_FILE" \
              "$LOGCAT_FIFO" "$KMSG_FIFO" "$PENDING_FLAG" "$TEST_RESET_UNTIL_FILE" 2>/dev/null || true
        rm -rf "$LOCK_DIR" 2>/dev/null || true
        update_module_description "Stopped"
        exit 0
    ' TERM INT

    log_msg "daemon started (pid=$$, moddir=$MODDIR, force_on=$(is_force_on_enabled && printf 1 || printf 0))"
    update_module_description "Active"

    # Wait briefly for gti.1 sysfs node if booting, then apply initial state
    wait_for_sysfs_node || log_msg "warning: $SYSFS_NODE not present yet at startup"
    write_sysfs_once "startup" 1 || true

    # Start event-driven watchers and lightweight drift guard in background
    run_logcat_watcher &
    printf '%s\n' "$!" > "$LOGCAT_WATCHER_PID_FILE"

    run_kmsg_watcher &
    printf '%s\n' "$!" > "$KMSG_WATCHER_PID_FILE"

    run_guard_watcher &
    printf '%s\n' "$!" > "$GUARD_WATCHER_PID_FILE"

    # Wait until signaled (re-wait if interrupted by child exit)
    while true; do
        wait
        sleep "$WATCHER_BACKOFF"
        if ! is_pid_alive "$(read_pid_file "$LOGCAT_WATCHER_PID_FILE" 2>/dev/null || printf '0')" && \
           ! is_pid_alive "$(read_pid_file "$KMSG_WATCHER_PID_FILE" 2>/dev/null || printf '0')" && \
           ! is_pid_alive "$(read_pid_file "$GUARD_WATCHER_PID_FILE" 2>/dev/null || printf '0')"; then
            log_msg "all watchers exited; restarting watchers"
            run_logcat_watcher &
            printf '%s\n' "$!" > "$LOGCAT_WATCHER_PID_FILE"
            run_kmsg_watcher &
            printf '%s\n' "$!" > "$KMSG_WATCHER_PID_FILE"
            run_guard_watcher &
            printf '%s\n' "$!" > "$GUARD_WATCHER_PID_FILE"
        fi
    done
}

cmd_start() {
    local tries=0
    mkdir -p "$RUN_DIR" 2>/dev/null || exit 1

    if is_daemon_running; then
        return 0
    fi

    # Clean up any leftover PID files before starting fresh
    cmd_stop
    mkdir -p "$RUN_DIR" 2>/dev/null || exit 1

    sh "$SELF" run </dev/null >/dev/null 2>&1 &

    while [ "$tries" -lt 20 ]; do
        if is_daemon_running; then
            return 0
        fi
        msleep 0.1
        tries=$((tries + 1))
    done
    return 1
}

cmd_restart() {
    cmd_stop
    cmd_start
}

cmd_status() {
    local pid prop_val sec_val sysfs_raw sysfs_norm count last_info mode_str
    echo "=== Pixel 11 Pro Fold Touch Sensitivity Fix ==="
    if is_daemon_running; then
        pid="$(read_pid_file "$DAEMON_PID_FILE")"
        echo "Daemon:          RUNNING (pid=$pid)"
    else
        echo "Daemon:          STOPPED"
    fi

    if is_force_on_enabled; then
        mode_str="FORCE ALWAYS ON"
    else
        mode_str="Follow Android Settings"
    fi
    echo "Enforcement:     $mode_str"

    prop_val="$("$GETPROP_BIN" persist.vendor.touch_sensitivity_mode 2>/dev/null || true)"
    sec_val="$("$SETTINGS_BIN" get secure touch_sensitivity_enabled 2>/dev/null || true)"
    echo "Vendor prop:     persist.vendor.touch_sensitivity_mode=${prop_val:-<unset>}"
    echo "Secure setting:  touch_sensitivity_enabled=${sec_val:-<unset>}"

    if [ -r "$SYSFS_NODE" ]; then
        sysfs_raw="$(read_sysfs_val "$SYSFS_NODE" || printf '<read error>')"
        sysfs_norm="$(normalize_gti_val "$sysfs_raw")"
        echo "GTI sysfs node:  $SYSFS_NODE = $sysfs_norm (raw: $sysfs_raw)"
    elif [ -e "$SYSFS_NODE" ]; then
        echo "GTI sysfs node:  $SYSFS_NODE (exists, unreadable)"
    else
        echo "GTI sysfs node:  MISSING ($SYSFS_NODE)"
    fi

    count=0
    [ -f "$COUNT_FILE" ] && read -r count < "$COUNT_FILE" 2>/dev/null || true
    last_info="never"
    [ -f "$LAST_FILE" ] && read -r last_info < "$LAST_FILE" 2>/dev/null || true
    echo "Applied count:   $count"
    echo "Last applied:    $last_info"
}

cmd_action() {
    if ! is_daemon_running; then
        echo "- Daemon was not running; starting now..."
        cmd_start || echo "! Failed to start daemon"
    fi

    if is_screen_protector_mode_enabled; then
        echo "- Enforcement active; applying 1 to gti.1 now..."
        if write_sysfs_once "action" 1; then
            echo "- Successfully wrote 1 to $SYSFS_NODE"
        else
            echo "! Failed to write to $SYSFS_NODE"
        fi
    else
        echo "- Screen protector mode is currently OFF in Settings (and Force Always ON is OFF); leaving gti.1 untouched."
    fi

    echo ""
    cmd_status

    if [ -f "$LOG_FILE" ]; then
        echo ""
        echo "--- Recent Log ---"
        tail -n 10 "$LOG_FILE" 2>/dev/null || true
    fi
}

# Zero-fork fast sanitizer: sets SAN_OUT to a single-line, pipe-safe, trimmed string
sanitize_into() {
    local v="$1"
    case "$v" in
        *'|'*|*"$CR_CHAR"*|*"$NL_CHAR"*)
            v="$(printf '%s' "$v" | tr '\r\n|' '   ')"
            ;;
    esac
    while :; do
        case "$v" in
            ' '*|'	'*) v="${v#?}" ;;
            *) break ;;
        esac
    done
    while :; do
        case "$v" in
            *' '|*'	') v="${v%?}" ;;
            *) break ;;
        esac
    done
    SAN_OUT="$v"
}

sanitize_val() {
    sanitize_into "$1"
    printf '%s' "$SAN_OUT"
}

read_counter_into() {
    local f="$1"
    local val=0
    if [ -f "$f" ]; then
        read -r val < "$f" 2>/dev/null || val=0
    fi
    case "$val" in
        ''|*[!0-9]*) CNT_OUT=0 ;;
        *) CNT_OUT="$val" ;;
    esac
}

read_sysfs_into() {
    local p="$1"
    local raw=""
    if [ ! -e "$p" ]; then
        SYSFS_OUT="<missing>"
        return 1
    fi
    if [ ! -r "$p" ]; then
        SYSFS_OUT="<unreadable>"
        return 1
    fi
    IFS= read -r raw < "$p" 2>/dev/null || true
    if [ -z "$raw" ]; then
        SYSFS_OUT="<empty>"
    else
        sanitize_into "$raw"
        SYSFS_OUT="$SAN_OUT"
    fi
    return 0
}

read_sysfs_val() {
    if read_sysfs_into "$1"; then
        printf '%s' "$SYSFS_OUT"
        return 0
    else
        printf '%s' "$SYSFS_OUT"
        return 1
    fi
}

is_safe_gti_attr() {
    local name="$1"
    # Reject anything that could trigger diagnostics, calibration, resets, or large dumps
    case "$name" in
        *test*|*calib*|*raw*|*diff*|*reset*|*update*|*cmd*|*dump*|*force*|*heatmap*)
            return 1
            ;;
    esac
    case "$name" in
        screen_protector_mode_enabled|\
        grip_enabled|\
        palm_enabled|\
        glove_enabled|\
        wet_mode_enabled|\
        sensing_enabled|\
        coord_filter_enabled|\
        offload_enabled|\
        irq_enabled|\
        scan_mode|\
        fw_ver|\
        panel_id|\
        *protector*|*sensitivity*|*grip*|*palm*|*glove*|*wet*)
            return 0
            ;;
    esac
    return 1
}

cmd_force_on() {
    local val="${1:-}"
    local with_inspect="${2:-}"
    case "$val" in
        0|1) ;;
        *)
            echo "Error: force-on value must be 0 or 1" >&2
            return 1
            ;;
    esac

    write_counter "$FORCE_ON_FILE" "$val"

    if [ "$val" = "1" ]; then
        rm -f "$TEST_RESET_UNTIL_FILE" 2>/dev/null || true
        log_msg "Force Always ON enabled (persisted to $FORCE_ON_FILE)"
        if ! is_daemon_running; then
            cmd_start || true
        fi
        if [ -e "$SYSFS_NODE" ]; then
            write_sysfs_once "webui:force_on" 1 || true
        fi
        update_module_description "Active"
        if [ "$with_inspect" = "inspect" ]; then
            cmd_inspect fast
        else
            printf 'OK|force_on=1\n'
        fi
    else
        log_msg "Force Always ON disabled (following Android Settings)"
        if is_daemon_running; then
            update_module_description "Active"
        fi
        if [ "$with_inspect" = "inspect" ]; then
            cmd_inspect fast
        else
            printf 'OK|force_on=0\n'
        fi
    fi
    return 0
}

cmd_set_node() {
    local val="${1:-}"
    local with_inspect="${2:-}"
    local before_raw="" before_norm="" after_raw="" after_norm="" outcome="" now_up=0
    case "$val" in
        0|1) ;;
        *)
            echo "Error: value must be 0 or 1" >&2
            return 1
            ;;
    esac

    if [ ! -e "$SYSFS_NODE" ]; then
        echo "Error: sysfs node missing ($SYSFS_NODE)" >&2
        inc_stat "write_failures" 1
        return 1
    fi

    # Writing 1 enables persistent Force Always ON so gti.1 is always kept forced to 1
    if [ "$val" = "1" ]; then
        write_counter "$FORCE_ON_FILE" 1
        rm -f "$TEST_RESET_UNTIL_FILE" 2>/dev/null || true
        if ! is_daemon_running; then
            cmd_start || true
        fi
    else
        # Allow a 30s grace window for manual Write-0 testing before drift guard restores 1
        # (real screen wake/fold/kmsg transitions still restore immediately)
        now_up="$(get_uptime_sec)"
        write_counter "$TEST_RESET_UNTIL_FILE" $((now_up + 30))
    fi

    read_sysfs_into "$SYSFS_NODE" || SYSFS_OUT="<unknown>"
    before_raw="$SYSFS_OUT"
    before_norm="$(normalize_gti_val "$before_raw")"

    if printf '%s\n' "$val" > "$SYSFS_NODE" 2>/dev/null; then
        read_sysfs_into "$SYSFS_NODE" || SYSFS_OUT="$val"
        after_raw="$SYSFS_OUT"
        after_norm="$(normalize_gti_val "$after_raw")"
        if [ "$val" = "1" ] && [ "$after_norm" != "1" ]; then
            msleep 0.15
            printf '1\n' > "$SYSFS_NODE" 2>/dev/null || true
            read_sysfs_into "$SYSFS_NODE" || SYSFS_OUT="<unknown>"
            after_raw="$SYSFS_OUT"
            after_norm="$(normalize_gti_val "$after_raw")"
        fi

        log_msg "webui set screen_protector_mode_enabled=$val (${before_norm}->${after_norm}, raw='${after_raw}')"
        if [ "$val" = "1" ]; then
            if [ "$after_norm" != "1" ]; then
                inc_stat "write_failures" 1
                record_event "webui" "$before_norm" "$after_norm" "FAILED"
                echo "Error: wrote 1 but node still reads '$after_raw'" >&2
                return 1
            fi
            increment_apply_counter "webui"
            if [ "$before_norm" != "1" ]; then
                inc_stat "resets_caught" 1
                outcome="RESET_FIXED"
            else
                inc_stat "already_on" 0
                outcome="REASSERTED"
            fi
            record_event "webui" "$before_norm" "$after_norm" "$outcome"
            update_module_description "Active"
        else
            record_event "webui" "$before_norm" "$after_norm" "MANUAL_OFF"
        fi
        if [ "$with_inspect" = "inspect" ]; then
            cmd_inspect fast
        else
            printf 'OK|%s\n' "$after_norm"
        fi
        return 0
    else
        inc_stat "write_failures" 1
        record_event "webui" "$before_norm" "$before_norm" "FAILED"
        log_msg "webui write failed ($val) to $SYSFS_NODE"
        echo "Error: failed to write $val to $SYSFS_NODE" >&2
        return 1
    fi
}

cmd_reset_stats() {
    local scope="${1:-session}"
    local with_inspect="${2:-}"
    local start_up=""
    read_counter_into "$SESSION_STATS_DIR/daemon_start_uptime"
    start_up="$CNT_OUT"
    rm -rf "$SESSION_STATS_DIR" "$COUNT_FILE" "$LAST_FILE" "$EVENTS_FILE" 2>/dev/null || true
    mkdir -p "$SESSION_STATS_DIR" 2>/dev/null || true
    if is_daemon_running && [ "$start_up" -gt 0 ]; then
        write_counter "$SESSION_STATS_DIR/daemon_start_uptime" "$start_up"
    fi
    if [ "$scope" = "all" ]; then
        rm -rf "$LIFETIME_STATS_DIR" 2>/dev/null || true
        mkdir -p "$LIFETIME_STATS_DIR" 2>/dev/null || true
        if is_daemon_running; then
            write_counter "$LIFETIME_STATS_DIR/starts" 1
        fi
        log_msg "reset all statistics (session + lifetime)"
    else
        log_msg "reset session statistics"
    fi
    if is_daemon_running; then
        update_module_description "Active"
    fi
    if [ "$with_inspect" = "inspect" ]; then
        cmd_inspect fast
    else
        printf 'OK|reset:%s\n' "$scope"
    fi
}

collect_proc_metrics() {
    # Sums VmRSS (kB) and utime+stime (clock ticks) across all live daemon/watcher PIDs
    # Uses pure POSIX shell splitting (no tr/awk forks, portable across mksh and BusyBox ash).
    local total_rss=0 total_ticks=0 f="" pid="" seen=" "
    local line="" kb="" stat_line="" rest="" u="" s=""
    local old_ifs="$IFS"
    for f in \
        "$DAEMON_PID_FILE" \
        "$LOGCAT_WATCHER_PID_FILE" \
        "$LOGCAT_PID_FILE" \
        "$KMSG_WATCHER_PID_FILE" \
        "$KMSG_CAT_PID_FILE" \
        "$KMSG_GREP_PID_FILE" \
        "$GUARD_WATCHER_PID_FILE"; do
        pid="$(read_pid_file "$f" 2>/dev/null || true)"
        [ -n "$pid" ] || continue
        case "$seen" in
            *" $pid "*) continue ;;
        esac
        is_pid_alive "$pid" || continue
        seen="$seen$pid "

        if [ -r "/proc/$pid/status" ]; then
            while IFS= read -r line; do
                case "$line" in
                    VmRSS:*)
                        IFS=' 	'
                        set -- $line
                        IFS="$old_ifs"
                        kb="${2:-0}"
                        case "$kb" in
                            ''|*[!0-9]*) ;;
                            *) total_rss=$((total_rss + kb)) ;;
                        esac
                        break
                        ;;
                esac
            done < "/proc/$pid/status"
        fi

        if [ -r "/proc/$pid/stat" ]; then
            IFS= read -r stat_line < "/proc/$pid/stat" 2>/dev/null || stat_line=""
            if [ -n "$stat_line" ]; then
                rest="${stat_line##*) }"
                # After ") ", fields 12 and 13 are utime and stime
                IFS=' 	'
                set -- $rest
                IFS="$old_ifs"
                if [ $# -ge 13 ]; then
                    shift 11
                    u="${1:-0}"
                    s="${2:-0}"
                    case "$u" in ''|*[!0-9]*) u=0 ;; esac
                    case "$s" in ''|*[!0-9]*) s=0 ;; esac
                    total_ticks=$((total_ticks + u + s))
                fi
            fi
        fi
    done
    IFS="$old_ifs"
    PROC_RSS_KB="$total_rss"
    PROC_CPU_TICKS="$total_ticks"
}

emit_stat_pair() {
    local key="$1"
    read_counter_into "$SESSION_STATS_DIR/$key"
    printf 'STAT|session_%s|%s\n' "$key" "$CNT_OUT"
    read_counter_into "$LIFETIME_STATS_DIR/$key"
    printf 'STAT|lifetime_%s|%s\n' "$key" "$CNT_OUT"
}

load_device_meta_cached() {
    local line=""
    DEV_META_DEVICE="unknown"
    DEV_META_VDEVICE="unknown"
    DEV_META_MODEL="unknown"
    DEV_META_BUILD="unknown"

    if [ -r "$DEVICE_CACHE_FILE" ]; then
        IFS='|' read -r DEV_META_DEVICE DEV_META_VDEVICE DEV_META_MODEL DEV_META_BUILD < "$DEVICE_CACHE_FILE" 2>/dev/null || true
        if [ -n "$DEV_META_DEVICE" ]; then
            return 0
        fi
    fi

    if [ -x "$GETPROP_BIN" ]; then
        DEV_META_DEVICE="$("$GETPROP_BIN" ro.product.device 2>/dev/null || true)"
        DEV_META_VDEVICE="$("$GETPROP_BIN" ro.product.vendor.device 2>/dev/null || true)"
        DEV_META_MODEL="$("$GETPROP_BIN" ro.product.model 2>/dev/null || true)"
        DEV_META_BUILD="$("$GETPROP_BIN" ro.build.display.id 2>/dev/null || true)"
    fi
    sanitize_into "${DEV_META_DEVICE:-unknown}"; DEV_META_DEVICE="$SAN_OUT"
    sanitize_into "${DEV_META_VDEVICE:-unknown}"; DEV_META_VDEVICE="$SAN_OUT"
    sanitize_into "${DEV_META_MODEL:-unknown}"; DEV_META_MODEL="$SAN_OUT"
    sanitize_into "${DEV_META_BUILD:-unknown}"; DEV_META_BUILD="$SAN_OUT"

    mkdir -p "$RUN_DIR" 2>/dev/null || true
    printf '%s|%s|%s|%s\n' \
        "$DEV_META_DEVICE" "$DEV_META_VDEVICE" "$DEV_META_MODEL" "$DEV_META_BUILD" \
        > "$DEVICE_CACHE_FILE.tmp.$$" 2>/dev/null && \
        mv -f "$DEVICE_CACHE_FILE.tmp.$$" "$DEVICE_CACHE_FILE" 2>/dev/null || true
}

load_settings_cached() {
    local mode="$1"
    local now_up="$2"
    local cache_ts=0 c_sec="" c_adp=""
    SEC_TOUCH_VAL="<unset>"
    ADAPTIVE_TOUCH_VAL=""

    if [ -r "$SETTINGS_CACHE_FILE" ]; then
        IFS='|' read -r cache_ts c_sec c_adp < "$SETTINGS_CACHE_FILE" 2>/dev/null || true
        case "$cache_ts" in ''|*[!0-9]*) cache_ts=0 ;; esac
        if [ "$mode" = "fast" ] && [ "$cache_ts" -gt 0 ]; then
            if [ $((now_up - cache_ts)) -lt "$SETTINGS_CACHE_TTL" ]; then
                SEC_TOUCH_VAL="${c_sec:-<unset>}"
                ADAPTIVE_TOUCH_VAL="$c_adp"
                return 0
            fi
        fi
    fi

    if [ -x "$SETTINGS_BIN" ]; then
        c_sec="$("$SETTINGS_BIN" get secure touch_sensitivity_enabled 2>/dev/null || true)"
        sanitize_into "${c_sec:-<unset>}"; SEC_TOUCH_VAL="$SAN_OUT"
        # Query adaptive_touch_sensitivity_enabled only on full refresh if not already cached
        if [ "$mode" != "fast" ] && [ -z "$c_adp" ]; then
            c_adp="$("$SETTINGS_BIN" get secure adaptive_touch_sensitivity_enabled 2>/dev/null || true)"
            sanitize_into "$c_adp"; c_adp="$SAN_OUT"
        fi
        ADAPTIVE_TOUCH_VAL="$c_adp"
        mkdir -p "$RUN_DIR" 2>/dev/null || true
        printf '%s|%s|%s\n' "$now_up" "$SEC_TOUCH_VAL" "$ADAPTIVE_TOUCH_VAL" \
            > "$SETTINGS_CACHE_FILE.tmp.$$" 2>/dev/null && \
            mv -f "$SETTINGS_CACHE_FILE.tmp.$$" "$SETTINGS_CACHE_FILE" 2>/dev/null || true
    fi
}

cmd_inspect() {
    local mode="${1:-full}"
    local pid="" running=0 count=0 last_info="never"
    local primary_exists=0 primary_raw="<missing>" primary_norm="<missing>"
    local enabled_eff=0 force_on=0 android_on=0
    local prop_val="" gti_dir="" gti_name="" attr_path="" attr_name=""
    local line="" prop_line="" k="" v=""
    local now_up=0 start_up=0 daemon_up=0 last_up=0 since_last=-1
    local logcat_alive=0 kmsg_alive=0 guard_alive=0 lp="" kp="" gp=""
    local ts=""

    if is_daemon_running; then
        running=1
        pid="$(read_pid_file "$DAEMON_PID_FILE" 2>/dev/null || true)"
    fi

    lp="$(read_pid_file "$LOGCAT_WATCHER_PID_FILE" 2>/dev/null || true)"
    [ -n "$lp" ] && is_pid_alive "$lp" && logcat_alive=1
    kp="$(read_pid_file "$KMSG_WATCHER_PID_FILE" 2>/dev/null || true)"
    [ -n "$kp" ] && is_pid_alive "$kp" && kmsg_alive=1
    gp="$(read_pid_file "$GUARD_WATCHER_PID_FILE" 2>/dev/null || true)"
    [ -n "$gp" ] && is_pid_alive "$gp" && guard_alive=1

    read_counter_into "$COUNT_FILE"; count="$CNT_OUT"
    [ -f "$LAST_FILE" ] && read -r last_info < "$LAST_FILE" 2>/dev/null || true

    now_up="$(get_uptime_sec)"
    if [ "$running" -eq 1 ]; then
        read_counter_into "$SESSION_STATS_DIR/daemon_start_uptime"; start_up="$CNT_OUT"
        if [ "$start_up" -gt 0 ] && [ "$now_up" -ge "$start_up" ]; then
            daemon_up=$((now_up - start_up))
        fi
    fi

    read_counter_into "$SESSION_STATS_DIR/last_apply_uptime"; last_up="$CNT_OUT"
    if [ "$last_up" -gt 0 ] && [ "$now_up" -ge "$last_up" ]; then
        since_last=$((now_up - last_up))
    fi

    collect_proc_metrics
    load_device_meta_cached

    if [ -x "$GETPROP_BIN" ]; then
        prop_val="$("$GETPROP_BIN" persist.vendor.touch_sensitivity_mode 2>/dev/null || true)"
    fi
    load_settings_cached "$mode" "$now_up"

    if [ -e "$SYSFS_NODE" ]; then
        primary_exists=1
        read_sysfs_into "$SYSFS_NODE" || true
        primary_raw="$SYSFS_OUT"
        primary_norm="$(normalize_gti_val "$primary_raw")"
    fi

    if is_force_on_enabled; then
        force_on=1
    fi
    case "$prop_val" in
        1|true|on|enabled) android_on=1 ;;
        0|false|off|disabled) android_on=0 ;;
        *)
            case "$SEC_TOUCH_VAL" in
                1|true) android_on=1 ;;
                *) android_on=0 ;;
            esac
            ;;
    esac
    if [ "$force_on" -eq 1 ] || [ "$android_on" -eq 1 ]; then
        enabled_eff=1
    fi

    local mod_ver="" mod_author="" mp_line=""
    if [ -r "$MODDIR/module.prop" ]; then
        while IFS= read -r mp_line; do
            case "$mp_line" in
                version=*) mod_ver="${mp_line#version=}" ;;
                author=*)  mod_author="${mp_line#author=}" ;;
            esac
        done < "$MODDIR/module.prop"
    fi
    sanitize_into "${mod_ver:-}"; mod_ver="$SAN_OUT"
    sanitize_into "${mod_author:-Stevecaboose}"; mod_author="$SAN_OUT"

    ts="$(now_stamp)"
    sanitize_into "$last_info"; last_info="$SAN_OUT"

    printf 'META|timestamp|%s\n' "$ts"
    printf 'META|module_version|%s\n' "$mod_ver"
    printf 'META|module_author|%s\n' "$mod_author"
    printf 'META|device|%s\n' "$DEV_META_DEVICE"
    printf 'META|vendor_device|%s\n' "$DEV_META_VDEVICE"
    printf 'META|model|%s\n' "$DEV_META_MODEL"
    printf 'META|build|%s\n' "$DEV_META_BUILD"
    printf 'META|daemon_running|%s\n' "$running"
    printf 'META|daemon_pid|%s\n' "$pid"
    printf 'META|apply_count|%s\n' "$count"
    printf 'META|last_applied|%s\n' "$last_info"
    printf 'META|primary_path|%s\n' "$SYSFS_NODE"
    printf 'META|primary_exists|%s\n' "$primary_exists"
    printf 'META|primary_value|%s\n' "$primary_norm"
    printf 'META|primary_raw|%s\n' "$primary_raw"
    printf 'META|force_on|%s\n' "$force_on"
    printf 'META|android_setting_enabled|%s\n' "$android_on"
    printf 'META|enabled_effective|%s\n' "$enabled_eff"

    # Rich statistics
    printf 'STAT|system_uptime_sec|%s\n' "$now_up"
    printf 'STAT|daemon_uptime_sec|%s\n' "$daemon_up"
    printf 'STAT|since_last_apply_sec|%s\n' "$since_last"
    printf 'STAT|rss_kb|%s\n' "$PROC_RSS_KB"
    printf 'STAT|cpu_ticks|%s\n' "$PROC_CPU_TICKS"
    printf 'STAT|logcat_alive|%s\n' "$logcat_alive"
    printf 'STAT|kmsg_alive|%s\n' "$kmsg_alive"
    printf 'STAT|guard_alive|%s\n' "$guard_alive"
    read_counter_into "$SESSION_STATS_DIR/logcat_restarts"; printf 'STAT|logcat_restarts|%s\n' "$CNT_OUT"
    read_counter_into "$SESSION_STATS_DIR/kmsg_restarts"; printf 'STAT|kmsg_restarts|%s\n' "$CNT_OUT"
    read_counter_into "$SESSION_STATS_DIR/already_on"; printf 'STAT|session_already_on|%s\n' "$CNT_OUT"
    read_counter_into "$SESSION_STATS_DIR/skipped_off"; printf 'STAT|session_skipped_off|%s\n' "$CNT_OUT"
    read_counter_into "$LIFETIME_STATS_DIR/starts"; printf 'STAT|lifetime_starts|%s\n' "$CNT_OUT"

    emit_stat_pair "applies"
    emit_stat_pair "resets_caught"
    emit_stat_pair "settle_saves"
    emit_stat_pair "write_failures"
    emit_stat_pair "coalesced"
    emit_stat_pair "trig_boot"
    emit_stat_pair "trig_wake"
    emit_stat_pair "trig_fold"
    emit_stat_pair "trig_kmsg"
    emit_stat_pair "trig_guard"
    emit_stat_pair "trig_manual"

    # System properties
    if [ -x "$GETPROP_BIN" ]; then
        sanitize_into "${prop_val:-<unset>}"
        printf 'PROP|persist.vendor.touch_sensitivity_mode|%s\n' "$SAN_OUT"

        # Discover extra touch sensitivity props once per boot (or on manual full refresh)
        if [ "$mode" != "fast" ] || [ ! -f "$EXTRA_PROPS_CACHE_FILE" ]; then
            mkdir -p "$RUN_DIR" 2>/dev/null || true
            : > "$EXTRA_PROPS_CACHE_FILE.tmp.$$" 2>/dev/null || true
            "$GETPROP_BIN" 2>/dev/null | grep -E 'touch_sensitivity|screen_protector|glove_mode' 2>/dev/null | while IFS= read -r prop_line; do
                case "$prop_line" in
                    *"[persist.vendor.touch_sensitivity_mode]"*) continue ;;
                esac
                k="${prop_line#\[}"
                k="${k%%\]*}"
                v="${prop_line#*: \[}"
                v="${v%\]}"
                if [ -n "$k" ]; then
                    sanitize_into "$k"; k="$SAN_OUT"
                    sanitize_into "${v:-<empty>}"; v="$SAN_OUT"
                    printf 'PROP|%s|%s\n' "$k" "$v" >> "$EXTRA_PROPS_CACHE_FILE.tmp.$$" 2>/dev/null || true
                fi
            done
            mv -f "$EXTRA_PROPS_CACHE_FILE.tmp.$$" "$EXTRA_PROPS_CACHE_FILE" 2>/dev/null || true
        fi
        if [ -s "$EXTRA_PROPS_CACHE_FILE" ]; then
            cat "$EXTRA_PROPS_CACHE_FILE" 2>/dev/null || true
        fi
    fi

    # Android Settings database (reuses single cached/fresh query above)
    if [ -x "$SETTINGS_BIN" ]; then
        printf 'SETTING|secure/touch_sensitivity_enabled|%s\n' "$SEC_TOUCH_VAL"
        if [ -n "$ADAPTIVE_TOUCH_VAL" ] && [ "$ADAPTIVE_TOUCH_VAL" != "null" ]; then
            printf 'SETTING|secure/adaptive_touch_sensitivity_enabled|%s\n' "$ADAPTIVE_TOUCH_VAL"
        fi
    fi

    # Root filesystem GTI sysfs nodes (cover gti.1, inner gti.0, and any sibling gti.*)
    printf 'SYSFS|primary|%s|%s\n' "$SYSFS_NODE" "$primary_raw"

    if [ -d "$GTI_ROOT" ]; then
        for gti_dir in "$GTI_ROOT"/gti.*; do
            [ -d "$gti_dir" ] || continue
            gti_name="${gti_dir##*/}"
            for attr_path in "$gti_dir"/*; do
                [ -f "$attr_path" ] || continue
                attr_name="${attr_path##*/}"
                if is_safe_gti_attr "$attr_name"; then
                    read_sysfs_into "$attr_path" || true
                    printf 'SYSFS|%s|%s|%s\n' "$gti_name" "$attr_path" "$SYSFS_OUT"
                fi
            done
        done
    fi

    # Structured recent recovery events
    if [ -f "$EVENTS_FILE" ]; then
        tail -n 20 "$EVENTS_FILE" 2>/dev/null | while IFS= read -r line; do
            printf 'EVENT|%s\n' "$line"
        done
    fi

    # Recent daemon log lines
    if [ -f "$LOG_FILE" ]; then
        tail -n 25 "$LOG_FILE" 2>/dev/null | while IFS= read -r line; do
            sanitize_into "$line"
            printf 'LOG|%s\n' "$SAN_OUT"
        done
    fi
}

case "${1:-}" in
    start)       cmd_start ;;
    stop)        cmd_stop ;;
    restart)
        cmd_restart
        if [ "${2:-}" = "inspect" ]; then
            cmd_inspect fast
        fi
        ;;
    run)         cmd_run ;;
    status)      cmd_status ;;
    apply)       write_sysfs_once "manual" 1 ;;
    set-node)    cmd_set_node "${2:-}" "${3:-}" ;;
    force-on)    cmd_force_on "${2:-}" "${3:-}" ;;
    reset-stats) cmd_reset_stats "${2:-session}" "${3:-}" ;;
    inspect)     cmd_inspect "${2:-full}" ;;
    action)      cmd_action ;;
    *)
        echo "Usage: $0 {start|stop|restart [inspect]|status|apply|set-node <0|1> [inspect]|force-on <0|1> [inspect]|reset-stats [session|all] [inspect]|inspect [full|fast]|action}" >&2
        exit 1
        ;;
esac
