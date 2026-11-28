#!/usr/bin/env bash
set -euo pipefail

# Run as an executable or with bash, not by sourcing from zsh.
# Release both dock links together, then restore them from left to right.
# Keep another display enabled throughout; desktop-only layouts cycle singly.
# DISPLAY_EXTERNAL_SETTLE_SECONDS is a verification timeout, not a fixed sleep.
sleep_seconds="${DISPLAY_RESET_SLEEP_SECONDS:-2}"
restore_delay_seconds="${DISPLAY_RESTORE_DELAY_SECONDS:-1}"
settle_seconds="${DISPLAY_EXTERNAL_SETTLE_SECONDS:-3}"
command_timeout_seconds="${DISPLAY_RESET_COMMAND_TIMEOUT_SECONDS:-8}"
dpms_reset="${DISPLAY_RESET_DPMS:-0}"
dpms_sleep_seconds="${DISPLAY_DPMS_RESET_SLEEP_SECONDS:-0.5}"
debug=0
dry_run=0
backend=""
recovery_needed=0
power_off=0
restore_args=()
outputs=()

usage() {
  cat <<'EOF'
Usage: reset-external-displays.sh [--debug] [--dry-run] [OUTPUT ...]

Disable dock outputs together, then restore them from left to right.
If no other display can stay enabled, cycle the externals individually.
With two externals and an active laptop panel, the first external goes in
the middle (primary), the second on the left, and the panel on the right.
Automatic selection orders externals by connector name (DP-7 before DP-8),
so backend enumeration changes cannot swap their desktops. Pass OUTPUTs
explicitly to choose a different order.
Other configurations retain their saved positions.
If an external advertises only 640x480, stop before changing displays:
monitor detection may need a physical cable reconnect or dock power cycle.

  --debug    Print commands and display state for troubleshooting.
  --dry-run  Show the planned changes without changing displays.

DISPLAY_RESET_SLEEP_SECONDS             Off interval (default: 2)
DISPLAY_EXTERNAL_SETTLE_SECONDS         Verification timeout (default: 3)
DISPLAY_RESTORE_DELAY_SECONDS           Gap between links / before retry (default: 1)
DISPLAY_RESET_COMMAND_TIMEOUT_SECONDS   Limit per command (default: 8)
DISPLAY_RESET_DPMS=1                    Also cycle power on ALL displays (opt-in)
DISPLAY_DPMS_RESET_SLEEP_SECONDS        Power-off interval (default: 0.5)
EOF
}

while (($#)); do
  case "$1" in
    --debug) debug=1; shift ;;
    --dry-run) dry_run=1; shift ;;
    --help|-h) usage; exit 0 ;;
    --) shift; break ;;
    -*) echo "Unknown option: $1" >&2; exit 2 ;;
    *) break ;;
  esac
done

is_internal_output() {
  case "$1" in
    eDP*|LVDS*|DSI*) return 0 ;;
    *) return 1 ;;
  esac
}

select_default_outputs() {
  # KScreen enumeration follows output priority and can change after reconnects.
  # Connector order is independent of that state; explicit arguments bypass it.
  mapfile -t outputs < <(printf '%s\n' "$@" | LC_ALL=C sort -V)
}

display_command() {
  if ((debug)); then
    printf '[%ss]' "$SECONDS" >&2
    printf ' %q' "$@" >&2
    printf '\n' >&2
  fi
  timeout --kill-after=1 "${command_timeout_seconds}s" "$@"
}

apply() {
  if ((dry_run)); then
    printf 'Would run:'
    printf ' %q' "$@"
    printf '\n'
  else
    display_command "$@"
  fi
}

recover() {
  local status=$?
  local restored=1 state output
  trap - EXIT INT TERM
  if ((recovery_needed)); then
    echo "Reset interrupted or failed; restoring display configuration..." >&2
    if ((power_off)); then display_command kscreen-doctor --dpms on || true; fi
    if ! display_command "$backend" "${restore_args[@]}"; then restored=0; fi
    # Some kscreen-doctor failures return success. Check the resulting state
    # before trusting recovery, too, so a parsing error cannot leave it off.
    if [[ "$backend" == kscreen-doctor ]]; then
      if state="$(display_command kscreen-doctor --outputs | kscreen_state)"; then
        for output in "${outputs[@]}"; do
          if ! kscreen_matches "$state" "$output" 1; then restored=0; fi
        done
      else
        restored=0
      fi
    fi
    if ((!restored)); then
      echo "Full restore failed; attempting to enable each external." >&2
      for output in "${outputs[@]}"; do
        if [[ "$backend" == kscreen-doctor ]]; then
          display_command kscreen-doctor "output.${output}.enable" || true
        else
          display_command xrandr --output "$output" --auto || true
        fi
      done
    fi
  fi
  exit "$status"
}

# Normalize the installed kscreen-doctor text format once, including disabled
# outputs (which may have neither an active mode nor useful geometry).
kscreen_state() {
  sed -E $'s/\x1b\\[[0-9;]*[[:alpha:]]//g' |
    awk '
      function flush(    selected, dimensions, logical_width) {
        if (!name) return
        selected=(current != "" ? current : (preferred != "" ? preferred : first))
        split(selected, dimensions, /[x@]/)
        logical_width=width
        if (!enabled || logical_width <= 0) {
          logical_width=int(((rotation == 2 || rotation == 8) ? dimensions[2] : dimensions[1]) / scale + 0.5)
        }
        print name "|" id "|" connected "|" enabled "|" selected "|" position "|" logical_width "|" scale "|" priority "|" mode_ids[name, selected] "|" fallback_only
      }
      $1 == "Output:" {
        flush()
        id=$2; name=$3; connected=0; enabled=0
        current=""; preferred=""; first=""; position="0,0"
        width=0; scale=1; priority=0; rotation=1; fallback_only=1
        next
      }
      $1 == "connected" { connected=1 }
      $1 == "enabled" { enabled=1 }
      $1 == "primary" { priority=1 }
      $1 == "priority" { priority=$2 }
      $1 == "Modes:" {
        for (i=2; i<=NF; i++) {
          if ($i !~ /^[^:]+:[0-9]+x[0-9]+@/) continue
          mode=$i; sub(/^[^:]+:/, "", mode); gsub(/[*!]/, "", mode)
          if (mode !~ /^640x480@/) fallback_only=0
          mode_id=$i; sub(/:.*/, "", mode_id); mode_ids[name, mode]=mode_id
          if (first == "") first=mode
          if ($i ~ /\*/) current=mode
          if ($i ~ /!/ && preferred == "") preferred=mode
        }
      }
      $1 == "Geometry:" { position=$2; split($3, size, "x"); width=size[1] }
      $1 == "Scale:" && $2 > 0 { scale=$2 + 0 }
      $1 == "Rotation:" { rotation=$2 }
      END { flush() }
    '
}

# These arrays always hold the pre-reset snapshot, even while polling updates.
declare -A modes=() mode_ids=() positions=() widths=() scales=() active=() names=() fallback_modes=()

kscreen_matches() {
  local state="$1" output="$2" wanted="$3" check_layout="${4:-0}" primary_output="${5:-}"
  local name id connected enabled mode position width scale priority mode_id fallback_only
  while IFS='|' read -r name id connected enabled mode position width scale priority mode_id fallback_only; do
    [[ "$name" == "$output" ]] || continue
    [[ "$connected" == 1 && "$enabled" == "$wanted" ]] || return 1
    if [[ "$wanted" == 1 ]]; then
      [[ "$mode" == "${modes[$output]}" ]] || return 1
      if ((check_layout)); then
        [[ "$position" == "${positions[$output]}" && "$scale" == "${scales[$output]}" ]] || return 1
        if [[ "$output" == "$primary_output" && "$priority" != 1 ]]; then return 1; fi
      fi
    fi
    return 0
  done <<< "$state"
  return 1
}

wait_for_kscreen() {
  local output="$1" wanted="$2" state
  local deadline=$((SECONDS + settle_seconds))
  while :; do
    if state="$(display_command kscreen-doctor --outputs | kscreen_state)" &&
      kscreen_matches "$state" "$output" "$wanted"; then
      return 0
    fi
    if ((SECONDS >= deadline)); then
      echo "Timed out waiting for $output to reach the requested state ($wanted)." >&2
      return 1
    fi
    sleep 0.2
  done
}

wait_for_kscreen_layout() {
  local primary_output="$1" state output matched
  shift
  local deadline=$((SECONDS + settle_seconds))
  while :; do
    matched=1
    if state="$(display_command kscreen-doctor --outputs | kscreen_state)"; then
      for output in "$@"; do
        if ! kscreen_matches "$state" "$output" 1 1 "$primary_output"; then matched=0; break; fi
      done
      if ((matched)); then return 0; fi
    fi
    if ((SECONDS >= deadline)); then
      echo "Final display configuration did not settle into the requested layout." >&2
      return 1
    fi
    sleep 0.2
  done
}

kscreen_output_args() {
  local output="$1"
  # Mode arguments are dot-delimited: a refresh rate such as @60.10 is not
  # accepted by this kscreen-doctor version. Use the backend mode ID instead.
  output_args=("output.${output}.enable" "output.${output}.mode.${mode_ids[$output]}"
    "output.${output}.position.${positions[$output]}" "output.${output}.scale.${scales[$output]}")
}

reset_with_kscreen_doctor() {
  local snapshot state name id connected enabled mode position width scale priority mode_id fallback_only
  local output main_output="" primary_output="" key reset_together=0 index
  local -a connected_outputs=() output_args=() layout_outputs=() disable_args=() restore_order=()
  local -A selected=() saved_positions=()

  snapshot="$(display_command kscreen-doctor --outputs)"
  state="$(printf '%s\n' "$snapshot" | kscreen_state)"
  if ((debug)); then printf '%s\n' "$snapshot" >&2; fi
  while IFS='|' read -r name id connected enabled mode position width scale priority mode_id fallback_only; do
    [[ "$connected" == 1 ]] || continue
    names["$name"]="$name"; names["$id"]="$name"
    modes["$name"]="$mode"; positions["$name"]="$position"; widths["$name"]="$width"
    mode_ids["$name"]="$mode_id"
    fallback_modes["$name"]="$fallback_only"
    saved_positions["$name"]="$position"
    scales["$name"]="$scale"; active["$name"]="$enabled"
    if [[ "$enabled" == 1 ]]; then
      if is_internal_output "$name"; then main_output="$name"; fi
      if [[ "$priority" == 1 ]]; then primary_output="$name"; fi
    fi
    if ! is_internal_output "$name"; then connected_outputs+=("$name"); fi
  done <<< "$state"

  if (($#)); then
    for key in "$@"; do
      output="${names[$key]:-}"
      if [[ -z "$output" ]] || is_internal_output "$output"; then
        echo "Not a connected external output: $key" >&2
        return 1
      fi
      if [[ -z "${selected[$output]:-}" ]]; then outputs+=("$output"); selected["$output"]=1; fi
    done
  else
    if ((${#connected_outputs[@]})); then select_default_outputs "${connected_outputs[@]}"; fi
  fi
  if ((${#outputs[@]} == 0)); then echo "No connected external displays found." >&2; return 1; fi
  for output in "${outputs[@]}"; do
    if [[ -z "${modes[$output]}" || -z "${mode_ids[$output]}" || "${widths[$output]}" -le 0 ]]; then
      echo "Could not determine a usable mode for $output; displays have not been changed." >&2
      return 1
    fi
    if [[ "${fallback_modes[$output]}" == 1 ]]; then
      echo "$output advertises only 640x480; monitor detection appears stuck in a fallback state." >&2
      echo "Displays have not been changed. Reconnect the display cables; if using a dock, disconnect its USB-C and power for 30 seconds, then reconnect power and USB-C." >&2
      echo "Run this script again after the monitors advertise their normal resolutions." >&2
      return 1
    fi
  done
  layout_outputs=("${outputs[@]}")
  restore_order=("${outputs[@]}")

  # Retain the established dock arrangement. Do not enable a closed laptop
  # panel, or treat a selected external as its own anchor on a desktop.
  if ((${#outputs[@]} == 2)) && [[ -n "$main_output" ]]; then
    positions["$main_output"]="$((widths[${outputs[0]}] + widths[${outputs[1]}])),0"
    positions["${outputs[1]}"]="0,0"
    positions["${outputs[0]}"]="${widths[${outputs[1]}]},0"
    primary_output="${outputs[0]}"
    kscreen_output_args "$main_output"
    restore_args+=("${output_args[@]}")
    layout_outputs+=("$main_output")
    restore_order=("${outputs[1]}" "${outputs[0]}")
  fi
  for output in "${outputs[@]}"; do
    kscreen_output_args "$output"
    restore_args+=("${output_args[@]}")
  done
  if [[ -n "$primary_output" ]]; then restore_args+=("output.${primary_output}.primary"); fi

  # Do not turn off the last active screen. With a laptop panel available,
  # dropping BOTH dock outputs is necessary to release this dock display path;
  # cycling a single output did not recover the picture in live testing.
  for name in "${!active[@]}"; do
    if [[ "${active[$name]}" == 1 && " ${outputs[*]} " != *" $name "* ]]; then reset_together=1; fi
  done
  echo "Resetting external displays: ${outputs[*]}"
  if ((!dry_run)); then recovery_needed=1; fi

  # DPMS is global on current KWin; --dpms-excluded is not reliable. It is
  # opt-in because the normal link reset recovered this dock without it.
  if [[ "$dpms_reset" != 0 ]]; then
    echo "Cycling power on all displays..."
    if ((!dry_run)); then power_off=1; fi
    apply kscreen-doctor --dpms off
    if ((!dry_run)); then sleep "$dpms_sleep_seconds"; fi
    apply kscreen-doctor --dpms on
    power_off=0
  fi

  if ((reset_together)); then
    for output in "${outputs[@]}"; do disable_args+=("output.${output}.disable"); done
    apply kscreen-doctor "${disable_args[@]}"
    if ((!dry_run)); then
      for output in "${outputs[@]}"; do wait_for_kscreen "$output" 0; done
      sleep "$sleep_seconds"
    fi
  fi

  for index in "${!restore_order[@]}"; do
    output="${restore_order[$index]}"
    if ((!reset_together)); then
      apply kscreen-doctor "output.${output}.disable"
      if ((!dry_run)); then wait_for_kscreen "$output" 0; sleep "$sleep_seconds"; fi
    fi
    kscreen_output_args "$output"
    # Preserve this output during its link reset; apply the final dock layout
    # only when all links are enabled, avoiding intermediate layout changes.
    output_args[2]="output.${output}.position.${saved_positions[$output]}"
    if ! apply kscreen-doctor "${output_args[@]}" ||
      { ((!dry_run)) && ! wait_for_kscreen "$output" 1; }; then
      echo "Retrying restore of $output..." >&2
      sleep "$restore_delay_seconds"
      apply kscreen-doctor "${output_args[@]}"
      wait_for_kscreen "$output" 1
    fi
    # A brief gap between links worked in live testing; there is no fixed
    # eight-second settle sleep after each external, or any sleep after the last.
    if ((!dry_run && index + 1 < ${#restore_order[@]})); then sleep "$restore_delay_seconds"; fi
  done

  # KWin may normalize positions while an output is disabled. Set the full
  # arrangement in one atomic transaction once every external is enabled.
  apply kscreen-doctor "${restore_args[@]}"
  if ((!dry_run)); then
    wait_for_kscreen_layout "$primary_output" "${layout_outputs[@]}"
  fi
  recovery_needed=0
}

xrandr_state() {
  awk '
    function flush() {
      if (name) print name "|" connected "|" mode "|" rate "|" position "|" width "|" primary
    }
    /^[^[:space:]]/ {
      flush()
      name=$1; connected=($2 == "connected"); mode=""; rate=""; position=""; width=0; primary=0
      for (i=3; i<=NF; i++) {
        if ($i == "primary") primary=1
        if (match($i, /^([0-9]+)x([0-9]+)([+-][0-9]+)([+-][0-9]+)$/, geometry)) {
          width=geometry[1]; x=geometry[3]; y=geometry[4]
          sub(/^\+/, "", x); sub(/^\+/, "", y); position=x "x" y
        }
      }
      next
    }
    connected && $1 ~ /^[0-9]+x[0-9]+$/ {
      if (mode == "" || $0 ~ /\*/) {
        mode=$1; rate=$2; gsub(/[+*]/, "", rate)
        if ($0 ~ /\*/) {
          for (i=2; i<=NF; i++) if ($i ~ /\*/) { rate=$i; gsub(/[+*]/, "", rate) }
          next
        }
      }
    }
    END { flush() }
  '
}

reset_with_xrandr() {
  local snapshot state name connected mode rate position width primary output key main_output="" primary_output=""
  local -a connected_outputs=() output_args=()
  local -A rates=() selected=()
  snapshot="$(display_command xrandr --query)"
  if ((debug)); then printf '%s\n' "$snapshot" >&2; fi
  state="$(printf '%s\n' "$snapshot" | xrandr_state)"
  while IFS='|' read -r name connected mode rate position width primary; do
    [[ "$connected" == 1 ]] || continue
    modes["$name"]="$mode"; positions["$name"]="$position"; widths["$name"]="$width"; rates["$name"]="$rate"
    if [[ -n "$position" ]] && is_internal_output "$name"; then main_output="$name"; fi
    if [[ "$primary" == 1 ]]; then primary_output="$name"; fi
    if ! is_internal_output "$name"; then connected_outputs+=("$name"); fi
  done <<< "$state"
  if (($#)); then
    for key in "$@"; do
      if [[ -z "${modes[$key]:-}" ]] || is_internal_output "$key"; then
        echo "Not a connected external output: $key" >&2; return 1
      fi
      if [[ -z "${selected[$key]:-}" ]]; then outputs+=("$key"); selected["$key"]=1; fi
    done
  else
    if ((${#connected_outputs[@]})); then select_default_outputs "${connected_outputs[@]}"; fi
  fi
  if ((${#outputs[@]} == 0)); then echo "No connected external displays found." >&2; return 1; fi
  # Resolve all mode and layout information BEFORE switching anything off.
  for output in "${outputs[@]}"; do
    if [[ -z "${modes[$output]}" ]]; then echo "No usable mode for $output" >&2; return 1; fi
    if [[ "${widths[$output]}" == 0 ]]; then widths["$output"]="${modes[$output]%%x*}"; fi
  done
  if ((${#outputs[@]} == 2)) && [[ -n "$main_output" ]]; then
    restore_args+=(--output "$main_output" --pos "$((widths[${outputs[0]}] + widths[${outputs[1]}]))x0")
    positions["${outputs[1]}"]="0x0"
    positions["${outputs[0]}"]="${widths[${outputs[1]}]}x0"
    primary_output="${outputs[0]}"
  fi
  for output in "${outputs[@]}"; do
    restore_args+=(--output "$output" --mode "${modes[$output]}" --rate "${rates[$output]}")
    if [[ -n "${positions[$output]}" ]]; then restore_args+=(--pos "${positions[$output]}"); fi
  done
  if [[ -n "$primary_output" ]]; then restore_args+=(--output "$primary_output" --primary); fi

  echo "Resetting external displays one at a time: ${outputs[*]}"
  if ((!dry_run)); then recovery_needed=1; fi
  for output in "${outputs[@]}"; do
    apply xrandr --output "$output" --off
    if ((!dry_run)); then sleep "$sleep_seconds"; fi
    output_args=(--output "$output" --mode "${modes[$output]}" --rate "${rates[$output]}")
    if [[ -n "${positions[$output]}" ]]; then output_args+=(--pos "${positions[$output]}"); fi
    apply xrandr "${output_args[@]}"
  done
  apply xrandr "${restore_args[@]}"
  if ((!dry_run)); then
    state="$(display_command xrandr --query | xrandr_state)"
    for output in "${outputs[@]}"; do
      if ! awk -F'|' -v output="$output" -v mode="${modes[$output]}" '
        $1 == output && $2 == 1 && $3 == mode && $5 != "" { found=1 }
        END { exit !found }
      ' <<< "$state"; then
        echo "Display did not become active: $output" >&2; return 1
      fi
    done
  fi
  recovery_needed=0
}

main() {
  local value
  for value in "$sleep_seconds" "$restore_delay_seconds" "$command_timeout_seconds" "$dpms_sleep_seconds"; do
    if [[ ! "$value" =~ ^[0-9]+([.][0-9]+)?$ ]]; then echo "Invalid delay: $value" >&2; return 2; fi
  done
  if [[ ! "$settle_seconds" =~ ^[1-9][0-9]*$ || "$command_timeout_seconds" =~ ^0([.]0+)?$ ]]; then
    echo "Verification timeout must be a positive integer, and command timeout must be greater than zero." >&2
    return 2
  fi
  for value in timeout flock; do
    if ! command -v "$value" >/dev/null; then echo "Required command not found: $value" >&2; return 1; fi
  done

  # Repeated shortcut presses must not race disable/restore transactions.
  if ((!dry_run)); then
    exec {lock_fd}>"${XDG_RUNTIME_DIR:-/tmp}/display-reset-${UID}.lock"
    if ! flock -n "$lock_fd"; then echo "A display reset is already running." >&2; return 1; fi
  fi
  trap recover EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  if [[ "${XDG_SESSION_TYPE:-}" == wayland ]]; then
    if ! command -v kscreen-doctor >/dev/null; then
      echo "kscreen-doctor is required for this Wayland session." >&2; return 1
    fi
    backend=kscreen-doctor
  elif command -v xrandr >/dev/null && display_command xrandr --query >/dev/null 2>&1; then
    backend=xrandr
  elif command -v kscreen-doctor >/dev/null; then
    backend=kscreen-doctor
  else
    echo "Neither xrandr nor kscreen-doctor is available." >&2; return 1
  fi
  if [[ "$backend" == kscreen-doctor ]]; then reset_with_kscreen_doctor "$@"; else reset_with_xrandr "$@"; fi
  if ((!dry_run)); then echo "Display reset complete (configuration verified)."; fi
}

main "$@"
