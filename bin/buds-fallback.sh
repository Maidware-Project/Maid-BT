#!/usr/bin/env bash
# buds-fallback v2: plug and play. Radio stays on; buds reconnect on
# case-open and audio follows automatically:
#   buds appear -> auto-connect your earbuds, default sink to buds, notify
#   buds gone   -> park default audio on fallback sink within seconds, notify,
#                  keep retrying quietly in the background (backoff to 30s)
#
# Manual single commands (instant, no wait):
#   ~/.local/bin/bluetooth-toggle.sh on   (or buds-on.sh)
#   ~/.local/bin/bluetooth-toggle.sh off  (or buds-off.sh)
# This daemon is the safety net for KDE tray clicks (2s delay max).
set -u

_here_bf="${0%/*}"
case "$_here_bf" in "$0") _here_bf="." ;; esac
for _alib in "$_here_bf/audit-lib.sh" "$HOME/.local/bin/audit-lib.sh" \
            "/usr/bin/audit-lib.sh"; do
  if [ -z "${AUDIT_LIB_LOADED:-}" ] && [ -f "$_alib" ]; then
    . "$_alib"
    break
  fi
done
unset _here_bf _alib
command -v maid_audit >/dev/null 2>&1 || maid_audit() { :; }
command -v need >/dev/null 2>&1 || need() { command -v "$1" >/dev/null 2>&1 || { echo "missing required tool: $1" >&2; exit 2; }; }
need bluetoothctl "bluez package"
need pactl "pulseaudio-utils / libpulse package"

BUDS_MAC="AA:BB:CC:DD:EE:FF"
FALLBACK_SINK=""
APP_CYCLE=1
AUDIO_PRIORITY=1
LE_AUDIO=0
# Fill these via ~/.config/bluetooth-buds.conf (install.sh prompts for them):
#   BUDS_MAC="..." and FALLBACK_SINK="..."
# Opt out of the app pause/resume cycle with: APP_CYCLE=0
# Opt out of auto-connecting other paired headsets with: AUDIO_PRIORITY=0
# Allow/prefer LE Audio (BAP) profiles when available with: LE_AUDIO=1
# Pin LDAC after every switch (needs LDAC headset) with: QUALITY_LOCK=1
# Match codec to battery to save power with: BATTERY_BOOST=1
# Dual-connection buds (phone+PC at once) with: MULTIPOINT=1
load_conf_safe() {
  local conf="$1" line key val
  [ -f "$conf" ] || return 0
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
          BUDS_MAC|FALLBACK_SINK|APP_CYCLE|QUALITY_LOCK|MULTIPOINT|LE_AUDIO|HANDS_SECS|MULTIPOINT_SECS|CONNECT_TIMEOUT|SINK_WAIT|BLOCK_ON_EXTERNAL_OFF|ADAPTER_RECOVER|RECONNECT_BACKOFF|AUDIO_PRIORITY|BATTERY_BOOST|POLL|GRACE|CONNECT_RETRY_EVERY|RETRY_BACKOFF_AFTER|MAID_INTENT_BIND|MAID_INTENT_PORT) ;;
          *) continue ;;
        esac
        case "$val" in
          \"*\") val="${val#\"}"; val="${val%\"}" ;;
          \'*\') val="${val#\'}"; val="${val%\'}" ;;
        esac
        case "$val" in *'$('*|*'`'*|*';'*|*'&'*|*'|'*|*'<'*|*'>'*|*$'\n'*|*$'\r'*) continue ;; esac
        printf -v "$key" '%s' "$val"
        ;;
    esac
  done < "$conf"
}
load_conf_safe "$HOME/.config/bluetooth-buds.conf"
LE_AUDIO="${LE_AUDIO:-0}"
command -v validate_conf >/dev/null 2>&1 && validate_conf
# Refuse to run unconfigured (placeholder MAC) instead of retry-spamming.
if [ "${BUDS_MAC:-}" = "AA:BB:CC:DD:EE:FF" ] || [ -z "${BUDS_MAC:-}" ]; then
  echo "[buds-fallback] BUDS_MAC not configured - copy bluetooth-buds.conf.example to" >&2
  echo "[buds-fallback] ~/.config/bluetooth-buds.conf and edit it, then restart me." >&2
  sleep 3600
  exit 2
fi
POLL=1
GRACE=6               # seconds disconnected before audio parks on fallback (radio stays on)
CONNECT_RETRY_EVERY=5 # fast retry interval; backs off to 30s after RETRY_BACKOFF_AFTER
RETRY_BACKOFF_AFTER=120 # seconds of continuous loss before backing off retries
FAIL_BACKOFF=30       # quiet period after a failed connect (anti-flap)
FLAP_WINDOW=15        # a connection dying this fast counts as a flap
FLAP_BACKOFF=120      # quiet period after a flap (anti-flap)
AUDIO_REFRESH=120     # seconds between paired-device rescans
DOCK_FAILS_LIMIT=6    # silent buds connects before docked stand-down (~min 2)
# opt-in knobs below keep conf values when set (defaults apply first,
# so the conf sourced above wins). BATTERY_BOOST was silently stuck
# off before this: the plain assignment clobbered the conf value.
: "${BATTERY_BOOST:=0}"      # match A2DP codec to buds battery (saves power)
: "${QUALITY_LOCK:=0}"       # pin A2DP to LDAC after every switch
: "${SMART_FALLBACK:=0}"     # dock: park on the output used before the buds
BATTERY_POLL=60       # seconds between battery checks
BATT_COOLDOWN=180     # min seconds between codec switches (anti-flap)
POWER_OFF_ON_LOST=0   # 0 = auto mode: radio stays on, buds reconnect on case-open
BLOCK_ON_EXTERNAL_OFF=0 # 1 = also rfkill block when KDE tray powers off (sticky off)
MARKER="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bt-toggle-manual"
HANDS="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bt-hands-off"
HANDS_MODE="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bt-hands-mode"
PREV_SINK="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bt-prev-sink"
STATE="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bt-state"
HANDS_SECS=1200  # release-to-phone window; explicit `on` clears it early

# release-to-phone active? marker holds "epoch [seconds]" (default HANDS_SECS)
hands_off() {
  [ -f "$HANDS" ] || return 1
  local now_s mtime dur
  now_s=$(date +%s)
  read -r mtime dur < "$HANDS" 2>/dev/null || return 1
  [ -n "${mtime:-}" ] || return 1
  dur=${dur:-$HANDS_SECS}
  [ $((now_s - mtime)) -lt "$dur" ]
}

hands_is_phone() {
  # inside the release-to-phone hand-off window: notifications that
  # merely echo what the release already said stay silent here
  [ -f "$HANDS" ] && [ "$(cat "$HANDS_MODE" 2>/dev/null)" = "phone" ]
}

write_state() {
  # publish the tray readout (off|on|buds|phone) every tick, same
  # contract as bluetooth-toggle.sh porcelain. the tray's porcelain
  # call serves this file when it is fresh instead of querying the
  # stack itself, so the desktop never has to be poked twice a second.
  # ALWAYS rewrite (not only on change): the mtime itself is the
  # watcher-liveness signal the porcelain fast path trusts. the
  # phone hand-off window reads "phone" while it lasts (the PC let
  # go of the buds; they are the phone's business until `on` or the
  # window lapses). radio-only reads "buds" while still connected,
  # "on" when only the radio runs.
  local st
  if [ "${powered:-0}" = "0" ]; then
    st="off"
  elif hands_off && [ "$(cat "$HANDS_MODE" 2>/dev/null || echo phone)" = "phone" ]; then
    st="phone"
  elif [ "${connected:-0}" = "1" ] || [ "${generic_headset_active:-0}" = "1" ]; then
    st="buds"
  else
    st="on"
  fi
  # atomic publish: a rename never leaves half a file for a concurrent
  # porcelain reader (truncate-in-place could, for a few microseconds)
  printf '%s\n' "$st" 2>/dev/null > "$STATE".tmp.$$ \
    && mv -f "$STATE".tmp.$$ "$STATE" 2>/dev/null \
    || rm -f "$STATE".tmp.$$ 2>/dev/null
}

ping_phone() {
  # best-effort message to the first reachable phone (silent when unpaired)
  command -v kdeconnect-cli >/dev/null 2>&1 || return 0
  local dev
  dev=$(kdeconnect-cli -a --id-only 2>/dev/null | head -n 1)
  [ -n "$dev" ] || return 0
  kdeconnect-cli -d "$dev" --ping-msg "$1" >/dev/null 2>&1 || true
}

lost_for=0
did_fallback=0
last_attempt=0
cooldown_until=0
connected_since=0
last_batt_check=0
last_codec_switch=0
last_audio_refresh=0
connect_fails=0   # consecutive failed buds connects (dock stand-down meter)
buds_docked=0     # 1 = presumed in charging case: stop paging, wait for wake
last_repark=0     # throttles the loose-stream corral while parked
PAIRED_AUDIO=""
prev_powered=""
prev_connected=""
prev_locked=""
KNOWN_BLUEZ=""
KNOWN_INIT=""
ghost_for=0
GHOST_GRACE=4
GHOST_PARKED=0
generic_paused_logged=0
generic_headset_active=0

is_locked() { qdbus6 org.freedesktop.ScreenSaver /ScreenSaver org.freedesktop.ScreenSaver.GetActive 2>/dev/null | grep -qi true; }

log() { echo "[buds-fallback] $*"; }

notify() {
  if command -v notify-send >/dev/null 2>&1; then
    notify-send -a "Bluetooth" -u "${3:-normal}" -i "${4:-bluetooth}" "$1" "$2"
  else
    kdialog --passivepopup "$1 $2" 5 2>/dev/null || true
  fi
}

current_bluez_sinks() { pactl list short sinks 2>/dev/null | grep -i "bluez" | awk '{print $2}'; }
all_sink_names() { pactl list short sinks 2>/dev/null | awk '{print $2}'; }
default_sink_name() { pactl info 2>/dev/null | sed -n 's/^Default Sink: //p'; }

remember_prev_sink() {
  # note which output was default before the buds grabbed audio, so a
  # dock-away can hand streams back to it (SMART_FALLBACK). Remembered
  # at grab time only; bluez sinks never qualify (the buds cannot park
  # on themselves and another headset's reappearance re-routes anyway).
  local prev
  prev=$(default_sink_name)
  case "$prev" in ""|*bluez*) return 0 ;; esac
  sink_exists "$prev" && printf '%s\n' "$prev" 2>/dev/null > "$PREV_SINK"
  return 0
}

park_target() {
  # smart fallback: remembered previous output when available (and
  # enabled), else the configured FALLBACK_SINK
  if [ "${SMART_FALLBACK:-0}" = "1" ] && [ -f "$PREV_SINK" ]; then
    local prev=""
    prev=$(cat "$PREV_SINK" 2>/dev/null)
    if [ -n "$prev" ] && sink_exists "$prev"; then
      echo "$prev"; return 0
    fi
  fi
  echo "${FALLBACK_SINK:-}"
}

bt_alias() {
  # friendly name for a bluez sink (MAC embedded in the node name)
  local mac alias
  mac=$(echo "$1" | grep -oE '[0-9A-Fa-f]{2}(_[0-9A-Fa-f]{2}){5}' | head -n 1 | tr '_' ':')
  [ -n "$mac" ] && alias=$(bluetoothctl info "$mac" 2>/dev/null | sed -n 's/^[[:space:]]*Alias: //p' | head -n 1)
  echo "${alias:-Bluetooth headset}"
}

on_new_bluez_sink() {
  # any freshly appeared headset (not ours - owned by the buds path):
  # route audio to it once, unless hands-off asked us to stand down
  local sink="$1" mac alias
  mac=$(echo "$sink" | grep -oE '[0-9A-Fa-f]{2}(_[0-9A-Fa-f]{2}){5}' | head -n 1 | tr '_' ':')
  [ "$mac" = "$BUDS_MAC" ] && return 0
  if hands_off; then log "new sink $sink ignored (hands-off)"; return 0; fi
  alias=$(bt_alias "$sink")
  local inf
  inf=$(bluetoothctl info "$mac" 2>/dev/null)
  if is_gamepad "$inf" "$alias"; then
    # a controller shows up as a sink sometimes (it owns speaker caps);
    # Maid BT stays an earbuds tool - the stream never moves onto it and
    # no pairing notification pretends it is a headset
    log "new device $alias ($sink) is a controller - audio stays put"
    return 0
  fi
  log "new headset $alias ($sink) -> switching audio"
  local eeid
  eeid=$(easyeffects_sink_id)
  pactl set-default-sink "$sink" 2>/dev/null || true
  pactl suspend-sink "$sink" 0 2>/dev/null || true
  pactl list short sink-inputs 2>/dev/null | awk -v ee="${eeid:-__none__}" '$2 != ee {print $1}' | while read -r sid; do
    pactl move-sink-input "$sid" "$sink" 2>/dev/null || true
  done
  notify "Headset connected" "Audio switched to $alias." normal bluetooth
}

# skip our own notify if the manual script just notified (<12s ago) to avoid doubles
manual_recent() {
  [ -f "$MARKER" ] || return 1
  local now mtime
  now=$(date +%s)
  mtime=$(stat -c %Y "$MARKER" 2>/dev/null || echo 0)
  [ $((now - mtime)) -lt 12 ]
}

is_connected() { bluetoothctl info "$BUDS_MAC" 2>/dev/null | grep -q "Connected: yes"; }
is_powered() { bluetoothctl show 2>/dev/null | grep -q "Powered: yes"; }
other_device_connected() { bluetoothctl devices Connected 2>/dev/null | grep -vq "$BUDS_MAC" && bluetoothctl devices Connected 2>/dev/null | grep -q "Device"; }

bluez_sink() { pactl list short sinks 2>/dev/null | grep -i "bluez" | awk '{print $2}' | head -n 1; }

bluez_sink_id() {
  # short sink-inputs list sinks by numeric id, not name - resolve it
  pactl list sinks 2>/dev/null | awk '/^Sink #/{gsub(/#/,"",$2); id=$2} /Name: / && /bluez/ {print id; exit}'
}

move_bluez_to_fallback() {
  local bid
  bid=$(bluez_sink_id)
  pactl list short sink-inputs 2>/dev/null | awk -v b="${bid:-}" '$2 == b || $2 ~ /bluez/ {print $1}' | while read -r sid; do
    [ -n "$sid" ] && pactl move-sink-input "$sid" "$FALLBACK_SINK" 2>/dev/null || true
  done
}

suspend_bluez() {
  # idle the bluez node ASAP so a dying link tears down clean instead of
  # erroring (bluez transport errors segfault plasmashell's QAudioContext)
  pactl list short sinks 2>/dev/null | grep -i "bluez" | awk '{print $2}' | while read -r s; do
    pactl suspend-sink "$s" 1 2>/dev/null || true
  done
}

sink_exists() {
  # stale pulse index or unplugged sink: park only onto something real
  local out
  out=$(pactl list short sinks 2>/dev/null) || true
  awk -v want="$1" '$2 == want { found = 1 } END { exit !found }' <<< "$out"
}

easyeffects_sink_id() {
  # EasyEffects virtual sink: streams deliberately routed through it
  # stay there when Maid BT moves audio, otherwise the move bypasses the
  # effect chain and the effects silently stop processing.
  pactl list short sinks 2>/dev/null | awk '$2 ~ /easyeffects/ {print $1; exit}'
}

easyeffects_recover_if_stale() {
  # After an uncontrolled link drop EasyEffects can still hold proxies to
  # the removed BlueZ output, logging PipeWire "unknown resource" errors
  # and sitting on a dead output. If its persisted output device is gone
  # while it is running, restart its user service once to clear them.
  [ -n "$(easyeffects_sink_id)" ] || return 0
  local unit rc outdev
  command -v systemctl >/dev/null 2>&1 || return 0
  unit=$(systemctl --user list-units --type=service --state=running --plain --no-legend 2>/dev/null \
    | awk '$1 ~ /easyeffects/ {print $1; exit}')
  [ -n "$unit" ] || return 0
  rc="$HOME/.config/easyeffects/db/easyeffectsrc"
  [ -f "$rc" ] || return 0
  outdev=$(sed -n 's/^outputDevice=//p' "$rc" 2>/dev/null | head -n 1)
  [ -n "$outdev" ] || return 0
  sink_exists "$outdev" && return 0
  log "EasyEffects output $outdev is gone -> restarting its service"
  maid_audit maid-bt "easyeffects stale output, restarting"
  systemctl --user restart "$unit" >/dev/null 2>&1 || true
}

# --- volume resume: return to the last state if found ------------------
# a fresh A2DP path starts at the adapter default and buds come back too
# quiet, so while the buds are connected the level is remembered and
# handed back on every arrival. the file only matters when it exists:
# a brand-new pairing keeps the buds' own default, no guess is applied.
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
  # only a remembered level is applied - "return to the last state if
  # found"; without one the buds keep whatever they came up at
  local sink saved
  [ -f "$VOL_STATE" ] || return 0
  saved=$(tail -n 1 "$VOL_STATE" 2>/dev/null)
  case "$saved" in ''|*[!0-9]*) return 0 ;; esac
  sink=$(bluez_sink); [ -n "$sink" ] || return 0
  pactl set-sink-volume "$sink" "${saved}%" >/dev/null 2>&1 || true
  maid_audit maid-bt "earbuds volume restored to ${saved}% (last state)"
}

# --- controllers are input devices, not headsets ------------------------
is_gamepad() {
  # Maid BT is an earbud tool: a Bluetooth gamepad has to stay a gamepad.
  # recognized by Class of Device (major device class "Peripheral":
  # gamepads, joysticks, remotes) and by the usual controller names, so
  # the any-headset grab never moves a stream onto one, ever.
  local cod="$1" name="$2" maj
  case "$name" in
    *gamepad*|*Gamepad*|*gamepad*) return 0 ;;
  esac
  name=$(echo "$name" | tr '[:upper:]' '[:lower:]')
  case "$name" in
    *controller*|*dualsense*|*dualshock*|*joycon*|*joy-con*|*nintendo*|*8bitdo*)
      return 0 ;;
  esac
  local hex
  hex=$(sed -n 's/.*Class: 0x\([0-9a-fA-F][0-9a-fA-F]*\).*/\1/p' <<< "$cod" | head -n 1)
  [ -n "$hex" ] || return 1
  # Class of Device: major device class is bits 8-12; 5 = Peripheral
  # (controllers/remotes), 4 = Audio/Video (headsets must pass through).
  maj=$(( (0x$hex >> 8) & 31 ))
  [ "$maj" = "5" ] && return 0
  return 1
}

park_on_fallback() {
  local fb
  fb=$(park_target)
  if sink_exists "$fb"; then
    pactl set-default-sink "$fb" 2>/dev/null || log "set-default-sink \"$fb\" failed"
    remember_buds_volume
    move_bluez_to_fallback
    suspend_bluez
    sleep 1
    move_bluez_to_fallback
    easyeffects_recover_if_stale
  else
    log "fallback sink \"$fb\" not found - not parking (fix bluetooth-buds.conf: pactl list short sinks)"
    suspend_bluez
  fi
}

ensure_a2dp() {
  # if a previous off-cycle left the card on profile off, re-acquire audio;
  # never touches HSP/HFP (call in progress) or already-active A2DP/BAP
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
}

switch_to_buds_nowait() {
  local waited=0 sink=""
  ensure_a2dp
  while [ "$waited" -lt 8 ]; do
    sink="$(bluez_sink)"
    [ -n "$sink" ] && break
    sleep 1
    waited=$((waited + 1))
  done
  sink="$(bluez_sink)"
  if [ -n "$sink" ]; then
    local eeid
    eeid=$(easyeffects_sink_id)
    remember_prev_sink
    pactl set-default-sink "$sink" 2>/dev/null || true
    pactl suspend-sink "$sink" 0 2>/dev/null || true
    pactl list short sink-inputs 2>/dev/null | awk -v ee="${eeid:-__none__}" '$2 != ee {print $1}' | while read -r sid; do
      pactl move-sink-input "$sid" "$sink" 2>/dev/null || true
    done
    enforce_quality
    log "default -> $sink"
  else
    log "connected but no bluez sink yet"
  fi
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

buds_battery() {
  # earbuds battery percent via BlueZ (empty when unknown)
  local hex
  hex=$(bluetoothctl info "$BUDS_MAC" 2>/dev/null | sed -n 's/.*Battery Percentage: 0x\([0-9a-fA-F]*\).*/\1/p' | head -n 1)
  [ -n "$hex" ] && printf '%d' "0x$hex" 2>/dev/null || true
}

codec_for() {
  # bands by drain (heaviest first): LDAC 75+, AAC 45+, SBC-XQ 15+, SBC below
  local b=$1
  if [ "$b" -ge 75 ]; then echo "a2dp-sink"
  elif [ "$b" -ge 45 ]; then echo "a2dp-sink-aac"
  elif [ "$b" -ge 15 ]; then echo "a2dp-sink-sbc_xq"
  else echo "a2dp-sink-sbc"; fi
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
  # free mic means stuck (e.g. after a restart): rescue to A2DP.
  # LE Audio (BAP) profiles are handled by the stack; A2DP codec pinning
  # and battery-based A2DP codec switching do not apply to BAP.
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
      if [ $((now - last_codec_switch)) -ge "$BATT_COOLDOWN" ]; then
        if pactl set-card-profile "$card" a2dp-sink 2>/dev/null; then
          last_codec_switch=$now
          log "quality lock rescued HSP -> LDAC (mic free)"
        fi
      fi
      return 0 ;;
    a2dp*)
      # BATTERY_BOOST owns the codec ladder once enabled; forcing best here
      # would immediately undo the low-power SBC/SBC-XQ choice.
      [ "${BATTERY_BOOST:-0}" = "1" ] && return 0
      card="bluez_card.${BUDS_MAC//:/_}"
      if [ $((now - last_codec_switch)) -ge "$BATT_COOLDOWN" ]; then
        if pactl set-card-profile "$card" a2dp-sink 2>/dev/null; then
          last_codec_switch=$now
          log "quality lock -> A2DP/LDAC (was $cur)"
        fi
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

refresh_audio_devices() {
  # cached list of paired headset MACs (not ours), rescanned periodically
  [ $((now - last_audio_refresh)) -lt "$AUDIO_REFRESH" ] && return 0
  last_audio_refresh=$now
  PAIRED_AUDIO=""
  local m
  for m in $(bluetoothctl devices Paired 2>/dev/null | awk '{print $2}'); do
    [ "$m" = "$BUDS_MAC" ] && continue
    if bluetoothctl info "$m" 2>/dev/null | grep -qiE "Audio Sink|Headset|Handsfree"; then
      PAIRED_AUDIO="$PAIRED_AUDIO $m"
    fi
  done
}

try_audio_sweep() {
  # one extra connect per slot: first disconnected paired headset.
  # radio off/blocked/hands-off callers never reach here (gated outside).
  local m
  [ "${AUDIO_PRIORITY:-1}" = "1" ] || return 1
  refresh_audio_devices
  for m in $PAIRED_AUDIO; do
    if ! bluetoothctl info "$m" 2>/dev/null | grep -q "Connected: yes"; then
      log "priority connect attempt to headset $m"
      bluetoothctl trust "$m" >/dev/null 2>&1 || true
      if command -v timeout >/dev/null 2>&1; then
        timeout 10 bluetoothctl connect "$m" 2>&1 | tail -n 2 || true
      else
        bluetoothctl connect "$m" 2>&1 | tail -n 2 || true
      fi
      return 0   # one device per slot, no storms
    fi
  done
  return 1
}

try_connect_once() {
  # Callers already gate on hands-off; keep the guard here too so a future
  # path cannot yank the buds back while they belong to the phone.
  if hands_off; then
    log "auto-connect suppressed (hands-off)"
    return 0
  fi
  log "auto-connect attempt to $BUDS_MAC"
  if command -v timeout >/dev/null 2>&1; then
    timeout 10 bluetoothctl connect "$BUDS_MAC" 2>&1 | tail -n 2 || true
  else
    bluetoothctl connect "$BUDS_MAC" 2>&1 | tail -n 2 || true
  fi
}

a2dp_tick=0
vol_tick=0
tick=0
HEAVY_EVERY=3   # seconds between pactl sweeps (any-headset + ghost + lock)
last_heavy="$(date +%s)"
log "start (buds=$BUDS_MAC fallback=$FALLBACK_SINK grace=$GRACE power_off=$POWER_OFF_ON_LOST)"

while true; do
  powered=0; connected=0
  now=$(date +%s)
  is_powered && powered=1
  is_connected && connected=1
  # publish the tray readout every tick (cheap: one head, maybe one write)
  write_state
  tick=$((tick + 1))
  last_heavy_delta=$(( now - last_heavy ))
  [ "$last_heavy_delta" -lt 0 ] && last_heavy_delta=0
  heavy=0
  [ $((tick % HEAVY_EVERY)) = 1 ] && heavy=1
  [ "$heavy" = "1" ] && last_heavy=$now

  # A2DP watchdog: if a transport died while we were not looking, PipeWire
  # leaves the card on the "off" profile (buds silent until disturbed).
  # ensure_a2dp only runs inside ops; this keeps a stray re-acquire alive.
  # RATE-LIMITED: every 12th tick (~12s at POLL=1) while connected.
  if [ "$connected" = "1" ]; then
    a2dp_tick=$(( (a2dp_tick + 1) % 12 ))
    [ "$a2dp_tick" = "1" ] && ensure_a2dp
    # remember the buds' level every couple of minutes while they play:
    # unplug, dock, lock or reboot loses the link, not the volume you had
    vol_tick=$(( (vol_tick + 1) % 60 ))
    [ "$vol_tick" = "1" ] && remember_buds_volume
  fi

  # init prev on first loop (no notify for steady state)
  if [ -z "$prev_powered" ]; then
    prev_powered=$powered
    prev_connected=$connected
    [ "$connected" = "1" ] && did_fallback=0 || { [ "$powered" = "0" ] && did_fallback=1; }
  fi

  # --- any-headset watch: new bluez sink appears -> route audio to it ---
  # (runs on the HEAVY cadence: every 3rd tick - about 3s apart while
  # hunting at 1s ticks, about 6s apart while the buds hold the audio)
  if [ "$heavy" = "1" ]; then
    cur_bluez=$(current_bluez_sinks | sort | tr '\n' ' ')
    if [ -z "$KNOWN_INIT" ]; then
      KNOWN_BLUEZ="$cur_bluez"   # silent baseline, no announce for steady state
      KNOWN_INIT=1
    else
      for s in $cur_bluez; do
        case " $KNOWN_BLUEZ " in
          *" $s "*) : ;;
          *) on_new_bluez_sink "$s" ;;
        esac
      done
      KNOWN_BLUEZ="$cur_bluez"
    fi
  fi

  # --- default sink vanished (e.g. headset yanked) -> park on fallback ---
  def_sink=""
  def_live=0
  if [ "$heavy" = "1" ]; then
    def_sink=$(default_sink_name)
    if [ -n "$def_sink" ] && sink_exists "$def_sink"; then
      def_live=1
    fi
    generic_headset_active=0
    if [ "$def_live" = "1" ]; then
      case "$def_sink" in
        *bluez*) generic_headset_active=1 ;;
      esac
    fi
  fi
  if [ -n "$def_sink" ]; then
    if [ "$def_live" = "1" ]; then
      ghost_for=0
      GHOST_PARKED=0
    else
      ghost_for=$((ghost_for + last_heavy_delta))
      if [ "$ghost_for" -ge "$GHOST_GRACE" ] && [ "$GHOST_PARKED" = "0" ]; then
        log "default sink $def_sink gone -> parking on fallback"
        maid_audit maid-bt "vanished sink parked on fallback"
        park_on_fallback
        notify "Audio device gone" "Output parked on fallback." normal bluetooth
        GHOST_PARKED=1
      fi
    fi
  fi

  # --- power transitions (catches KDE tray clicks) ---
  if [ "$powered" = "1" ] && [ "$prev_powered" = "0" ]; then
    log "adapter powered ON (external or script)"
    lost_for=0
    did_fallback=0
    last_attempt=0
    connect_fails=0
    buds_docked=0
    last_repark=0
    if hands_off; then
      log "hands-off active, skipping auto-connect"
    elif ! manual_recent; then
      notify "Bluetooth on" "Adapter powered on - connecting to earbuds…" normal bluetooth
    fi
  fi

  if [ "$powered" = "0" ] && [ "$prev_powered" = "1" ]; then
    log "adapter powered OFF"
    maid_audit maid-bt "adapter powered off, parking on fallback"
    park_on_fallback
    if [ "$BLOCK_ON_EXTERNAL_OFF" = "1" ]; then
      RFKILL_BIN="$(command -v rfkill 2>/dev/null || { [ -x /usr/sbin/rfkill ] && echo /usr/sbin/rfkill; } || { [ -x /sbin/rfkill ] && echo /sbin/rfkill; } || echo rfkill)"
      if ! "$RFKILL_BIN" block bluetooth 2>/dev/null; then
        log "rfkill block not permitted for the user service (needs root); powered-off state still parked - bluetooth-toggle.sh off or pkexec rfkill block works"
      fi
    fi
    if ! manual_recent; then
      notify "Bluetooth off" "Bluetooth is off - audio back on fallback sink." normal bluetooth
      ping_phone "PC Bluetooth off"
    fi
    did_fallback=1
    lost_for=0
  fi

  # screen lock: park PC audio on fallback silently (warm link, no teardown).
  # unlock: route back to buds ONLY if they are actively connected.
  # probe on the HEAVY cadence (qdbus6 spawn is otherwise 86k/day)
  locked=0
  [ "$heavy" = "1" ] && is_locked && locked=1
  if [ -z "$prev_locked" ]; then
    prev_locked=$locked
  elif [ "$locked" = "1" ] && [ "$prev_locked" = "0" ]; then
    log "screen locked -> parking audio on fallback (link stays warm)"
    park_on_fallback
  elif [ "$locked" = "0" ] && [ "$prev_locked" = "1" ]; then
    if [ "$connected" = "1" ]; then
      log "screen unlocked, buds connected -> routing back to buds"
      switch_to_buds_nowait
      notify "Welcome back" "Audio back on earbuds." normal bluetooth
    else
      log "screen unlocked, buds away -> staying on fallback"
    fi
  fi
  prev_locked=$locked

  if [ "$connected" = "1" ]; then
    lost_for=0
    if [ "$prev_connected" = "0" ]; then
      log "buds connected"
      maid_audit maid-bt "buds connected, routing audio"
      connected_since=$now
      connect_fails=0
      buds_docked=0
      media_cycle_start
      switch_to_buds_nowait
      restore_buds_volume
      media_cycle_end
      if ! manual_recent; then
        notify "Bluetooth on" "Connected to earbuds." normal bluetooth
        ping_phone "Earbuds switched to PC"
      fi
    fi
    if [ "$did_fallback" = "1" ]; then
      log "buds back, re-armed"
      did_fallback=0
    fi
    enforce_quality
    # battery boost (opt-in): match A2DP codec to buds battery, never during calls
    # (LE Audio/BAP uses different codec/transport handling; skip A2DP codec switching)
    if [ "$BATTERY_BOOST" = "1" ] && [ $((now - last_batt_check)) -ge "$BATTERY_POLL" ]; then
      last_batt_check=$now
      batt=$(buds_battery)
      if [ -n "$batt" ]; then
        want=$(codec_for "$batt")
        cur=$(current_profile)
        case "$cur" in
          bap*) : ;;
          headset*|handsfree*) : ;;  # call in progress: hands off
          "$want") : ;;
          *)
            if [ $((now - last_codec_switch)) -ge "$BATT_COOLDOWN" ]; then
              card="bluez_card.${BUDS_MAC//:/_}"
              if pactl set-card-profile "$card" "$want" 2>/dev/null; then
                last_codec_switch=$now
                log "battery ${batt}% -> codec $want"
                notify "Battery saver" "Earbuds at ${batt}% - codec $want." normal bluetooth
              else
                log "codec switch to $want failed"
              fi
            fi
            ;;
        esac
      fi
    fi
  else
    # disconnected
    if [ "$powered" = "1" ]; then
      # a healthy non-buds headset owns the audio: pause the buds-loss
      # timer so fallback never steals it (generic path routed it).
      # your own buds still win on appearance via the buds path above.
      # reuses def_sink/def_live from the HEAVY sweep (no extra pactl spawn
      # twice a second while buds are away; the sweep is fresh <3s ago)
      case "$def_sink" in
        *bluez*)
          mac_now=$(echo "$def_sink" | grep -oE '[0-9A-Fa-f]{2}(_[0-9A-Fa-f]{2}){5}' | head -n 1 | tr '_' ':')
          if [ "$mac_now" != "$BUDS_MAC" ] && [ "$def_live" = "1" ]; then
            if [ "$generic_paused_logged" = "0" ] && [ "$lost_for" -gt 0 ]; then
              log "generic headset active, buds timer paused"
              generic_paused_logged=1
            fi
            lost_for=0
          else
            generic_paused_logged=0
            lost_for=$((lost_for + POLL))
          fi
          ;;
        *)
          lost_for=$((lost_for + POLL))
          ;;
      esac
      # fresh drop: idle the bluez node instantly (clean teardown, anti-crash)
      # and arm a long cooldown if the connection died almost immediately (flap)
      if [ "$prev_connected" = "1" ]; then
        suspend_bluez
        if [ "$connected_since" -ne 0 ] && [ $((now - connected_since)) -lt "$FLAP_WINDOW" ]; then
          log "flap: link lived $((now - connected_since))s, cooling down ${FLAP_BACKOFF}s"
          cooldown_until=$((now + FLAP_BACKOFF))
        fi
        connected_since=0
      fi
      # auto-connect with circuit breaker (anti-flap)
      interval=$CONNECT_RETRY_EVERY
      [ "$lost_for" -ge "$RETRY_BACKOFF_AFTER" ] && interval=30
      next_allowed=$((last_attempt + interval))
      [ "$cooldown_until" -gt "$next_allowed" ] && next_allowed=$cooldown_until
      if ! hands_off && [ "$buds_docked" = "0" ] && [ "$now" -ge "$next_allowed" ]; then
        last_attempt=$now
        try_connect_once
        is_connected && connected=1
        if [ "$connected" = "1" ]; then
          lost_for=0
          cooldown_until=0
          connect_fails=0
          buds_docked=0
          log "buds connected (via retry)"
          media_cycle_start
          switch_to_buds_nowait
          media_cycle_end
          if ! manual_recent; then
            notify "Bluetooth on" "Connected to earbuds." normal bluetooth
            ping_phone "Earbuds switched to PC"
          fi
          did_fallback=0
        else
          cooldown_until=$((now + FAIL_BACKOFF))
          connect_fails=$((connect_fails + 1))
          if [ "$connect_fails" -ge "$DOCK_FAILS_LIMIT" ]; then
            # buds never advertise, never answer pages across many
            # slots: they are docked (or dead), not "away". Stand down
            # from retries; any connect or adapter-on event re-arms.
            buds_docked=1
            log "buds silent through $connect_fails connects - presumed in case, standing down"
            maid_audit maid-bt "buds presumed docked in case, standing down from retries"
            hands_is_phone || notify "Earbuds in case" "Silent since you docked them - standing down. Take them out to reconnect." normal bluetooth
          fi
          try_audio_sweep || true
        fi
      fi
      if [ "$connected" = "0" ] && [ "$lost_for" -ge "$GRACE" ] && [ "$did_fallback" = "0" ]; then
        park_via=$(park_target)
        log "buds lost (${lost_for}s) -> default to ${park_via:-unknown}"
        maid_audit maid-bt "buds lost, parked on ${park_via:-fallback}"
        # pause/resume around the move like the connect path: without
        # it Chromium/Electron web-audio stalls and the music stops
        media_cycle_start
        park_on_fallback
        media_cycle_end
        if [ "$POWER_OFF_ON_LOST" = "1" ] && ! hands_is_phone; then
          if other_device_connected; then
            log "other BT device connected, leaving radio on"
          else
            log "powering bluetooth off"
            bluetoothctl power off >/dev/null 2>&1 || true
            # power-off transition notify happens next loop; send combined one now
            # if manual didn't just handle it (avoids double when manual off ran)
            if ! manual_recent; then
              notify "Bluetooth off" "Earbuds gone - audio back on fallback sink." normal bluetooth
              ping_phone "Earbuds disconnected from PC"
            fi
          fi
        elif hands_is_phone; then
          # deliberate release-to-phone: the PC dropped the buds on
          # purpose and the phone is about to claim them. no power
          # off, no duplicate notices - release already told the user.
          log "buds released to the phone - radio stays warm, no regrab"
        else
          if ! manual_recent; then
            notify "Earbuds disconnected" "Audio back on fallback sink." normal bluetooth
            ping_phone "Earbuds disconnected from PC"
          fi
        fi
        did_fallback=1
      elif [ "$did_fallback" = "1" ]; then
        # loose-stream corral: once parked, refresh it every few
        # seconds instead of pactl spawns every single second
        if [ $((now - last_repark)) -ge 5 ]; then
          move_bluez_to_fallback
          last_repark=$now
        fi
      fi
    else
      # powered off and disconnected: make sure audio parked (once)
      if [ "$did_fallback" = "0" ]; then
        park_on_fallback
        did_fallback=1
      fi
    fi
  fi

  prev_powered=$powered
  # prev_connected: the top of the loop and the retry path already
  # re-checked is_connected; the extra bluetoothctl here doubled every
  # single tick for information the next tick sees anyway
  prev_connected=$connected
  # cadence: fully awake while hunting/recovering; half asleep when the
  # buds already hold the audio - same feel, half the spawns while they
  # play (the biggest stretch of the day)
  if [ "$connected" = "1" ] && [ "$powered" = "1" ]; then sleep 2; else sleep "$POLL"; fi
done
