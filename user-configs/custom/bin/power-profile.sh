#!/bin/bash
# ==============================================================================
# Multi-Aspect Power Profile Manager
# ==============================================================================
# Manages ACPI Platform Profiles, CPU Frequency Capping, Dynamic Boost, EPP,
# and GPU Core Frequency Clocks across system power profiles.
# Reads declarative profile definitions from power-profiles.conf via crudini.
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

# --- TOP-LEVEL SCRIPT CONSTANTS ---
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly DEFAULT_CONFIG="${SCRIPT_DIR}/../power-profiles.conf"
readonly FALLBACK_CONFIG="${SCRIPT_DIR}/../../../init/configs/power-profiles.conf.default"

# Resolve non-root user home safely even under sudo
ACTUAL_USER="${SUDO_USER:-$USER}"
USER_HOME=$(getent passwd "$ACTUAL_USER" 2>/dev/null | cut -d: -f6 || echo "$HOME")
readonly STATE_DIR="${USER_HOME}/.local/state/os-configs"
readonly STATE_FILE="${STATE_DIR}/power-profile.state"

# Sysfs hardware interfaces
readonly ACPI_PROFILE_PATH="/sys/firmware/acpi/platform_profile"
readonly ACPI_CHOICES_PATH="/sys/firmware/acpi/platform_profile_choices"
readonly CPU_BOOST_PATH="/sys/devices/system/cpu/cpufreq/boost"
readonly CPU_EPP_AVAIL="/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_available_preferences"
readonly CPU_AMD_MAX_FREQ="/sys/devices/system/cpu/cpu0/cpufreq/amd_pstate_max_freq"
readonly CPU_FREQ_MAX_AVAIL="/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq"
readonly CPU_FREQ_MIN_AVAIL="/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_min_freq"

# --- HELPER FUNCTIONS ---

require_root() {
    if [[ $EUID -ne 0 ]]; then
        echo "Error: Root privileges required. Run with: sudo $0 $*" >&2
        exit 1
    fi
}

get_config_path() {
    if [[ -f "$DEFAULT_CONFIG" ]]; then
        echo "$DEFAULT_CONFIG"
    elif [[ -f "$FALLBACK_CONFIG" ]]; then
        echo "$FALLBACK_CONFIG"
    else
        echo ""
    fi
}

get_config_val() {
    local section="$1"
    local key="$2"
    local default_val="$3"
    local cfg
    cfg=$(get_config_path)

    if [[ -n "$cfg" ]] && command -v crudini >/dev/null 2>&1; then
        local val
        val=$(crudini --get "$cfg" "$section" "$key" 2>/dev/null || echo "")
        if [[ -n "$val" ]]; then
            echo "$val"
            return 0
        fi
    fi
    echo "$default_val"
}

# Check NVIDIA GPU is available and responding
has_nvidia_gpu() {
    command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1
}

# Wait up to ~10s for NVIDIA driver to become available (used during boot)
wait_for_nvidia() {
    local retries=5
    local delay=2
    while (( retries-- > 0 )); do
        if has_nvidia_gpu; then
            return 0
        fi
        sleep "$delay"
    done
    return 1
}

get_hw_min_mhz() {
    local min_khz
    min_khz=$(cat "$CPU_FREQ_MIN_AVAIL" 2>/dev/null || echo "400000")
    echo $(( min_khz / 1000 ))
}

get_hw_max_mhz() {
    local max_khz
    # Prefer true hardware maximum boost clock from amd_pstate_max_freq if present
    if [[ -f "$CPU_AMD_MAX_FREQ" ]]; then
        max_khz=$(cat "$CPU_AMD_MAX_FREQ" 2>/dev/null || echo "4280000")
    else
        max_khz=$(cat "$CPU_FREQ_MAX_AVAIL" 2>/dev/null || echo "4280000")
    fi
    echo $(( max_khz / 1000 ))
}

get_power_source() {
    local online
    online=$(cat /sys/class/power_supply/AC*/online 2>/dev/null || echo 1)
    if [[ "$online" -eq 1 ]]; then
        echo "AC Charger"
    else
        echo "Battery"
    fi
}

# --- VALIDATION HELPERS ---

validate_acpi_mode() {
    local mode="$1"
    local choices
    choices=$(cat "$ACPI_CHOICES_PATH" 2>/dev/null || echo "low-power balanced performance")
    if ! [[ " $choices " =~ [[:space:]]${mode}[[:space:]] ]]; then
        echo "Error: Invalid ACPI mode '$mode'. Valid choices: $choices" >&2
        return 1
    fi
    return 0
}

validate_freq() {
    local freq_str="$1"
    local num_val
    num_val=$(echo "$freq_str" | grep -o -E '^[0-9]+' || echo "")
    if [[ -z "$num_val" ]]; then
        echo "Error: Invalid frequency format '$freq_str'. Must be e.g. 3500MHz" >&2
        return 1
    fi
    local min_mhz max_mhz
    min_mhz=$(get_hw_min_mhz)
    max_mhz=$(get_hw_max_mhz)
    if (( num_val < min_mhz || num_val > max_mhz )); then
        echo "Warning: Frequency ${num_val}MHz is outside detected hardware limits (${min_mhz}MHz - ${max_mhz}MHz)." >&2
    fi
    return 0
}

validate_gpu_freq() {
    local gpu_str="$1"
    if [[ "$gpu_str" == "0" || "$gpu_str" == "auto" || -z "$gpu_str" ]]; then
        return 0
    fi
    local num_val
    num_val=$(echo "$gpu_str" | grep -o -E '^[0-9]+' || echo "")
    if [[ -z "$num_val" ]]; then
        echo "Error: Invalid GPU frequency format '$gpu_str'. Must be e.g. 1200MHz, 0, or auto" >&2
        return 1
    fi
    return 0
}

validate_epp() {
    local epp="$1"
    local allowed="default power balance_power balance_performance performance"
    if ! [[ " $allowed " =~ [[:space:]]${epp}[[:space:]] ]]; then
        echo "Error: Invalid EPP preference '$epp'. Allowed choices: $allowed" >&2
        return 1
    fi
    return 0
}

validate_boost() {
    local boost="$1"
    if [[ "$boost" != "0" && "$boost" != "1" ]]; then
        echo "Error: Invalid boost value '$boost'. Must be 0 (Disabled) or 1 (Enabled)." >&2
        return 1
    fi
    return 0
}

# --- GPU DISPLAY HELPER ---
# Formats a raw gpu_freq config value (e.g. "1200MHz" or "0") into a human-readable display string.
format_gpu_display() {
    local raw="$1"
    if [[ "$raw" == "auto" ]]; then
        echo "auto (Driver-managed)"
        return 0
    fi
    local num
    num=$(echo "$raw" | grep -o -E '^[0-9]+' || echo "0")
    if [[ "$num" -eq 0 ]]; then
        echo "0 (Unconstrained)"
    else
        echo "${num}MHz"
    fi
}

# --- STATUS & DISPLAY ROUTINE ---

show_status() {
    local saved_profile="unknown"
    if [[ -f "$STATE_FILE" ]]; then
        saved_profile=$(grep "^ACTIVE_PROFILE=" "$STATE_FILE" 2>/dev/null | cut -d= -f2 | tr -d '"' || echo "unknown")
    fi

    local cur_acpi cur_acpi_choices cur_boost cur_max_khz cur_max_mhz cur_cur_mhz cur_epp cur_epp_avail
    cur_acpi=$(cat "$ACPI_PROFILE_PATH" 2>/dev/null || echo "N/A")
    cur_acpi_choices=$(cat "$ACPI_CHOICES_PATH" 2>/dev/null || echo "low-power balanced performance custom")
    cur_boost=$(cat "$CPU_BOOST_PATH" 2>/dev/null || echo "1")
    cur_max_khz=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq 2>/dev/null || echo "0")
    cur_max_mhz=$(( cur_max_khz / 1000 ))
    cur_cur_mhz=$(cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq 2>/dev/null \
        | awk '{s+=$1; n++} END {if(n>0) printf "%.0f", s/n/1000; else print "0"}')
    cur_epp=$(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference 2>/dev/null || echo "N/A")
    cur_epp_avail=$(cat "$CPU_EPP_AVAIL" 2>/dev/null || echo "power balance_power balance_performance performance")
    local min_mhz max_mhz pwr_src
    min_mhz=$(get_hw_min_mhz)
    max_mhz=$(get_hw_max_mhz)
    pwr_src=$(get_power_source)

    echo "Power Profile: ${saved_profile^^} (Saved: $saved_profile)"
    echo "  ACPI        : $cur_acpi (available: $cur_acpi_choices)"
    echo "  CPU Limit   : ${cur_max_mhz}MHz (hardware: ${min_mhz}MHz - ${max_mhz}MHz, current: ${cur_cur_mhz}MHz)"
    echo "  Boost       : $cur_boost (available: 0, 1)"
    echo "  EPP         : $cur_epp (available: $cur_epp_avail)"
    if has_nvidia_gpu; then
        local gpu_csv cur_gpu_mhz max_gpu_mhz pwr_draw pwr_enf pwr_def pwr_max nv_powerd_state
        gpu_csv=$(nvidia-smi --query-gpu=clocks.current.graphics,clocks.max.graphics,power.draw,enforced.power.limit,power.default_limit,power.max_limit --format=csv,noheader,nounits 2>/dev/null | head -n 1 || echo "")
        IFS=',' read -r cur_gpu_mhz max_gpu_mhz pwr_draw pwr_enf pwr_def pwr_max <<< "${gpu_csv// /}"
        cur_gpu_mhz="${cur_gpu_mhz:-0}"
        max_gpu_mhz="${max_gpu_mhz:-N/A}"
        pwr_draw="${pwr_draw:-N/A}"
        pwr_enf="${pwr_enf:-N/A}"
        pwr_def="${pwr_def:-N/A}"
        pwr_max="${pwr_max:-N/A}"
        nv_powerd_state=$(systemctl is-active nvidia-powerd.service 2>/dev/null || true)
        if [[ "$nv_powerd_state" != "active" ]]; then
            local nv_enabled
            nv_enabled=$(systemctl is-enabled nvidia-powerd.service 2>/dev/null || true)
            [[ -n "$nv_enabled" ]] && nv_powerd_state="${nv_powerd_state:-inactive} (${nv_enabled})"
        fi
        echo "  GPU Clock   : Current: ${cur_gpu_mhz}MHz (max boost: ${max_gpu_mhz}MHz)"
        echo "  GPU Power   : ${pwr_draw}W (enforced: ${pwr_enf}W / default: ${pwr_def}W / max: ${pwr_max}W, nvidia-powerd: ${nv_powerd_state})"
    fi
    echo "  Power Source: $pwr_src"
}

# --- APPLICATION ROUTINE ---

apply_profile() {
    local target_profile="$1"
    require_root "$@"

    # Validate profile name
    case "$target_profile" in
        quiet|balanced|performance) ;;
        *)
            echo "Error: Unknown profile '$target_profile'. Available: quiet, balanced, performance" >&2
            exit 1
            ;;
    esac

    # Per-profile fallback defaults (used when key is absent from config file)
    local default_acpi default_freq default_boost default_epp default_gpu
    case "$target_profile" in
        quiet)       default_acpi="low-power";  default_freq="3300MHz"; default_boost="0"; default_epp="power";               default_gpu="auto" ;;
        balanced)    default_acpi="balanced";    default_freq="3500MHz"; default_boost="1"; default_epp="balance_performance"; default_gpu="auto" ;;
        performance) default_acpi="performance"; default_freq="3750MHz"; default_boost="1"; default_epp="balance_performance"; default_gpu="auto" ;;
    esac

    # Read all values from config (one get_config_val call per key, profile name as section)
    local target_acpi target_freq target_boost target_epp target_gpu_raw
    target_acpi=$(get_config_val    "$target_profile" "acpi"     "$default_acpi")
    target_freq=$(get_config_val    "$target_profile" "freq"     "$default_freq")
    target_boost=$(get_config_val   "$target_profile" "boost"    "$default_boost")
    target_epp=$(get_config_val     "$target_profile" "epp"      "$default_epp")
    target_gpu_raw=$(get_config_val "$target_profile" "gpu_freq" "$default_gpu")

    # Validate all values before touching any hardware
    validate_acpi_mode "$target_acpi"
    validate_freq      "$target_freq"
    validate_boost     "$target_boost"
    validate_epp       "$target_epp"
    validate_gpu_freq  "$target_gpu_raw"

    # Capture old state for transition display
    local old_acpi old_freq_khz old_freq_mhz old_boost old_epp
    old_acpi=$(cat "$ACPI_PROFILE_PATH" 2>/dev/null || echo "unknown")
    old_freq_khz=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq 2>/dev/null || echo "0")
    old_freq_mhz=$(( old_freq_khz / 1000 ))
    old_boost=$(cat "$CPU_BOOST_PATH" 2>/dev/null || echo "1")
    old_epp=$(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference 2>/dev/null || echo "unknown")

    # Derive old GPU display from last saved profile's config value
    local old_profile="unknown"
    [[ -f "$STATE_FILE" ]] && old_profile=$(grep "^ACTIVE_PROFILE=" "$STATE_FILE" 2>/dev/null | cut -d= -f2 | tr -d '"' || echo "unknown")
    local old_gpu_raw="0"
    [[ "$old_profile" != "unknown" ]] && old_gpu_raw=$(get_config_val "$old_profile" "gpu_freq" "0")
    local old_gpu_display new_gpu_display
    old_gpu_display=$(format_gpu_display "$old_gpu_raw")

    # 1. Apply ACPI Platform Profile
    echo "$target_acpi" > "$ACPI_PROFILE_PATH" 2>/dev/null \
        || echo "Warning: Failed to write $target_acpi to $ACPI_PROFILE_PATH" >&2

    # 2. Apply CPU Governor and Boost before settling
    local g
    for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        [[ -f "$g" ]] && echo "powersave" > "$g" 2>/dev/null || true
    done
    echo "$target_boost" > "$CPU_BOOST_PATH" 2>/dev/null \
        || echo "Warning: Failed to write boost=$target_boost" >&2

    # 3. Apply EPP Silicon Bias across all cores
    local f
    for f in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
        [[ -f "$f" ]] && echo "$target_epp" > "$f" 2>/dev/null || true
    done

    # 4. Apply GPU Frequency Limit (only when gpu_freq is not 'auto')
    if [[ "$target_gpu_raw" == "auto" ]]; then
        new_gpu_display=$(format_gpu_display "$target_gpu_raw")
    elif has_nvidia_gpu; then
        local num_gpu
        num_gpu=$(echo "$target_gpu_raw" | grep -o -E '^[0-9]+' || echo "0")
        if [[ "$num_gpu" -eq 0 ]]; then
            nvidia-smi -rgc >/dev/null 2>&1 || true
        else
            nvidia-smi -lgc 0,"$num_gpu" >/dev/null 2>&1 || true
        fi
        new_gpu_display=$(format_gpu_display "$target_gpu_raw")
    else
        new_gpu_display="N/A (no GPU)"
    fi

    # 5. Settle delay to let firmware/ACPI/boost transitions complete before locking ceiling
    sleep 0.2

    # 6. Apply CPU Frequency Cap across all cores (Enforced LAST so ACPI/boost cannot overwrite it)
    local target_khz
    target_khz=$(echo "$target_freq" | grep -o -E '^[0-9]+' | awk '{print $1 * 1000}')
    if [[ -n "$target_khz" ]]; then
        local max_f
        for max_f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_max_freq; do
            [[ -f "$max_f" ]] && echo "$target_khz" > "$max_f" 2>/dev/null || true
        done

        # 7. Verification: re-assert sysfs on any core where kernel/firmware reverted scaling_max_freq
        local drifted=0
        for max_f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_max_freq; do
            if [[ -f "$max_f" ]] && [[ "$(cat "$max_f" 2>/dev/null || echo "0")" -ne "$target_khz" ]]; then
                drifted=1
                break
            fi
        done
        if [[ "$drifted" -eq 1 ]]; then
            for max_f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_max_freq; do
                [[ -f "$max_f" ]] && echo "$target_khz" > "$max_f" 2>/dev/null || true
            done
        fi
    fi

    # 6. Persist runtime state to XDG state file
    mkdir -p "$STATE_DIR"
    cat > "$STATE_FILE" << EOF
ACTIVE_PROFILE="$target_profile"
LAST_SWITCHED="$(date '+%Y-%m-%d %H:%M:%S')"
EOF
    chown -R "${ACTUAL_USER}:${ACTUAL_USER}" "$STATE_DIR" 2>/dev/null || true
    chmod 644 "$STATE_FILE" 2>/dev/null || true

    # Capture verified new max frequency
    local new_freq_khz new_freq_mhz
    new_freq_khz=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq 2>/dev/null || echo "0")
    new_freq_mhz=$(( new_freq_khz / 1000 ))

    # Transition output (old -> new for every parameter)
    echo "Switched to [${target_profile^^}] profile:"
    echo "  ACPI  : $old_acpi -> $target_acpi"
    echo "  CPU   : ${old_freq_mhz}MHz -> ${new_freq_mhz}MHz (boost: $old_boost -> $target_boost)"
    echo "  EPP   : $old_epp -> $target_epp"
    echo "  GPU   : $old_gpu_display -> $new_gpu_display"
}

restore_on_boot() {
    require_root "$@"

    local target_profile=""
    if [[ -f "$STATE_FILE" ]]; then
        target_profile=$(grep "^ACTIVE_PROFILE=" "$STATE_FILE" 2>/dev/null | cut -d= -f2 | tr -d '"' || echo "")
    fi

    # If no saved state, select default based on current power source
    if [[ -z "$target_profile" ]]; then
        if [[ $(get_power_source) == "AC Charger" ]]; then
            target_profile="balanced"
        else
            target_profile="quiet"
        fi
    fi

    # Wait for NVIDIA only if the target profile explicitly manages GPU clocks
    local target_gpu_cfg
    target_gpu_cfg=$(get_config_val "$target_profile" "gpu_freq" "auto")
    if [[ "$target_gpu_cfg" != "auto" ]] && command -v nvidia-smi >/dev/null 2>&1 && ! nvidia-smi >/dev/null 2>&1; then
        echo "Note: Waiting for NVIDIA driver to become ready (up to 10s)..." >&2
        wait_for_nvidia || echo "Warning: NVIDIA driver not ready after 10s \u2014 GPU clock will not be applied." >&2
    fi

    apply_profile "$target_profile" || {
        echo "Warning: Failed to apply power profile '$target_profile' during startup. Continuing boot." >&2
        return 0
    }
    return 0
}

# --- SUBCOMMAND DISPATCH ---
action="${1:-status}"
case "$action" in
    status)
        show_status
        ;;
    quiet|balanced|performance)
        apply_profile "$action"
        ;;
    restore)
        restore_on_boot "$@"
        ;;
    auto)
        if [[ $(get_power_source) == "AC Charger" ]]; then
            apply_profile "balanced"
        else
            apply_profile "quiet"
        fi
        ;;
    *)
        echo "Usage: $0 {quiet|balanced|performance|status|restore|auto}" >&2
        exit 1
        ;;
esac
