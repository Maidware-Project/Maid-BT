#!/usr/bin/env bash
# this is truly my power
# Bluetooth on/off switch that actually sticks + auto audio routing.
#
#   on  = rfkill unblock + power on + auto-connect your earbuds
#         + switch default sink to buds
#   off = disconnect buds + park default audio on fallback sink
#         + move streams off bluez + power off + rfkill block
#   release = park on fallback, keep link warm (instant switch-back, anti-crash),
#         PC stays hands-off ~20 min (hand buds to the phone; `on` cancels)
#   radio = power the radio on only: no grab, no audio moves (buds stay
#         put, e.g. controller/mouse use). daemon stays hands-off 8h.
#
# Usage: bluetooth-toggle.sh [on|off|release|radio|toggle|status]   (default: toggle)
# No sudo needed. Wired controllers are unaffected (inputplumber/joycond keep
# running - only the radio follows this switch).

set -o pipefail
# audit trail: journal + ~/MaidLogs (visible folder, see install summary)
_here_bt="${0%/*}"
case "$_here_bt" in "$0") _here_bt="." ;; esac
for _alib in "$_here_bt/audit-lib.sh" "$HOME/.local/bin/audit-lib.sh" \
            "/usr/bin/audit-lib.sh"; do
  if [ -z "${AUDIT_LIB_LOADED:-}" ] && [ -f "$_alib" ]; then
    . "$_alib"
    break
  fi
done
unset _here_bt _alib
# old installs lack audit-lib.sh: degrade to silent no-op, never crash
command -v maid_audit >/dev/null 2>&1 || maid_audit() { :; }
command -v need >/dev/null 2>&1 || need() { command -v "$1" >/dev/null 2>&1 || { echo "missing required tool: $1" >&2; exit 2; }; }
need bluetoothctl "bluez package"
need pactl "pulseaudio-utils / libpulse package"
RFKILL="$(command -v rfkill 2>/dev/null || { [ -x /usr/sbin/rfkill ] && echo /usr/sbin/rfkill; } || { [ -x /sbin/rfkill ] && echo /sbin/rfkill; } || echo rfkill)"
STATE="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bt-state"
session_doctor() {
  echo "Maid BT (bluetooth-toggle) — session/compositor (best-effort)"
  echo "  XDG_CURRENT_DESKTOP=${XDG_CURRENT_DESKTOP:-n/a}  XDG_SESSION_DESKTOP=${XDG_SESSION_DESKTOP:-n/a}  DESKTOP_SESSION=${DESKTOP_SESSION:-n/a}"
  echo "  XDG_SESSION_TYPE=${XDG_SESSION_TYPE:-n/a}"
  echo "  WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-}  DISPLAY=${DISPLAY:-}"
  echo "  XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-n/a}"
  local de="${XDG_CURRENT_DESKTOP:-} ${XDG_SESSION_DESKTOP:-} ${DESKTOP_SESSION:-}"
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -x gpuishell >/dev/null 2>&1 && echo "  shell: GPUIShell (gpuishell) detected."
    pgrep -x horizon >/dev/null 2>&1 && echo "  shell: Event Horizon desktop environment detected."
    pgrep -x kineticwe >/dev/null 2>&1 && echo "  shell: KineticWE compositor/session detected."
    pgrep -x instantwm >/dev/null 2>&1 && echo "  shell: instantWM compositor/session detected."
    pgrep -x niri >/dev/null 2>&1 && echo "  shell: Niri compositor detected."
  fi
  case "$de" in
    *[Pp]lasma*|*[Kk][Dd][Ee]*|*[Ss]onic[Dd][Ee]*) echo "  support: KDE Plasma/SonicDE supported (applet + integrations available)." ;;
    *[Gg][Nn][Oo][Mm][Ee]*) echo "  support: GNOME session detected. Core CLI works; bind commands via GNOME keyboard shortcuts." ;;
    *[Xx][Ff][Cc][Ee]*) echo "  support: XFCE session detected. Core CLI works; bind commands via XFCE keyboard shortcuts." ;;
    *[Nn]iri*) echo "  support: Niri session detected. Core CLI works; bind commands via compositor config." ;;
    *[Ii]nstant*) echo "  support: instantOS/instantWM session detected. Core CLI works; bind commands via instantWM config." ;;
    *[Mm][Aa][Tt][Ee]*) echo "  support: MATE session detected. Core CLI works; bind commands via MATE keyboard shortcuts." ;;
    *[Cc]innamon*) echo "  support: Cinnamon session detected. Core CLI works; bind commands via Cinnamon keyboard shortcuts." ;;
    *[Ll][Xx][Qq]t*) echo "  support: LXQt session detected. Core CLI works; bind commands via LXQt shortcuts." ;;
    *[Hh]yprland*) echo "  support: Hyprland detected. Core CLI works; Plasma applet is KDE-only. Bind keys in hyprland.conf." ;;
    *[Ss]way*) echo "  support: Sway detected. Core CLI works; Plasma applet is KDE-only. Bind keys in Sway config." ;;
    *[Ii]3*) echo "  support: i3 detected. Core CLI works; Plasma applet is KDE-only. Bind keys in i3 config." ;;
    *) echo "  support: core CLI works on Linux with bluez/pactl; desktop integration varies." ;;
  esac
  # Audio stack diagnostics
  if command -v pactl >/dev/null 2>&1; then
    local pw_server default_sink sink_count
    pw_server="$(pactl info 2>/dev/null | grep -i 'Server Name' | head -1 | cut -d: -f2- | xargs 2>/dev/null)" || pw_server=""
    echo "  audio server: ${pw_server:-unknown}"
    default_sink="$(pactl get-default-sink 2>/dev/null)" || default_sink=""
    [ -n "$default_sink" ] && echo "  default sink: $default_sink"
    sink_count="$(pactl list short sinks 2>/dev/null | wc -l | tr -d ' ')" || sink_count="?"
    echo "  sinks: ${sink_count}"
  else
    echo "  audio: pactl not found (install pulseaudio-utils / libpulse / pipewire-pulse)"
  fi
  # Bluetooth adapter diagnostics
  if command -v bluetoothctl >/dev/null 2>&1; then
    local bt_powered bt_name
    bt_powered="$(bluetoothctl show 2>/dev/null | grep -i 'Powered:' | head -1 | awk '{print $2}')" || bt_powered="unknown"
    bt_name="$(bluetoothctl show 2>/dev/null | grep -i 'Name:' | head -1 | cut -d: -f2- | xargs 2>/dev/null)" || bt_name=""
    echo "  bluetooth: powered=${bt_powered}${bt_name:+ name=$bt_name}"
  else
    echo "  bluetooth: bluetoothctl not found (install bluez)"
  fi
  # State/config
  echo "  state file: ${STATE:-n/a}"
  [ -n "${BUDS_MAC:-}" ] && [ "$BUDS_MAC" != "AA:BB:CC:DD:EE:FF" ] && echo "  configured buds: $BUDS_MAC" || echo "  configured buds: (not set - run install.sh or edit bluetooth-buds.conf)"
  [ -n "${FALLBACK_SINK:-}" ] && echo "  fallback sink: $FALLBACK_SINK" || echo "  fallback sink: (not set)"
  echo "  tips: bluetooth-toggle.sh status | porcelain; see contrib/compositors/ for Hyprland/Sway/i3 snippets."
}

ACTION="${1:-toggle}"
case "$ACTION" in --doctor|--session|doctor|session) session_doctor; exit 0 ;; esac
while [ "${ACTION#-}" != "$ACTION" ]; do ACTION="${ACTION#-}"; done

BUDS_MAC="AA:BB:CC:DD:EE:FF"
FALLBACK_SINK=""
APP_CYCLE=1
QUALITY_LOCK=0
MULTIPOINT=0
LE_AUDIO=0
# Fill these via ~/.config/bluetooth-buds.conf (install.sh prompts for them):
#   BUDS_MAC="..." and FALLBACK_SINK="..."
# Opt out of the app pause/resume cycle with: APP_CYCLE=0
# Pin LDAC after every switch (needs LDAC headset) with: QUALITY_LOCK=1
# Dual-connection buds (phone+PC at once) with: MULTIPOINT=1
# Allow/prefer LE Audio (BAP) profiles when available with: LE_AUDIO=1
load_conf_safe() {
  local conf="$1" line key val
  [ -f "$conf" ] || return 0
  # refuse symlinks and group/world-writable config
  [ -L "$conf" ] && return 0
  local perm
  perm=$(stat -Lc '%a' "$conf" 2>/dev/null || echo 644)
  case "$perm" in *[2367][0-7]) return 0 ;; esac
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|\#*) continue ;; esac
    line="${line#export }"
    case "$line" in
      [A-Z_]*=*)
        key="${line%%=*}"; val="${line#*=}"
        case "$key" in
          BUDS_MAC|FALLBACK_SINK|APP_CYCLE|QUALITY_LOCK|MULTIPOINT|LE_AUDIO|HANDS_SECS|MULTIPOINT_SECS|CONNECT_TIMEOUT|SINK_WAIT|BLOCK_ON_EXTERNAL_OFF|ADAPTER_RECOVER|RECONNECT_BACKOFF) ;;
          *) continue ;;
        esac
        # strip surrounding quotes
        case "$val" in
          \"*\") val="${val#\"}"; val="${val%\"}" ;;
          \'*\') val="${val#\'}"; val="${val%\'}" ;;
        esac
        # reject shell metacharacters/control chars
        case "$val" in *'$('*|*'`'*|*';'*|*'&'*|*'|'*|*'<'*|*'>'*|*$'\n'*|*$'\r'*) continue ;; esac
        printf -v "$key" '%s' "$val"
        ;;
    esac
  done < "$conf"
}
load_conf_safe "$HOME/.config/bluetooth-buds.conf"
LE_AUDIO="${LE_AUDIO:-0}"
command -v validate_conf >/dev/null 2>&1 && validate_conf
CONNECT_TIMEOUT=20   # seconds to retry bluetoothctl connect
SINK_WAIT=15         # seconds to wait for bluez sink to appear
MARKER="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bt-toggle-manual"
mark_manual() { touch "$MARKER" 2>/dev/null || true; }
HANDS="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bt-hands-off"
HANDS_MODE="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bt-hands-mode"
HANDS_SECS=1200  # release-to-phone window (20 min); explicit `on` clears it early
MULTIPOINT_SECS=28800  # dual-connection buds share all day; explicit `on` cancels
clear_hands() { rm -f "$HANDS" "$HANDS_MODE" 2>/dev/null || true; }
hands_active() {
  [ -f "$HANDS" ] || return 1
  local since dur now
  read -r since dur _ < "$HANDS" 2>/dev/null || return 1
  [ -n "$since" ] || return 1
  now=$(date +%s)
  [ "$now" -ge "$since" ] 2>/dev/null || return 1
  dur="${dur:-$HANDS_SECS}"
  [ "$((now - since))" -lt "$dur" ]
}
CYCLE_RESUME=""

_mpris_players() { qdbus6 2>/dev/null | grep '^org.mpris.MediaPlayer2\.' | sort -u; }
_mpris_status() { timeout 3 qdbus6 "$1" /org/mpris/MediaPlayer2 org.mpris.MediaPlayer2.Player.PlaybackStatus 2>/dev/null; }

media_cycle_start() {
  # pause Playing players so Chromium/Electron apps reopen clean audio
  # on the new sink (their web-audio stack stalls across BT renegotiation)
  [ "${APP_CYCLE:-1}" = "1" ] || return 0
  CYCLE_RESUME=""
  local p st
  while read -r p; do
    [ -n "$p" ] || continue
    st=$(_mpris_status "$p")
    if [ "$st" = "Playing" ]; then
      timeout 3 qdbus6 "$p" /org/mpris/MediaPlayer2 org.mpris.MediaPlayer2.Player.Pause >/dev/null 2>&1 || true
      CYCLE_RESUME="$CYCLE_RESUME $p"
    fi
  done <<EOF
$(_mpris_players)
EOF
  [ -n "$CYCLE_RESUME" ] && sleep 1
}

media_cycle_end() {
  # resume only what we paused (never start paused music)
  [ "${APP_CYCLE:-1}" = "1" ] || return 0
  [ -z "${CYCLE_RESUME:-}" ] && return 0
  sleep 1
  local p
  for p in $CYCLE_RESUME; do
    timeout 3 qdbus6 "$p" /org/mpris/MediaPlayer2 org.mpris.MediaPlayer2.Player.Play >/dev/null 2>&1 || true
  done
  CYCLE_RESUME=""
}

notify_phone() {
  # best-effort message to the first reachable phone (silent when unpaired)
  command -v kdeconnect-cli >/dev/null 2>&1 || return 0
  local dev
  dev=$(kdeconnect-cli -a --id-only 2>/dev/null | head -n 1)
  [ -n "$dev" ] || return 0
  kdeconnect-cli -d "$dev" --ping-msg "$1" >/dev/null 2>&1 || true
}

notify() {
  if command -v notify-send >/dev/null 2>&1; then
    notify-send -a "Bluetooth" -u "${3:-normal}" -i "${4:-bluetooth}" "$1" "$2"
  else
    kdialog --passivepopup "$1 $2" 5 2>/dev/null || echo "$1 $2"
  fi
}


# collect output first: with pipefail, `grep -q` exits on the first match,
# the producer gets SIGPIPE, and the pipeline reports failure even though
# the line matched. that made porcelain flicker between off/on/buds while
# the adapter was steadily connected.
is_blocked() {
  local out
  out=$($RFKILL list bluetooth 2>/dev/null) || true
  grep -qi "soft blocked: yes" <<< "$out"
}
is_powered() {
  local out
  out=$(bluetoothctl show 2>/dev/null) || true
  grep -qi "powered: yes" <<< "$out"
}
is_buds_connected() {
  local out
  out=$(bluetoothctl info "$BUDS_MAC" 2>/dev/null) || true
  grep -q "Connected: yes" <<< "$out"
}

rfkill_action() {
  # rfkill talks to /dev/rfkill: unprivileged calls fail everywhere.
  # when some other app (or the KDE tray) left the radio blocked, a
  # plain retry can never recover it, so escalate through pkexec and
  # let the desktop ask once - a tap actually turns Bluetooth back on.
  local op="$1" rfk=""
  case "$op" in block|unblock) ;; *) return 1 ;; esac
  for rfk in "$RFKILL" /usr/sbin/rfkill /usr/bin/rfkill /run/current-system/sw/bin/rfkill; do
    [ -n "$rfk" ] && [ -x "$rfk" ] || continue
    "$rfk" "$op" bluetooth >/dev/null 2>&1 && return 0
    if command -v pkexec >/dev/null 2>&1; then
      pkexec "$rfk" "$op" bluetooth >/dev/null 2>&1 && return 0
    fi
    break
  done
  return 1
}

bluez_sink() {
  pactl list short sinks 2>/dev/null | grep -i "bluez" | awk '{print $2}' | head -n 1
}

active_headset_mac() {
  # the connected headset the tray should reflect: the configured buds
  # when connected, otherwise any connected BlueZ audio sink (e.g. a
  # paired QCY H3 Pro while BUDS_MAC points at the soundcore).
  if is_buds_connected; then printf '%s\n' "$BUDS_MAC"; return 0; fi
  local sink mac info
  sink=$(bluez_sink)
  [ -n "$sink" ] || return 0
  mac=$(printf '%s\n' "$sink" | grep -oE '[0-9A-Fa-f]{2}(_[0-9A-Fa-f]{2}){5}' | head -n 1 | tr '_' ':')
  [ -n "$mac" ] || return 0
  info=$(bluetoothctl info "$mac" 2>/dev/null) || true
  if grep -q "Connected: yes" <<< "$info"; then
    case "$info" in
      *Controller*|*controller*|*gamepad*|*Gamepad*|*DualSense*|*dualsense*) return 0 ;;
    esac
    printf '%s\n' "$mac"
  fi
  return 0
}

any_headset_connected() { [ -n "$(active_headset_mac)" ]; }

move_all_to() {
  local target="$1" eeid
  [ -z "$target" ] && return 0
  eeid=$(easyeffects_sink_id)
  pactl list short sink-inputs 2>/dev/null | awk -v ee="${eeid:-__none__}" '$2 != ee {print $1}' | while read -r sid; do
    pactl move-sink-input "$sid" "$target" 2>/dev/null || true
  done
}

bluez_sink_id() {
  # short sink-inputs list sinks by numeric id, not name - resolve it
  pactl list sinks 2>/dev/null | awk '/^Sink #/{gsub(/#/,"",$2); id=$2} /Name: / && /bluez/ {print id; exit}'
}

easyeffects_sink_id() {
  # EasyEffects virtual sink: streams deliberately routed through it
  # stay there when Maid BT moves audio, otherwise the move bypasses the
  # effect chain and the effects silently stop processing.
  pactl list short sinks 2>/dev/null | awk '$2 ~ /easyeffects/ {print $1; exit}'
}

EE_STOPPED_UNIT=""
easyeffects_running_unit() {
  command -v systemctl >/dev/null 2>&1 || return 0
  systemctl --user list-units --type=service --state=running --plain --no-legend 2>/dev/null \
    | awk '$1 ~ /easyeffects/ {print $1; exit}'
}

easyeffects_suspend() {
  # EasyEffects follows the default sink, but if its PipeWire client is
  # still alive when a Bluetooth card/node disappears it logs "unknown
  # resource" / "Could not find a node". Stop it before we tear a BlueZ
  # link down and start it again once the new default sink is in place.
  [ -z "${EE_STOPPED_UNIT:-}" ] || return 0
  [ -n "$(easyeffects_sink_id)" ] || return 0
  local unit
  unit=$(easyeffects_running_unit)
  [ -n "$unit" ] || return 0
  if systemctl --user stop "$unit" >/dev/null 2>&1; then
    EE_STOPPED_UNIT="$unit"
    trap 'easyeffects_resume' EXIT
  fi
}

easyeffects_resume() {
  [ -n "${EE_STOPPED_UNIT:-}" ] || return 0
  local unit="$EE_STOPPED_UNIT"
  EE_STOPPED_UNIT=""
  trap - EXIT
  sleep 0.5
  systemctl --user start "$unit" >/dev/null 2>&1 || true
}

move_bluez_to_fallback() {
  # move only streams currently on a bluez sink back to fallback
  local bid
  bid=$(bluez_sink_id)
  pactl list short sink-inputs 2>/dev/null | awk -v b="${bid:-}" '$2 == b || $2 ~ /bluez/ {print $1}' | while read -r sid; do
    [ -n "$sid" ] && pactl move-sink-input "$sid" "$FALLBACK_SINK" 2>/dev/null || true
  done
}

suspend_bluez_sink() {
  pactl list short sinks 2>/dev/null | grep -i "bluez" | awk '{print $2}' | while read -r s; do
    pactl suspend-sink "$s" 1 2>/dev/null || true
  done
}

sink_exists() {
  # stale pulse index or unplugged sink: park only onto something real.
  # awk consumes the whole list; grep -q could exit early here and trip
  # pipefail against pactl, making a real sink look missing.
  local out
  out=$(pactl list short sinks 2>/dev/null) || true
  awk -v want="$1" '$2 == want { found = 1 } END { exit !found }' <<< "$out"
}

# --- volume resume: return to the last state if found ------------------
# a fresh A2DP path starts at the adapter default and buds come back too
# quiet. the level is remembered while they play (same state file as the
# watcher) and restored on connect, so users never re-raise it by hand.
VOL_STATE="${XDG_STATE_HOME:-$HOME/.local/state}/maid-bt/earbuds-volume"

buds_volume_pct() {
  # first channel's percent of the buds' sink, plain integer, else ""
  # (pactl prints "Volume: front-left: 23760 / 36% / -8.69 dB")
  local sink
  sink=$(bluez_sink); [ -n "$sink" ] || return 0
  pactl get-sink-volume "$sink" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+%$/) { sub(/%/, "", $i); print $i; exit } }'
}

remember_buds_volume() {
  local pct now
  pct=$(buds_volume_pct)
  case "$pct" in ''|*[!0-9]*) return 0 ;; esac
  if [ -f "$VOL_STATE" ]; then
    now=$(tail -n 1 "$VOL_STATE" 2>/dev/null)
    [ "$now" = "$pct" ] && return 0
  else
    mkdir -p "${VOL_STATE%/*}" 2>/dev/null || return 0
  fi
  printf '%s\n' "$pct" 2>/dev/null > "$VOL_STATE" || true
}

restore_buds_volume() {
  local sink saved
  [ -f "$VOL_STATE" ] || return 0
  saved=$(tail -n 1 "$VOL_STATE" 2>/dev/null)
  case "$saved" in ''|*[!0-9]*) return 0 ;; esac
  sink=$(bluez_sink); [ -n "$sink" ] || return 0
  pactl set-sink-volume "$sink" "${saved}%" >/dev/null 2>&1 || true
  maid_audit maid-bt "earbuds volume restored to ${saved}% (last state)"
}

PREV_SINK="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bt-prev-sink"

default_sink_name() { pactl info 2>/dev/null | sed -n 's/^Default Sink: //p'; }

remember_prev_sink() {
  # see buds-fallback.sh (SMART_FALLBACK): which output was default
  # before the buds grabbed audio, so a dock-away can hand it back
  local prev
  prev=$(default_sink_name)
  case "$prev" in ""|*bluez*) return 0 ;; esac
  sink_exists "$prev" && printf '%s\n' "$prev" 2>/dev/null > "$PREV_SINK"
  return 0
}

smart_park_target() {
  : "${SMART_FALLBACK:=0}"
  if [ "$SMART_FALLBACK" = "1" ] && [ -f "$PREV_SINK" ]; then
    local prev
    prev=$(cat "$PREV_SINK" 2>/dev/null)
    if [ -n "$prev" ] && sink_exists "$prev"; then
      echo "$prev"; return 0
    fi
  fi
  echo "${FALLBACK_SINK:-}"
}

park_on_fallback() {
  local fb
  fb=$(smart_park_target)
  if sink_exists "$fb"; then
    pactl set-default-sink "$fb" 2>/dev/null || echo "warn: set-default-sink $fb failed"
    remember_buds_volume
    move_bluez_to_fallback
    suspend_bluez_sink
    # streams may still be creating; one more pass after a beat
    sleep 1
    move_bluez_to_fallback
  else
    echo "warn: fallback sink \"$fb\" not found - not parking (fix bluetooth-buds.conf: pactl list short sinks)"
    suspend_bluez_sink
  fi
}

switch_to_buds() {
  local waited=0 sink=""
  # re-acquire audio profile if a previous off-cycle left the card on profile off
  local c active
  for c in $(pactl list short cards 2>/dev/null | grep -i "bluez" | awk '{print $2}'); do
    active=$(pactl list cards 2>/dev/null | awk -v card="$c" 'index($0, card) {f=1} f && /Active Profile:/ {print; exit}')
    case "$active" in
      *": off"*)
        if [ "${LE_AUDIO:-0}" = "1" ]; then
          pactl set-card-profile "$c" bap-sink 2>/dev/null \
            || pactl set-card-profile "$c" bap-duplex 2>/dev/null \
            || pactl set-card-profile "$c" a2dp-sink 2>/dev/null || true
        else
          pactl set-card-profile "$c" a2dp-sink 2>/dev/null || true
        fi
        ;;
    esac
  done
  while [ "$waited" -lt "$SINK_WAIT" ]; do
    sink="$(bluez_sink)"
    [ -n "$sink" ] && break
    sleep 1
    waited=$((waited + 1))
  done
  sink="$(bluez_sink)"
  if [ -n "$sink" ]; then
    remember_prev_sink
    pactl set-default-sink "$sink" 2>/dev/null && \
      echo "Default sink -> $sink" || echo "warn: set-default-sink $sink failed"
    pactl suspend-sink "$sink" 0 2>/dev/null || true
    move_all_to "$sink"
    enforce_quality
    return 0
  else
    echo "warn: connected but no bluez sink appeared within ${SINK_WAIT}s (PipeWire/bluez delay?)"
    return 1
  fi
}

current_profile() {
  local card="bluez_card.${BUDS_MAC//:/_}"
  pactl list cards 2>/dev/null | awk -v c="$card" 'index($0, c) {f=1} f && /Active Profile:/ {sub(/.*Active Profile: /, ""); print; exit}'
}

enforce_quality() {
  # quality lock (opt-in): pin the best A2DP profile after every switch.
  # (the default A2DP profile is the top of the codec ladder, and
  # BATTERY_BOOST may pick SBC-XQ/SBC at lower charge.)
  # HSP/HFP with a live BT mic means a call: hands off. HSP with a
  # free mic means stuck: rescue to A2DP.
  # LE Audio (BAP) profiles are handled by the stack; A2DP codec pinning
  # does not apply the same way, so skip forcing A2DP when BAP is active.
  [ "${QUALITY_LOCK:-0}" = "1" ] || return 0
  local cur card
  cur=$(current_profile)
  case "$cur" in
    bap*) return 0 ;;
    "a2dp-sink"|"") return 0 ;;
    headset*|handsfree*)
      bt_mic_in_use && return 0
      if [ "${LE_AUDIO:-0}" = "1" ]; then return 0; fi
      card="bluez_card.${BUDS_MAC//:/_}"
      if pactl set-card-profile "$card" a2dp-sink 2>/dev/null; then
        echo "Quality lock rescued HSP -> LDAC (mic free)"
      fi
      return 0 ;;
    a2dp*)
      # BATTERY_BOOST owns the codec ladder once enabled; forcing best here
      # would immediately undo the low-power SBC/SBC-XQ choice.
      [ "${BATTERY_BOOST:-0}" = "1" ] && return 0
      card="bluez_card.${BUDS_MAC//:/_}"
      if pactl set-card-profile "$card" a2dp-sink 2>/dev/null; then
        echo "Quality lock -> A2DP/LDAC (was $cur)"
      fi ;;
  esac
}

bt_mic_in_use() {
  # true when any recording stream captures from a bluetooth mic.
  # herestring keeps the loop in this shell so return works.
  local idxs sidx sname srcs
  idxs=$(pactl list source-outputs 2>/dev/null | sed -n 's/^\tSource: //p')
  [ -n "$idxs" ] || return 1
  srcs=$(pactl list short sources 2>/dev/null) || return 1
  while read -r sidx; do
    [ -n "$sidx" ] || continue
    sname=$(echo "$srcs" | awk -v i="$sidx" '$1==i {print $2}')
    case "$sname" in *bluez*) return 0 ;; esac
  done <<< "$idxs"
  return 1
}

connect_buds() {
  # make sure future power-ons want this device
  bluetoothctl trust "$BUDS_MAC" >/dev/null 2>&1 || true
  local current
  current=$(active_headset_mac)
  if [ -n "$current" ]; then
    if [ "$current" = "$BUDS_MAC" ]; then
      echo "Already connected to $BUDS_MAC."
    else
      echo "Already connected to $current."
    fi
    return 0
  fi

  echo "Connecting to earbuds ($BUDS_MAC)..."
  local waited=0 ok=0 out delay=2
  while [ "$waited" -lt "$CONNECT_TIMEOUT" ]; do
    is_buds_connected && { ok=1; break; }
    out=$(bluetoothctl connect "$BUDS_MAC" 2>&1) || true
    if grep -qiE "connection successful|already connected" <<< "$out"; then
      ok=1
      break
    fi
    is_buds_connected && { ok=1; break; }
    # these will not fix themselves during this attempt; stop early
    # instead of repeating the same BlueZ error until the timeout
    if grep -qiE "no default controller|not powered|no controller|not available|invalid arguments" <<< "$out"; then
      printf '%s\n' "$(tail -n 1 <<< "$out")"
      break
    fi
    # BlueZ retries the profile in the background. Retrying every 2s
    # multiplied the "Host is down" / reconnect storm in the journal,
    # so back off when the buds are asleep/in the case.
    case "$out" in
      *"Host is down"*|*"host is down"*|*"Connection timed out"*|*"Connection refused"*|*"br-connection-"*) delay=6 ;;
      *) delay=3 ;;
    esac
    sleep "$delay"
    waited=$((waited + delay))
  done

  if [ "$ok" = "1" ] || is_buds_connected; then
    echo "Earbuds connected."
    return 0
  else
    echo "Connect failed/timed out after ${CONNECT_TIMEOUT}s. Is the case open and buds out of case?"
    return 1
  fi
}

do_on() {
  clear_hands  # explicit on cancels any release-to-phone window
  rfkill_action unblock || true  # failure surfaces through is_powered below
  sleep 1
  bluetoothctl power on 2>&1 | tail -n 1
  if ! is_powered; then
    echo "Bluetooth ON requested, but adapter not powered (check dongle/hard block)."
    notify "Bluetooth on?" "Unblocked, but adapter won't power - check hardware switch." critical dialog-error
    return 1
  fi
  echo "Bluetooth ON (unblocked + powered)."
  systemctl --user start buds-fallback.service 2>/dev/null || true

  if connect_buds; then
    media_cycle_start
    switch_to_buds || true
    restore_buds_volume
    media_cycle_end
    # app-agnostic: catch straggler streams that (re)appeared after resume
    sleep 1
    sink="$(bluez_sink)"; [ -n "$sink" ] && move_all_to "$sink"
    maid_audit maid-bt "action=on buds connected, audio moved"
    notify "Bluetooth on" "Connected to earbuds." normal bluetooth
    notify_phone "Earbuds switched to PC"
    mark_manual
  else
    maid_audit maid-bt "action=on connect FAILED"
    notify "Bluetooth on" "Powered on, but earbuds didn't connect - open case / wake buds, re-run: bluetooth-toggle.sh on" critical dialog-error
    mark_manual
    return 1
  fi
}

do_release() {
  # release buds to the phone: park PC audio on fallback, open a
  # hands-off window, then LET GO - PC drops the link so the buds are
  # free and your phone's Bluetooth claims them on its own (dual
  # connection buds rejoin the phone instantly; single-link buds page
  # it the same way). A warm PC link was tried before: the buds kept
  # the PC as their primary source and the phone frequently could not
  # take over ('on' reconnects in a couple of seconds either way).
  echo "Parking audio on fallback sink ($FALLBACK_SINK)..."
  media_cycle_start
  park_on_fallback
  media_cycle_end
  systemctl --user start buds-fallback.service 2>/dev/null || true
  if [ "${MULTIPOINT:-0}" = "1" ]; then
    # dual-connection buds share the link all day: hands-off until
    # tomorrow (explicit `on` cancels anytime). single-link buds keep
    # the short window so a closed case re-grabs fast on open.
    printf '%s %s\n' "$(date +%s)" "$MULTIPOINT_SECS" 2>/dev/null > "$HANDS" || true
  else
    date +%s 2>/dev/null > "$HANDS" || true
  fi
  printf '%s\n' phone 2>/dev/null > "$HANDS_MODE" || true
  local active
  active=$(active_headset_mac)
  if [ -n "$active" ]; then
    # small grace so the parked-audio switch settles, then free the
    # buds. `on` clears the hands window first, so a cancel in the
    # gap keeps the link instead.
    echo "PC lets go of the buds shortly so your phone can take them..."
    sleep "${RELEASE_DROP_SECS:-3}"
    if [ -f "$HANDS" ]; then
      easyeffects_suspend
      if bluetoothctl disconnect "$active" >/dev/null 2>&1; then
        echo "Buds free for the phone ('$0 on' brings them back fast)."
      else
        echo "Link already gone (buds left on their own)."
      fi
      easyeffects_resume
    else
      echo "Switched back to PC meanwhile - keeping the link."
    fi
  else
    echo "Buds not on PC right now - PC grabs when free and hands-off lapses."
  fi
  if [ "${MULTIPOINT:-0}" = "1" ]; then
    echo "Released (multipoint: hands-off $((MULTIPOINT_SECS/3600))h; '$0 on' cancels)."
  else
    echo "Released (PC stays hands-off $((HANDS_SECS/60)) min; '$0 on' cancels)."
  fi
  maid_audit maid-bt "action=release parked on fallback, PC dropped link, hands-off phone mode"
  notify "Earbuds to phone" "PC let go - your phone can take them. '$0 on' or the tile brings them back." normal bluetooth
  notify_phone "Earbuds switched to phone"
  mark_manual
}

do_radio() {
  # radio only: power on for other devices, touch nothing else.
  # daemon stays hands-off 8h so it won't grab the buds.
  rfkill_action unblock || true  # failure surfaces through is_powered below
  sleep 1
  bluetoothctl power on 2>&1 | tail -n 1
  if ! is_powered; then
    echo "Radio ON requested, but adapter not powered."
    notify "Bluetooth on?" "Unblocked, but adapter won't power." critical dialog-error
    mark_manual
    return 1
  fi
  # long hands-off window so the daemon won't grab the buds
  printf '%s %s\n' "$(date +%s)" "28800" 2>/dev/null > "$HANDS" || true
  printf '%s\n' radio 2>/dev/null > "$HANDS_MODE" || true
  systemctl --user start buds-fallback.service 2>/dev/null || true
  echo "Radio ON (buds untouched, daemon hands-off 8h; '$0 on' cancels)."
  notify "Bluetooth on" "Radio on for other devices - buds stay put." normal bluetooth
  notify_phone "PC Bluetooth on (radio only)"
  mark_manual
}

do_off() {
  # 1. park audio on fallback sink FIRST (moves + suspends bluez) so no stream
  #    is live when the link drops (bluez errors crash plasmashell audio)
  echo "Parking audio on fallback sink ($FALLBACK_SINK)..."
  media_cycle_start
  park_on_fallback
  media_cycle_end
  echo "Settling PipeWire..."
  sleep 2
  # 2. now drop the buds link (note: any link teardown can crash plasmashell
  #    audio - system bug; prefer `release` for daily use)
  local active
  active=$(active_headset_mac)
  if [ -n "$active" ]; then
    easyeffects_suspend
    echo "Disconnecting $active..."
    bluetoothctl disconnect "$active" 2>&1 | tail -n 1 || true
    sleep 1
  fi

  # 3. power down + block (persists via systemd-rfkill)
  bluetoothctl power off 2>&1 | tail -n 1
  rfkill_action block || true  # is_blocked below reports failure honestly
  sleep 1
  if is_blocked; then
    echo "Bluetooth OFF (buds disconnected, audio on fallback, radio blocked)."
    maid_audit maid-bt "action=off parked, radio blocked"
    notify "Bluetooth off" "Earbuds disconnected, audio back on fallback sink." normal bluetooth
    notify_phone "PC Bluetooth off"
    systemctl --user stop buds-fallback.service 2>/dev/null || true
    mark_manual
  else
    echo "Bluetooth OFF requested, but rfkill block failed."
    maid_audit maid-bt "action=off block FAILED"
    easyeffects_resume
    notify "Bluetooth off?" "Audio parked on fallback, but block failed." critical dialog-error
    mark_manual
    return 1
  fi
  easyeffects_resume
}

case "$ACTION" in
  --doctor|--session|doctor|session) session_doctor; exit 0 ;;
  on) do_on ;;
  off) do_off ;;
  radio) do_radio ;;
  release) do_release ;;
  status)
    if is_blocked; then echo "Bluetooth: OFF (rfkill blocked)";
    elif is_powered; then echo "Bluetooth: ON (powered)";
    else echo "Bluetooth: OFF (not powered, not blocked)"; fi
    $RFKILL list bluetooth 2>/dev/null
    active=$(active_headset_mac)
    if [ -n "$active" ]; then echo "Earbuds ($active): CONNECTED";
    else echo "Earbuds ($BUDS_MAC): disconnected"; fi
    echo "Default sink: $(pactl info 2>/dev/null | grep 'Default Sink')"
    echo "Watcher: $(systemctl --user is-active buds-fallback.service 2>/dev/null)"
    ;;
  toggle)
    if is_blocked || ! is_powered; then do_on; else do_off; fi
    ;;
  porcelain)
    # machine-readable state for the tray widget: off|on|buds|phone
    # fast path first: buds-fallback.sh rewrites this file every tick,
    # so a fresh file costs a cat instead of poking rfkill/bluez/pactl
    # from the tray twice a second all day (that churn is what pushed
    # plasmashell's audio monitor into repeating journal errors).
    # the cache is invalid when it predates the hands-off marker files
    # (release/radio flip phone<->buds<->on semantics mid-cycle) or
    # when it has aged out (watcher dead: answer straight, no lying).
    st_age=999999
    cached=""
    if [ -f "$STATE" ]; then
      st_age=$(( $(date +%s) - $(stat -c %Y "$STATE" 2>/dev/null || echo 0) ))
      cached=$(head -n 1 "$STATE" 2>/dev/null)
      if [ -f "$HANDS" ] && [ "$(stat -c %Y "$HANDS")" -ge "$(stat -c %Y "$STATE" 2>/dev/null || echo 0)" ]; then
        st_age=999999
      elif [ -f "$HANDS_MODE" ] && [ "$(stat -c %Y "$HANDS_MODE")" -ge "$(stat -c %Y "$STATE" 2>/dev/null || echo 0)" ]; then
        st_age=999999
      fi
    fi
    if [ "$st_age" -lt 3 ] && [ "$st_age" -ge 0 ]; then
      case "$cached" in
        off|on|buds|phone) echo "$cached"; exit 0 ;;
      esac
    fi
    st=""
    if is_blocked || ! is_powered; then st="off";
    elif hands_active && [ "$(cat "$HANDS_MODE" 2>/dev/null || echo phone)" = "phone" ]; then
      # the hand-off window IS "phone" while it lasts (the PC let go;
      # buds are the phone's business until `on` or the window lapses)
      st="phone"
    elif any_headset_connected; then
      st="buds"
    else st="on"; fi
    # leave the fresh state behind for the next asker (and the tray)
    [ -n "$st" ] && { printf '%s\n' "$st" 2>/dev/null > "$STATE".tmp.$$ \
        && mv -f "$STATE".tmp.$$ "$STATE" 2>/dev/null \
        || rm -f "$STATE".tmp.$$ 2>/dev/null; }
    [ -n "$st" ] && echo "$st"
    ;;
  *) echo "usage: $0 [on|off|release|radio|toggle|status|porcelain]"; exit 2 ;;
esac
