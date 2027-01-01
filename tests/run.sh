#!/usr/bin/env bash
# Maid BT test suite. Hardware-free: no adapter needed (paths degrade to
# "off"), no state changes (no connects/disconnects/power toggles).
set -u
PKGDIR="$(cd "$(dirname "$0")/.." && pwd)"

# The suite uses fixed /tmp fixture paths, so two runs at once (plain shell
# + nix develop, or two terminals) clobber each other's markers/stubs and
# produce false failures. Serialize per user.
if command -v flock >/dev/null 2>&1; then
  LOCK="${XDG_RUNTIME_DIR:-/tmp}/maid-bt-tests-$(id -u).lock"
  if exec 9>"$LOCK"; then
    flock -w 600 9 || { echo "another Maid BT test run is active"; exit 1; }
  fi
fi

PASS=0
PYTHON3="$(command -v python3 2>/dev/null || echo python3)"
ok()   { PASS=$((PASS+1)); echo "ok $PASS - $1"; }
fail() { echo "NOT OK - $1"; exit 1; }
cleanup() { if [ -n "${SRV:-}" ]; then kill "$SRV" 2>/dev/null || true; fi; }
trap cleanup EXIT

echo "== syntax =="
for f in "$PKGDIR"/bin/*.sh "$PKGDIR"/install.sh; do
  bash -n "$f" || fail "bash -n $f"
done
command -v shellcheck >/dev/null 2>&1 && shellcheck -S error "$PKGDIR"/bin/*.sh "$PKGDIR"/install.sh || true
"$PYTHON3" -m py_compile "$PKGDIR"/watcher/maid-watcher "$PKGDIR"/watcher/maid_core/*.py || fail "watcher py_compile"
ok "syntax"

echo "== personal data =="
# every shipped file is scanned, the desktop Exec included: those carry a
# @HOME@ placeholder that install.sh rewrites to this $HOME, so the repo
# never names a machine's own paths.
if grep -rn --exclude-dir=__pycache__ -iE "([0-9a-f]{2}:){5}[0-9a-f]{2}|/(home|Users)/[^/[:space:]]+|(10|192\.168|172\.(1[6-9]|2[0-9]|3[01]))\.[0-9]{1,3}\.[0-9]{1,3}" \
    "$PKGDIR/bin" "$PKGDIR/desktop" "$PKGDIR/plasmoid" \
    "$PKGDIR/watcher/maid-watcher" "$PKGDIR"/watcher/maid_core \
    "$PKGDIR/watcher/maid-watcher.desktop" "$PKGDIR/watcher/config.example.json" \
    "$PKGDIR/README.md" "$PKGDIR/CHANGELOG.md" "$PKGDIR/install.sh" 2>/dev/null \
    | grep -v "AA:BB:CC:DD:EE:FF"; then
  fail "personal string leaked"
fi
ok "no personal data"

echo "== watcher extras =="
[ -x "$PKGDIR/watcher/maid-watcher" ] || fail "watcher not executable"
"$PYTHON3" - <<EOF || fail "watcher unit checks"
import json
import sys
sys.path.insert(0, "$PKGDIR/watcher")
from maid_core.config import laptop_mode
assert laptop_mode({"laptop": {"mode": "on"}}) is True
assert laptop_mode({"laptop": {"mode": "off"}}) is False
assert laptop_mode({}) is False

from maid_core import audio  # noqa: E402
class _OK:
    returncode = 0
_orig_run = audio.subprocess.run
_calls = []
def _fake_run(args, **kwargs):
    _calls.append(args)
    return _OK()
audio.subprocess.run = _fake_run
assert audio.restart_wireplumber() is True
assert list(_calls[0]) == ["systemctl", "--user", "try-restart", "wireplumber.service"]
class _FAIL:
    returncode = 1
_calls2 = []
def _fake_run2(args, **kwargs):
    _calls2.append(args)
    return _FAIL() if args[0] == "systemctl" else _OK()
audio.subprocess.run = _fake_run2
assert audio.restart_wireplumber() is True
assert _calls2[0][0] == "systemctl" and _calls2[1][0] == "rc-service"
audio.subprocess.run = _orig_run

from maid_core.report import shape, text  # noqa: E402
rows = [{"name": "Buds", "mac": "F0:00:00:00:00:01", "connected": True,
         "profile": "a2dp", "mic_text": "nobody", "holders": [],
         "battery": 74, "case": "n/a (connected)"}]
loaded = json.loads(shape("laptop", False, rows))
assert loaded["devices"][0]["battery"] == 74 and loaded["devices"][0]["connected"] is True
assert shape("laptop", False, []) == \
    '{"chassis": "laptop", "laptop_mode": false, "devices": []}'
spec = text("laptop", True, rows).splitlines()
assert spec[0] == "chassis:   laptop (laptop mode on)" and spec[1] == "Buds [F0:00:00:00:00:01]"
assert spec[5] == "  battery:   74%" and "autonomous" not in spec[3]
row_none = dict(rows[0], battery=None, connected=False, case=None)
spec_none = text("laptop", True, [row_none]).splitlines()
assert "  battery:   None%" in spec_none and not any("case:" in line for line in spec_none[2:])
empty = text("laptop", False, []).splitlines()
assert empty[-1].endswith("copy config.example.json to ~/.config/maid-watcher/config.json")
print("watcher unit checks passed")
EOF
grep -q "as_json" "$PKGDIR/watcher/maid-watcher" || fail "watcher status has no --json"
[ -f "$PKGDIR/watcher/maid-watcher.desktop" ] || fail "watcher desktop missing"
[ -f "$PKGDIR/watcher/maid-watcher.service" ] || fail "watcher unit missing"
grep -q "MemoryMax" "$PKGDIR/watcher/maid-watcher.service" || fail "watcher unit has no RAM cap"
grep -q "maid_audit maid-bt" "$PKGDIR/bin/bluetooth-toggle.sh" || fail "toggle not audited"
grep -q "audit-lib.sh" "$PKGDIR/bin/buds-fallback.sh" || fail "fallback audit lib missing"
grep -q "MaidLogs" "$PKGDIR/bin/audit-lib.sh" || fail "audit log dir missing"
grep -q "def audit" "$PKGDIR/watcher/maid_core/notify.py" || fail "watcher audit missing"
grep -q "MaidLogs" "$PKGDIR/install.sh" || fail "installer hides log location"
grep -q 'rm -f "$HOME/.config/autostart/maid-watcher.desktop"' "$PKGDIR/install.sh" || fail "installer allows double daemon"
[ -f "$PKGDIR/wireplumber/51-bt-no-suspend.conf" ] || fail "no-suspend conf missing"
grep -q "session.suspend-timeout-seconds" \
  "$PKGDIR/wireplumber/51-bt-no-suspend.conf" || fail "suspend knob missing"
grep -q "bluez_output" \
  "$PKGDIR/wireplumber/51-bt-no-suspend.conf" || fail "bluez match missing"
[ -f "$PKGDIR/wireplumber/52-bt-max-quality.conf" ] || fail "max-quality conf missing"
grep -q "bluez5.codecs" \
  "$PKGDIR/wireplumber/52-bt-max-quality.conf" || fail "codec ladder missing"
grep -q "bluez5.enable-sbc-xq" \
  "$PKGDIR/wireplumber/52-bt-max-quality.conf" || fail "sbc-xq knob missing"
[ -f "$PKGDIR/wireplumber/50-bt-safe-a2dp.conf" ] || fail "safe-a2dp conf missing"
grep -q "bluez5.codecs = \[ ldac aac sbc_xq sbc \]" \
  "$PKGDIR/wireplumber/50-bt-safe-a2dp.conf" || fail "safe codec list missing"
grep -q "a2dp_sink a2dp_source" \
  "$PKGDIR/wireplumber/50-bt-safe-a2dp.conf" || fail "safe a2dp roles missing"
grep -q "restart_wireplumber" "$PKGDIR/watcher/maid-watcher" || fail "resume wireplumber restart missing"
grep -q "try-restart" "$PKGDIR/watcher/maid_core/audio.py" || fail "wireplumber restart command missing"
grep -q "rc-service" "$PKGDIR/watcher/maid_core/audio.py" || fail "non-systemd openrc wireplumber restart missing"
grep -q "dinitctl" "$PKGDIR/watcher/maid_core/audio.py" || fail "non-systemd dinit wireplumber restart missing"
grep -q "_restart_wireplumber_fallback" "$PKGDIR/watcher/maid_core/audio.py" || fail "generic wireplumber restart fallback missing"
grep -q "50-bt-safe-a2dp.conf" "$PKGDIR/flake.nix" || fail "nix wireplumber config not wired"
grep -q "signal.SIGTERM" "$PKGDIR/watcher/maid-watcher" || fail "watcher ignores SIGTERM (shutdown reported as failure)"
grep -q "signal_add" "$PKGDIR/watcher/maid-watcher" || fail "watcher signal hook not integrated with GLib"
grep -q "After=pipewire.service wireplumber.service" "$PKGDIR/watcher/maid-watcher.service" || fail "watcher unit audio ordering missing"
if grep -q "Wants=bluetooth.service" "$PKGDIR/watcher/maid-watcher.service"; then
  fail "user watcher unit pulls the system bluetooth.service"
fi
grep -q "timeout 12 " "$PKGDIR/plasmoid/com.local.btearbuds/contents/ui/config/configBehavior.qml" || fail "bluev settings command has no timeout"
grep -q "timeout 20 " "$PKGDIR/plasmoid/com.local.btearbuds/contents/ui/config/configEarbuds.qml" || fail "device scan has no timeout"
grep -q "timeout 15 " "$PKGDIR/plasmoid/com.local.btearbuds/contents/ui/config/configEQ.qml" || fail "buds info command has no timeout"
grep -q "delay=6" "$PKGDIR/bin/bluetooth-toggle.sh" || fail "connect retry has no backoff"
grep -q "no default controller" "$PKGDIR/bin/bluetooth-toggle.sh" || fail "connect retry does not stop on terminal errors"
grep -q "CMD_SET_GAMING_MODE" "$PKGDIR/watcher/maid_core/soundcore.py" || fail "soundcore gaming-mode command missing"
grep -q "set_gaming_mode" "$PKGDIR/watcher/maid_core/soundcore.py" || fail "soundcore gaming-mode setter missing"
grep -q "OpenSCQ30" "$PKGDIR/watcher/maid_core/soundcore.py" || fail "control-busy message does not name the phone app"
grep -q "auto-connect suppressed (hands-off)" "$PKGDIR/bin/buds-fallback.sh" || fail "hands-off guard missing in connect helper"
grep -q "gaming_mode" "$PKGDIR/plasmoid/com.local.btearbuds/contents/ui/config/configEQ.qml" || fail "EQ page has no gaming-mode control"
grep -q "QUALITY_LOCK" "$PKGDIR/bin/buds-fallback.sh" || fail "quality lock missing (fallback)"
grep -q "QUALITY_LOCK" "$PKGDIR/bin/bluetooth-toggle.sh" || fail "quality lock missing (toggle)"
grep -q "QUALITY_LOCK" "$PKGDIR/bluetooth-buds.conf.example" || fail "quality lock undocumented"
grep -q "52-bt-max-quality" "$PKGDIR/install.sh" || fail "installer skips max-quality"
for u in "$PKGDIR"/systemd/*.service "$PKGDIR/watcher/maid-watcher.service"; do
  grep -q "ReadWritePaths=%h/MaidLogs" "$u" || fail "audit dir not writable in $u"
done
grep -q "ReadWritePaths=/run/user/%U" "$PKGDIR/systemd/buds-fallback.service" || fail "buds-fallback runtime state not writable under /run/user"
grep -q "StateDirectory=maid-bt" "$PKGDIR/systemd/buds-fallback.service" || fail "buds-fallback state directory not writable"
grep -q "StateDirectory=maid-watcher" "$PKGDIR/watcher/maid-watcher.service" || fail "watcher state directory not writable"
grep -q 'watcher/maid-watcher.service' "$PKGDIR/install.sh" || fail "installer never installs the watcher unit"
ok "watcher extras"
"$PYTHON3" - "$PKGDIR/watcher" <<'PYEOF_SC' || fail "soundcore gaming protocol failed"
import sys
sys.path.insert(0, sys.argv[1])
try:
    from maid_core import soundcore
except ModuleNotFoundError as exc:
    print("skip soundcore protocol (missing %s)" % exc)
    raise SystemExit(0)
body = bytearray(160)
body[146] = 1
state = soundcore.parse_state(bytes(body))
assert state["gaming_mode"] is True, state
body[146] = 0
assert soundcore.parse_state(bytes(body))["gaming_mode"] is False
dev = object.__new__(soundcore.Device)
dev._sock = object()
calls = []
dev._send = lambda cmd, body=b"": calls.append((cmd, body))
dev._recv_until = lambda want, timeout=4.0: b""
dev._wait_state = lambda: {"gaming_mode": True}
assert dev.set_gaming_mode(True) == {"gaming_mode": True}
assert calls == [((0x10, 0x85), b"\x01")], calls
print("soundcore gaming protocol passed")
PYEOF_SC
ok "soundcore gaming protocol"
grep -q "maid-airpods" "$PKGDIR/flake.nix" || fail "nix wrapper list has no maid-airpods"
grep -q "maid-airpods" "$PKGDIR/install.sh" || fail "uninstaller does not remove maid-airpods"
grep -q "GLib.PRIORITY_DEFAULT" "$PKGDIR/watcher/maid-watcher" || fail "airpods io watch missing priority"
grep -q "maid-qcy" "$PKGDIR/flake.nix" || fail "nix wrapper list has no maid-qcy"
grep -q "maid-qcy" "$PKGDIR/install.sh" || fail "uninstaller does not remove maid-qcy"
grep -q "isQCY" "$PKGDIR/plasmoid/com.local.btearbuds/contents/ui/config/configEQ.qml" || fail "settings page has no qcy controls"
grep -q "SYS_PYTHON" "$PKGDIR/install.sh" || fail "installer does not pick a python with dbus"
grep -q 'chmod +x "$dest"' "$PKGDIR/install.sh" || fail "installer loses exec bits on new scripts"
grep -q "LibrePods" "$PKGDIR/watcher/maid_core/airpods.py" || fail "airpods protocol credit missing"
grep -q "librepods" "$PKGDIR/THIRD-PARTY-NOTICES.md" || fail "third-party notice missing LibrePods"
"$PYTHON3" - "$PKGDIR/watcher" <<'PYEOF_AP' || fail "airpods protocol failed"
import sys
sys.path.insert(0, sys.argv[1])
from maid_core import airpods
from maid_core import models

# framing builders
assert airpods.handshake_packet() == bytes.fromhex(
    "00000400010002000000000000000000")
assert airpods.feature_flags_packet() == bytes.fromhex(
    "040004004d00ff00000000000000")
assert airpods.notification_request_packet() == bytes.fromhex(
    "040004000f00ffffffff")
assert airpods.control_packet(0x0D, b"\x02") == bytes.fromhex(
    "0400040009000d02000000")
assert airpods.rename_packet("AirPods") == bytes.fromhex(
    "040004001a00010700416972506f6473")

# battery packet from the AAP notes: right 100, left 99, case 17
batt = airpods.parse_packet(bytes.fromhex(
    "04000400040003020164020104016301010801110201"))
assert batt["kind"] == "battery", batt
by = {b["component"]: b for b in batt["batteries"]}
assert by["right"]["level"] == 100 and by["right"]["status"] == "discharging"
assert by["left"]["level"] == 99 and by["left"]["charging"] is True
assert by["case"]["level"] == 17 and by["case"]["status"] == "discharging"

# malformed / unknown packets are ignored, never crash
assert airpods.parse_packet(b"") is None
assert airpods.parse_packet(b"\x04\x00") is None
assert airpods.parse_packet(bytes.fromhex("00000000")) is None
assert airpods.parse_packet(bytes.fromhex("04000400040003020164")) is None
assert airpods.parse_packet(bytes.fromhex("04000400ff00")) is None

# single-headphone battery (AirPods Max style component 0x01)
solo = airpods.parse_packet(bytes.fromhex("040004000400010101640101"))
assert solo["batteries"] == [{
    "component": "headphone", "level": 100, "status": "charging",
    "charging": True}], solo

# ear detection
ear = airpods.parse_packet(bytes.fromhex("0400040006000100"))
assert ear["primary"] == "out-of-ear" and ear["secondary"] == "in-ear"
assert airpods.in_ear(ear) is True
assert airpods.in_ear(airpods.parse_packet(
    bytes.fromhex("0400040006000101"))) is False

# metadata packet from the AAP notes
info = airpods.parse_packet(bytes.fromhex(
    "040004001d0002d5000400416972506f64732050726f004133303438004170706c6520496e632e"
    "0051584e524848595850360036312e313836383034303030323030303030302e32373133003631"
    "2e313836383034303030323030303030302e3237313300312e302e3000636f6d2e6170706c652e"
    "6163636573736f72792e757064617465722e6170702e3731004859394c5432454632364a59004833"
    "504c5748444a32364b3000363335373533360089312a6567a5400f84a3ca234947efd40b90d78436"
    "ae5946748d70273e66066a2589300035333935303630363400"))
assert info["kind"] == "information"
assert info["name"] == "AirPods Pro", info
assert info["model_number"] == "A3048", info
assert info["manufacturer"] == "Apple Inc.", info

# control command state
dev = airpods.Device("AA:BB:CC:DD:EE:FF", use_lock=False)
dev._apply(airpods.parse_packet(bytes.fromhex("0400040009000d02000000")))
dev._apply(airpods.parse_packet(bytes.fromhex("0400040009002801000000")))
dev._apply(airpods.parse_packet(bytes.fromhex("0400040009002e32000000")))
dev._apply(batt)
st = dev.info_dict()
assert st["protocol"] == "airpods"
assert st["noise_mode"] == "anc" and st["conversation_awareness"] is True
assert st["adaptive_noise"] == 50 and st["battery"]["left"] == 99

# command sends the right packet and verifies the reply
class FakeConn:
    def __init__(self):
        self.sent = []
    def send(self, data):
        self.sent.append(data)
dev._conn = FakeConn()
dev._wait_control = lambda ident, timeout=2.5: dev._apply(
    {"kind": "control", "id": ident, "value": bytes((ident == 0x0D and 3 or 1,))})
dev.set_mode("transparency")
assert dev._conn.sent[-1] == airpods.control_packet(0x0D, b"\x03")
assert dev.info_dict()["noise_mode"] == "transparency"

# conversation / adaptive / rename: devices don't always echo, so the
# command is sent and state updates locally while contradiction fails
dev2 = airpods.Device("AA:BB:CC:DD:EE:FF", use_lock=False)
dev2._conn = FakeConn()
dev2._wait_control = lambda ident, timeout=2.5: None
dev2.set_conversation(True)
assert dev2._conn.sent[-1] == airpods.control_packet(0x28, b"\x01")
assert dev2.info_dict()["conversation_awareness"] is True
dev2.set_adaptive(42)
assert dev2._conn.sent[-1] == airpods.control_packet(0x2E, bytes((42,)))
assert dev2.info_dict()["adaptive_noise"] == 42
dev2.poll = lambda timeout=0.5: {"kind": "information"}
dev2.rename("Desk AirPods")
assert dev2._conn.sent[-1] == airpods.rename_packet("Desk AirPods")
assert dev2.info_dict()["name"] == "Desk AirPods"

# model DB marks AirPods as device-control
hit = models.lookup("AirPods Pro")
assert hit["brand"] == "apple" and "device-control" in hit["quirks"], hit
assert models.lookup("soundcore Liberty 5")["brand"] == "soundcore"
from maid_core import config as config_mod
assert config_mod.DEFAULTS["airpods"] == {"enabled": False,
                                         "pause_media": True}
print("airpods protocol passed")
PYEOF_AP
ok "airpods protocol"
"$PYTHON3" - "$PKGDIR/watcher" <<'PYEOF_QCY' || fail "qcy protocol/state failed"
import os, sys, tempfile
sys.path.insert(0, sys.argv[1])
os.environ["XDG_STATE_HOME"] = tempfile.mkdtemp()
from maid_core import qcy
from maid_core import models
assert qcy.PRESETS["classic"] == [3, 2, 0, -1, -1, 0, 2, 3, 4, 3]
assert qcy.rcsp_frame(0xFF, 0, b"") == bytes.fromhex("fedcbac0ff000100ef")
assert qcy.anc_frame("adaptive", 1) == qcy.rcsp_custom(0x17, bytes((1, 5, 0)), 1)
assert qcy.normalize_anc("anc") == "adaptive"
assert qcy.normalize_anc("normal") == "off"
dev = object.__new__(qcy.Device)
dev.state = qcy.load_state()
dev.sn = 0
dev.write_path = "x"
dev.device_path = "p/q"
dev.notify_path = "n"
dev.name = "QCY H3 Pro"
calls = []
dev.write_frame = lambda frame: calls.append(frame)
dev.set_anc("adaptive")
assert dev.state["anc_mode"] == "adaptive"
dev.set_eq_preset("classic")
assert dev.state["eq"] == qcy.PRESETS["classic"] and dev.state["eq_preset"] == "classic"
dev.set_eq_gains([1, 2, 3, 4, 5, 6, 7, 8, 9, 10])
assert dev.state["eq"] == [1, 2, 3, 4, 5, 6, 7, 8, 8, 8]
assert dev.state["eq_preset"] == "custom"
dev.set_ldac(True)
assert dev.state["ldac"] is True and dev.state["multipoint"] is False
dev.set_multipoint(True)
assert dev.state["multipoint"] is True and dev.state["ldac"] is False
dev.set_game(True)
dev.set_balance(77)
dev.set_auto_off(30)
dev.set_disconnect_power_off(True)
dev.find_tone()
assert len(calls) == 10, len(calls)
st = qcy.load_state()
assert st["balance"] == 77 and st["auto_off_minutes"] == 30
assert st["disconnect_power_off"] is True and st["gaming_mode"] is True
info = dev.info_dict()
assert info["protocol"] == "qcy" and info["eq_preset"] == "custom"
hit = models.lookup("QCY H3 Pro")
assert hit["brand"] == "qcy" and hit["model"] == "H3 Pro", hit
assert "device-control" in hit["quirks"], hit
assert "device-control" not in models.lookup("QCY H3")["quirks"]
print("qcy protocol/state passed")
PYEOF_QCY
ok "qcy protocol/state"
grep -q "fallback_grab" "$PKGDIR/watcher/config.example.json" || fail "grab config missing"
grep -q "phones_up" "$PKGDIR/watcher/maid-watcher" || fail "grab logic missing"
ok "fallback grab present"
"$PYTHON3" - "$PKGDIR/watcher" <<'PYEOF2' || fail "router unit failed"
import sys
sys.path.insert(0, sys.argv[1])
from maid_core import audio
moved = []
def fake(args):
    if args == ["get-default-sink"]:
        return "bluez_output.XX.1\n"
    if args == ["list", "sinks"]:
        return ("Sink #44\n\tName: alsa_output.usb-dac.analog-stereo\n"
                "Sink #61\n\tName: bluez_output.XX.1\n"
                "Sink #83\n\tName: easyeffects_sink\n")
    if args == ["list", "sink-inputs"]:
        return ("Sink Input #10\n\tSink: 44\n\tapplication.name = \"Vesktop\"\n\tCorked: no\n\tMute: no\n"
                "Sink Input #11\n\tSink: 44\n\tapplication.name = \"Vesktop\"\n\tCorked: yes\n\tMute: no\n"
                "Sink Input #12\n\tSink: 44\n\tapplication.name = \"Vesktop\"\n\tCorked: no\n\tMute: yes\n"
                "Sink Input #13\n\tSink: 61\n\tapplication.name = \"Firefox\"\n"
                "Sink Input #14\n\tSink: 83\n\tapplication.name = \"Vesktop\"\n\tCorked: no\n\tMute: no\n")
    if args[:1] == ["move-sink-input"]:
        moved.append(tuple(args))
        return ""
    return ""
audio._pactl = fake
audio._pw_dump = lambda: []                       # hermetic: no live PipeWire here
assert audio.route_comms_to_default() == 1, "only the sounding stream moves"
assert moved == [("move-sink-input", "10", "bluez_output.XX.1")], moved
moved.clear()
assert audio.route_comms_to_default(audible_only=False) == 3, \
    "with the gate off, every stranded stream moves"
assert [m[1] for m in moved] == ["10", "11", "12"], moved
audio._pactl = lambda args: "Sink Input #20\n\tCorked: yes\n\tMute: no\n" \
    if args == ["list", "sink-inputs"] else ""
assert audio.audible_now() is False, "a corked stream is silent: nothing sounding"
audio._pactl = lambda args: "Sink Input #21\n\tCorked: no\n\tMute: no\n" \
    if args == ["list", "sink-inputs"] else ""
assert audio.audible_now() is True, "uncorked and unmuted: sounding"
print("router unit passed")
PYEOF2
ok "comms router unit"
"$PYTHON3" - "$PKGDIR/watcher" <<'PYEOF2' || fail "flap watch failed"
import sys
sys.path.insert(0, sys.argv[1])
from maid_core.flaps import CALM_S, HOLD_S, LIMIT, WINDOW_S, FlapWatch

w = FlapWatch()
t = 1000.0
assert not w.hot("a", t) and w.settled("a", t) is False and w.last_down("a", t) is None
# LIMIT drops inside the window stand the watcher down
for i in range(LIMIT):
    w.note_down("a", t + 4 * i)
assert w.hot("a", t + 4 * LIMIT), "a tug-of-war must stand down"
assert w.stand_down("a", t + 4 * LIMIT) is True      # first arm: the one notice
assert w.stand_down("a", t + 4 * LIMIT + 1) is False  # never again meanwhile
assert w.hot("a", t + 4 * LIMIT + 2)
assert w.hot("a", t + CALM_S + WINDOW_S + 1) is False, "calm over: old hops are history"
# old single hops stop counting on their own (window, not the queue)
w2 = FlapWatch(); w2.note_down("b", t)
assert w2.hot("b", t + WINDOW_S + 1) is False
assert w2.last_down("b", t + WINDOW_S + 1) is not None, "history is kept for settling"
# a held link forgets everything exactly once
w3 = FlapWatch()
for i in range(LIMIT):
    w3.note_down("c", t + i)
assert w3.hot("c", t + LIMIT)
last = w3.last_down("c", t + LIMIT)
assert w3.settled("c", last + HOLD_S - 1) is False, "not yet held long enough"
assert w3.settled("c", last + HOLD_S) is True, "HOLD_S of quiet clears the slate"
assert w3.settled("c", t + LIMIT + HOLD_S + 5) is False and not w3.hot("c", t + LIMIT + HOLD_S + 5)
# forgetting is instant and total
w3.note_down("d", t); w3.forget("d")
assert not w3.hot("d", t) and w3.settled("d", t + HOLD_S) is False and w3.last_down("d", t) is None
print("flap watch passed")
PYEOF2
ok "flap storm stands down"
mkdir -p /tmp/btstub
printf '#!/bin/sh\necho "2: bnep0: <UP> mtu 1500"\necho "    inet 192.0.2.1/24 scope global bnep0"\n' > /tmp/btstub/ip
chmod +x /tmp/btstub/ip
PATH=/tmp/btstub:/usr/bin:/bin ${PYTHON3:-python3} - "$PKGDIR/watcher" <<'PYEOF2' || fail "bnep detect failed"
import os
import sys
import types
from unittest.mock import MagicMock
sys.path.insert(0, sys.argv[1])
for m in ["dbus", "dbus.mainloop", "dbus.mainloop.glib", "gi", "gi.repository"]:
    sys.modules[m] = MagicMock()
g = {"__name__": "bt-test", "__file__": os.path.join(sys.argv[1], "maid-watcher")}
exec(compile(open(os.path.join(sys.argv[1], "maid-watcher")).read(), "maid-watcher", "exec"), g)
assert g["Daemon"]._bnep_up() is True, "bnep with inet not detected"
print("bnep detect passed")
PYEOF2
PATH=/usr/bin:/bin ${PYTHON3:-python3} - "$PKGDIR/watcher" <<'PYEOF3' || fail "bnep absent misdetected"
import os
import sys
import types
from unittest.mock import MagicMock
sys.path.insert(0, sys.argv[1])
for m in ["dbus", "dbus.mainloop", "dbus.mainloop.glib", "gi", "gi.repository"]:
    sys.modules[m] = MagicMock()
g = {"__name__": "bt-test", "__file__": os.path.join(sys.argv[1], "maid-watcher")}
exec(compile(open(os.path.join(sys.argv[1], "maid-watcher")).read(), "maid-watcher", "exec"), g)
assert g["Daemon"]._bnep_up() is False, "no bnep must be False"
print("bnep absent passed")
PYEOF3
rm -rf /tmp/btstub
ok "bluetooth fallback link detect"
mkdir -p /tmp/micstub
cat > /tmp/micstub/pw-dump <<'STUBEOF'
#!/usr/bin/env bash
cat <<'JSONEOF'
[{"id": 7, "type": "PipeWire:Interface:Node", "info": {"state": "running", "props": {"media.class": "Stream/Input/Audio", "application.name": "Vesktop", "node.name": "chromium_capture"}}},
{"id": 9, "type": "PipeWire:Interface:Node", "info": {"state": "suspended", "props": {"media.class": "Stream/Input/Audio", "application.name": "Firefox", "node.name": "x"}}}
]
JSONEOF
STUBEOF
chmod +x /tmp/micstub/pw-dump
PATH="/tmp/micstub:$PATH" ${PYTHON3:-python3} - "$PKGDIR/watcher" <<'PYEOF2' || fail "mic holder detect failed"
import sys
sys.path.insert(0, sys.argv[1])
from maid_core import audio
holders = audio.mic_holders()
assert holders == [("Vesktop", "chromium_capture")], holders
print("mic holder detect passed")
PYEOF2
ok "mic holder detect"
rm -rf /tmp/micstub

echo "== degraded mode (missing/outdated deps) =="
mkdir -p /tmp/maidbt-emptybin
# strip PATH only for the script; check its output with a normal PATH, or
# grep itself can't be found and the check below reads as a false failure
( export PATH=/tmp/maidbt-emptybin
  "${BASH:-/bin/bash}" "$PKGDIR/bin/bluetooth-toggle.sh" status > /tmp/maidbt-deg.out 2>&1 )
code=$?
[ "$code" -eq 2 ] || fail "no clean exit without bluetoothctl (got $code)"
grep -q "missing required tool: bluetoothctl" /tmp/maidbt-deg.out || fail "no clean missing-tool message"
! grep -q "command not found" /tmp/maidbt-deg.out || fail "tool noise leaked"
ok "clean failure without bluetoothctl"
"$PYTHON3" - "$PKGDIR/watcher" <<'PYEOF2' || fail "watcher degraded helpers crashed"
import os, sys
os.environ["PATH"] = "/tmp/maidbt-emptybin"
sys.path.insert(0, sys.argv[1])
from maid_core import audio
assert audio.bluez_card_id("AA:BB:CC:DD:EE:FF") is None
assert audio.set_profile_a2dp("AA:BB:CC:DD:EE:FF") is False
assert audio.find_app_streams(["discord"]) == []
assert audio.active_profile("AA:BB:CC:DD:EE:FF") is None
print("watcher degraded helpers clean")
PYEOF2
ok "watcher helpers survive missing tools"
rm -rf /tmp/maidbt-emptybin /tmp/maidbt-deg.out

echo "== installer dry run =="
rm -rf /tmp/maidbt-t; mkdir -p /tmp/maidbt-t
HOME=/tmp/maidbt-t bash "$PKGDIR/install.sh" --check >/dev/null 2>&1 || fail "install --check"
[ -e /tmp/maidbt-t/.local/bin/bluetooth-toggle.sh ] && fail "dry run wrote files"
ok "installer dry run clean"

echo "== porcelain state readout =="
# stubbed like the rest of the suite: no real bluez/pulse needed here
rm -rf /tmp/maidbt-p && mkdir -p /tmp/maidbt-p/stubs /tmp/maidbt-p/.config
cat > /tmp/maidbt-p/stubs/bluetoothctl <<'EOF'
#!/usr/bin/env bash
# fake adapter: powered, buds never connected
case "$*" in
  *show*) echo "Controller AA:BB:CC:DD:EE:FF test"; echo "Powered: yes" ;;
  *info*) echo "Device 11:22:33:44:55:66 (public)"; echo "Connected: no" ;;
  *) exit 1 ;;
esac
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-p/stubs/pactl
# stub rfkill too: the toggle resolves /usr/sbin/rfkill outside PATH, so
# without one the host's real radio state (blocked or not) leaks into
# the suite and "hardware-free" becomes host-dependent
printf '#!/usr/bin/env bash\necho "0: hci0: Bluetooth"; echo "Soft blocked: no"; echo "Hard blocked: no"\n' > /tmp/maidbt-p/stubs/rfkill
chmod +x /tmp/maidbt-p/stubs/*
printf 'BUDS_MAC="11:22:33:44:55:66"\nFALLBACK_SINK="test-sink"\n' > /tmp/maidbt-p/.config/bluetooth-buds.conf
# XDG_RUNTIME_DIR is isolated with the rest: without it the porcelain
# state file lands in the real /run/user/<uid> - the test would read
# the host's live state and overwrite it with the sandbox's "on"
state=$(XDG_RUNTIME_DIR=/tmp/maidbt-p PATH="/tmp/maidbt-p/stubs:$PATH" HOME=/tmp/maidbt-p bash "$PKGDIR/bin/bluetooth-toggle.sh" porcelain 2>/dev/null || true)
case "$state" in
  off|on|buds|phone) ok "porcelain -> $state" ;;
  *) fail "porcelain garbage (stub adapter, expected off|on|buds|phone): '$state'" ;;
esac
rm -rf /tmp/maidbt-p

echo "== porcelain knows phone vs PC =="
rm -rf /tmp/maidbt-ph && mkdir -p /tmp/maidbt-ph/stubs /tmp/maidbt-ph/.config
cat > /tmp/maidbt-ph/stubs/bluetoothctl <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *show*) echo "Controller AA:BB:CC:DD:EE:FF test"; echo "Powered: yes" ;;
  *info*) echo "Device 11:22:33:44:55:66 (public)"; echo "Connected: yes" ;;
  *) exit 1 ;;
esac
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-ph/stubs/pactl
printf '#!/usr/bin/env bash\necho "0: hci0: Bluetooth"; echo "Soft blocked: no"; echo "Hard blocked: no"\n' > /tmp/maidbt-ph/stubs/rfkill
chmod +x /tmp/maidbt-ph/stubs/*
printf 'BUDS_MAC="11:22:33:44:55:66"\nFALLBACK_SINK="test-sink"\n' > /tmp/maidbt-ph/.config/bluetooth-buds.conf
printf '%s 1200\n' "$(date +%s)" > /tmp/maidbt-ph/bt-hands-off
printf 'phone\n' > /tmp/maidbt-ph/bt-hands-mode
state=$(XDG_RUNTIME_DIR=/tmp/maidbt-ph PATH="/tmp/maidbt-ph/stubs:$PATH" HOME=/tmp/maidbt-ph bash "$PKGDIR/bin/bluetooth-toggle.sh" porcelain 2>/dev/null || true)
[ "$state" = "phone" ] || fail "release state should be phone (got '$state')"
printf 'radio\n' > /tmp/maidbt-ph/bt-hands-mode
state=$(XDG_RUNTIME_DIR=/tmp/maidbt-ph PATH="/tmp/maidbt-ph/stubs:$PATH" HOME=/tmp/maidbt-ph bash "$PKGDIR/bin/bluetooth-toggle.sh" porcelain 2>/dev/null || true)
[ "$state" = "buds" ] || fail "radio-only state should stay buds (got '$state')"
# new semantics: inside the phone hand-off window the state stays
# "phone" even after the PC dropped the buds' link (the drop is the
# point - the phone is about to claim them). stub says not connected now.
sed -i 's/Connected: yes/Connected: no/' /tmp/maidbt-ph/stubs/bluetoothctl
printf 'phone\n' > /tmp/maidbt-ph/bt-hands-mode
state=$(XDG_RUNTIME_DIR=/tmp/maidbt-ph PATH="/tmp/maidbt-ph/stubs:$PATH" HOME=/tmp/maidbt-ph bash "$PKGDIR/bin/bluetooth-toggle.sh" porcelain 2>/dev/null || true)
[ "$state" = "phone" ] || fail "phone hand-off window should stay phone after the PC lets go (got '$state')"
rm -rf /tmp/maidbt-ph
ok "porcelain distinguishes phone from PC"

echo "== porcelain steady with noisy adapter =="
# `grep -q` exits at the first match. a real bluetoothctl keeps writing its
# device tree afterwards, takes SIGPIPE, and pipefail used to turn a match
# into a failure: the applet then flickered between off, on and buds while
# the earbuds stayed connected. the fake adapter is deliberately chatty.
# porcelain also publishes a state file; isolating XDG_RUNTIME_DIR keeps
# that to this sandbox, and each run drops it so the compute path is
# what actually gets exercised (the cache must not mask real regressions).
rm -rf /tmp/maidbt-noise && mkdir -p /tmp/maidbt-noise/stubs /tmp/maidbt-noise/.config
cat > /tmp/maidbt-noise/stubs/bluetoothctl <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *show*) echo "Controller AA:BB:CC:DD:EE:FF test"; echo "Powered: yes"; seq 1 20000 ;;
  *info*) echo "Device 11:22:33:44:55:66 (public)"; echo "Connected: yes"; seq 1 20000 ;;
  *) exit 1 ;;
esac
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-noise/stubs/pactl
printf '#!/usr/bin/env bash\necho "0: hci0: Bluetooth"; echo "Soft blocked: no"; echo "Hard blocked: no"\n' > /tmp/maidbt-noise/stubs/rfkill
chmod +x /tmp/maidbt-noise/stubs/*
printf 'BUDS_MAC="11:22:33:44:55:66"\nFALLBACK_SINK="test-sink"\n' > /tmp/maidbt-noise/.config/bluetooth-buds.conf
for i in 1 2 3 4 5; do
  rm -f /tmp/maidbt-noise/bt-state
  state=$(XDG_RUNTIME_DIR=/tmp/maidbt-noise PATH="/tmp/maidbt-noise/stubs:$PATH" HOME=/tmp/maidbt-noise bash "$PKGDIR/bin/bluetooth-toggle.sh" porcelain 2>/dev/null || true)
  [ "$state" = "buds" ] || fail "noisy adapter state should stay buds (got '$state' on run $i)"
done
rm -rf /tmp/maidbt-noise
ok "porcelain steady with noisy adapter"

echo "== porcelain sees a generic connected headset =="
rm -rf /tmp/maidbt-g2 && mkdir -p /tmp/maidbt-g2/stubs /tmp/maidbt-g2/.config
cat > /tmp/maidbt-g2/stubs/bluetoothctl <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *show*) echo "Controller AA:BB:CC:DD:EE:FF test"; echo "Powered: yes" ;;
  *info*11:22:33:44:55:66*) echo "Device 11:22:33:44:55:66 (public)"; echo "Connected: no" ;;
  *info*84:AC:60:03:54:FA*) echo "Device 84:AC:60:03:54:FA (public)"; echo "Connected: yes"; echo "UUID: Audio Sink (0000110b-0000-1000-8000-00805f9b34fb)" ;;
  *info*) echo "Connected: no" ;;
  *) exit 1 ;;
esac
EOF
cat > /tmp/maidbt-g2/stubs/pactl <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *short*sinks*) printf '83\teasyeffects_sink\tPipeWire\n161\tbluez_output.84_AC_60_03_54_FA.1\tPipeWire\n' ;;
  *info*) echo "Default Sink: bluez_output.84_AC_60_03_54_FA.1" ;;
  *) exit 0 ;;
esac
EOF
printf '#!/usr/bin/env bash\necho "0: hci0: Bluetooth"; echo "Soft blocked: no"; echo "Hard blocked: no"\n' > /tmp/maidbt-g2/stubs/rfkill
chmod +x /tmp/maidbt-g2/stubs/*
printf 'BUDS_MAC="11:22:33:44:55:66"\nFALLBACK_SINK="test-sink"\n' > /tmp/maidbt-g2/.config/bluetooth-buds.conf
state=$(XDG_RUNTIME_DIR=/tmp/maidbt-g2 PATH="/tmp/maidbt-g2/stubs:$PATH" HOME=/tmp/maidbt-g2 bash "$PKGDIR/bin/bluetooth-toggle.sh" porcelain 2>/dev/null || true)
[ "$state" = "buds" ] || fail "generic connected headset should read buds (got '$state')"
out=$(XDG_RUNTIME_DIR=/tmp/maidbt-g2 PATH="/tmp/maidbt-g2/stubs:$PATH" HOME=/tmp/maidbt-g2 bash "$PKGDIR/bin/bluetooth-toggle.sh" status 2>/dev/null || true)
echo "$out" | grep -q "Earbuds (84:AC:60:03:54:FA): CONNECTED" || fail "status misses generic headset: $out"
rm -rf /tmp/maidbt-g2
ok "porcelain sees a generic connected headset"

echo "== easyeffects stops and restarts around link teardown =="
rm -rf /tmp/maidbt-ee; mkdir -p /tmp/maidbt-ee/stubs /tmp/maidbt-ee/.config /tmp/maidbt-ee/state
cat > /tmp/maidbt-ee/stubs/bluetoothctl <<'EOF'
#!/usr/bin/env bash
S="${STUBSTATE:-/tmp/maidbt-ee/state}"
case "$*" in
  *show*) echo "Controller AA:BB:CC:DD:EE:FF test"; echo "Powered: yes" ;;
  *info*11:22:33:44:55:66*) echo "Device 11:22:33:44:55:66 (public)"; echo "Connected: yes" ;;
  *disconnect*) echo "disconnect" >> "$S/bt.txt"; echo "Successful disconnected" ;;
  *power*) echo "power $2" >> "$S/bt.txt" ;;
  *trust*) : ;;
  *) exit 1 ;;
esac
EOF
cat > /tmp/maidbt-ee/stubs/pactl <<'EOF'
#!/usr/bin/env bash
S="${STUBSTATE:-/tmp/maidbt-ee/state}"
case "$*" in
  *short*sinks*) printf '11\ttestsink\tPipeWire\n83\teasyeffects_sink\tPipeWire\n161\tbluez_output.11_22_33_44_55_66.1\tPipeWire\n' ;;
  *short*sink-inputs*) : ;;
  *list*sinks*) printf 'Sink #161\n\tName: bluez_output.11_22_33_44_55_66.1\n' ;;
  *info*) echo "Default Sink: $(cat "$S/default" 2>/dev/null)" ;;
  *set-default-sink*) echo "$2" > "$S/default"; echo "set-default $2" >> "$S/calls" ;;
  *suspend-sink*|*move-sink-input*|*get-sink-volume*) : ;;
  *) exit 0 ;;
esac
EOF
cat > /tmp/maidbt-ee/stubs/systemctl <<'EOF'
#!/usr/bin/env bash
S="${STUBSTATE:-/tmp/maidbt-ee/state}"
case "$*" in
  *list-units*) echo "app-com.github.wwmm.easyeffects@autostart.service loaded active running Easy Effects" ;;
  *stop*easyeffects*) echo "stop" >> "$S/ee.txt" ;;
  *start*easyeffects*) echo "start" >> "$S/ee.txt" ;;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\necho "0: hci0: Bluetooth"; echo "Soft blocked: yes"; echo "Hard blocked: no"\n' > /tmp/maidbt-ee/stubs/rfkill
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-ee/stubs/notify-send
printf '#!/usr/bin/env bash\nexit 1\n' > /tmp/maidbt-ee/stubs/kdeconnect-cli
chmod +x /tmp/maidbt-ee/stubs/*
printf 'BUDS_MAC="11:22:33:44:55:66"\nFALLBACK_SINK="testsink-fallback"\nAPP_CYCLE=0\n' > /tmp/maidbt-ee/.config/bluetooth-buds.conf
printf '82\ttestsink-fallback\tPipeWire\n' >> /tmp/maidbt-ee/state/sinks
printf 'bluez_output.11_22_33_44_55_66.1\n' > /tmp/maidbt-ee/state/default
STUBSTATE=/tmp/maidbt-ee/state XDG_RUNTIME_DIR=/tmp/maidbt-ee XDG_STATE_HOME=/tmp/maidbt-ee/state \
HOME=/tmp/maidbt-ee PATH="/tmp/maidbt-ee/stubs:$PATH" \
timeout 40 bash "$PKGDIR/bin/bluetooth-toggle.sh" off > /tmp/maidbt-ee/off.log 2>&1 || true
grep -q "^stop$" /tmp/maidbt-ee/state/ee.txt 2>/dev/null || fail "EasyEffects was not stopped before teardown: $(cat /tmp/maidbt-ee/off.log 2>/dev/null)"
grep -q "^start$" /tmp/maidbt-ee/state/ee.txt 2>/dev/null || fail "EasyEffects was not started after teardown"
[ "$(head -n 1 /tmp/maidbt-ee/state/ee.txt)" = "stop" ] || fail "EasyEffects restart order wrong"
rm -rf /tmp/maidbt-ee
ok "easyeffects stops and restarts around link teardown"

echo "== unconfigured daemon refuses =="
# buds-fallback checks `need bluetoothctl` / `need pactl` before it reads its
# config, so without stubs this test passes or fails on whatever the host has
# installed - ubuntu ci has no bluez and never reached the refusal we want.
rm -rf /tmp/maidbt-t; mkdir -p /tmp/maidbt-t/stubs
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-t/stubs/bluetoothctl
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-t/stubs/pactl
chmod +x /tmp/maidbt-t/stubs/*
out=$(PATH="/tmp/maidbt-t/stubs:$PATH" XDG_RUNTIME_DIR=/tmp/maidbt-t HOME=/tmp/maidbt-t timeout 3 bash "$PKGDIR/bin/buds-fallback.sh" 2>&1 || true)
echo "$out" | grep -q "not configured" || fail "refusal message missing: $out"
ok "unconfigured refusal"

echo "== hands-off suppresses auto-grab =="
rm -rf /tmp/maidbt-t; mkdir -p /tmp/maidbt-t/stubs /tmp/maidbt-t/.config
cat > /tmp/maidbt-t/stubs/bluetoothctl <<'EOF'
#!/usr/bin/env bash
# fake adapter: always powered, buds never connected, connects always fail
case "$*" in
  *show*) echo "Controller AA:BB:CC:DD:EE:FF test"; echo "	Powered: yes" ;;
  *info*) echo "Device 11:22:33:44:55:66 (public)"; echo "	Connected: no" ;;
  *connect*) echo "Failed to connect: not available"; exit 1 ;;
  *) exit 1 ;;
esac
EOF
# silence cross-boundary side effects: no real phone pings, no real popups.
printf '#!/usr/bin/env bash\nexit 1\n' > /tmp/maidbt-t/stubs/kdeconnect-cli
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-t/stubs/notify-send
# pactl is the daemon's second hard requirement, and ubuntu ci has no
# pulseaudio-utils - without this stub the daemon quits before ever trying.
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-t/stubs/pactl
chmod +x /tmp/maidbt-t/stubs/*
printf 'BUDS_MAC="11:22:33:44:55:66"\nFALLBACK_SINK="test-sink"\n' > /tmp/maidbt-t/.config/bluetooth-buds.conf
export PATH="/tmp/maidbt-t/stubs:$PATH"
date +%s > /tmp/maidbt-t/bt-hands-off
export XDG_RUNTIME_DIR=/tmp/maidbt-t
out=$(HOME=/tmp/maidbt-t timeout 8 bash "$PKGDIR/bin/buds-fallback.sh" 2>&1 || true)
echo "$out" | grep -q "auto-connect attempt" && fail "grabbed despite hands-off"
ok "hands-off honored"
rm -f /tmp/maidbt-t/bt-hands-off
out=$(HOME=/tmp/maidbt-t timeout 14 bash "$PKGDIR/bin/buds-fallback.sh" 2>&1 || true)
echo "$out" | grep -q "auto-connect attempt" || fail "no attempt without hands-off"
ok "retry fires when free"

echo "== generic headset auto-switch =="
rm -rf /tmp/maidbt-g; mkdir -p /tmp/maidbt-g/stubs /tmp/maidbt-g/.config /tmp/maidbt-g/state
cat > /tmp/maidbt-g/stubs/bluetoothctl <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *show*) printf 'Controller STUB\n\tPowered: yes\n' ;;
  *Paired*) echo "Device AA:BB:CC:DD:EE:FF Test Headset" ;;
  *11:22:33:44:55:66*) echo "Connected: no" ;;
  *AA:BB:CC:DD:EE:FF*) printf 'UUID: Audio Sink (0000110b-0000-1000-8000-00805f9b34fb)\n\tClass: 0x00240404 (2360324)\n\tConnected: no\nAlias: Test Headset\n' ;;
  *info*) echo "Alias: Test Headset" ;;
  *connect*) echo "Failed to connect"; exit 1 ;;
  *) exit 1 ;;
esac
exit 0
EOF
cat > /tmp/maidbt-g/stubs/pactl <<'EOF'
#!/usr/bin/env bash
S="${STUBSTATE:-/tmp}"
case "$*" in
  *short*sinks*) cat "$S/sinks" 2>/dev/null ;;
  *short*sink-inputs*) printf '11 44 10 PipeWire\n14 83 10 PipeWire\n' ;;
  *info*) echo "Default Sink: $(cat "$S/default" 2>/dev/null)" ;;
  *set-default-sink*) echo "set-default $2" >> "$S/calls"; echo "$2" > "$S/default" ;;
  *suspend-sink*) : ;;
  *move-sink-input*) echo "move $2 -> $3" >> "$S/calls" ;;
  *list*cards*) : ;;
esac
exit 0
EOF
chmod +x /tmp/maidbt-g/stubs/*
# silence cross-boundary side effects: no real phone pings, no real popups.
printf '#!/usr/bin/env bash\nexit 1\n' > /tmp/maidbt-g/stubs/kdeconnect-cli
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-g/stubs/notify-send
chmod +x /tmp/maidbt-g/stubs/*
printf 'BUDS_MAC="11:22:33:44:55:66"\nFALLBACK_SINK="testsink-fallback"\n' > /tmp/maidbt-g/.config/bluetooth-buds.conf
export STUBSTATE=/tmp/maidbt-g/state
export PATH="/tmp/maidbt-g/stubs:$PATH" XDG_RUNTIME_DIR=/tmp/maidbt-g
printf '11 testsink\n83 easyeffects_sink\n50 testsink-fallback\n' > /tmp/maidbt-g/state/sinks
echo "testsink" > /tmp/maidbt-g/state/default
HOME=/tmp/maidbt-g timeout 30 bash "$PKGDIR/bin/buds-fallback.sh" > /tmp/maidbt-g/daemon.log 2>&1 &
DPID=$!
sleep 3
[ -f /tmp/maidbt-g/state/calls ] && fail "switched with nothing new"
grep -q "priority connect attempt to headset AA:BB:CC:DD:EE:FF" /tmp/maidbt-g/daemon.log || fail "no priority sweep for paired headset"
ok "silent on steady state + priority sweep attempted"
echo "77 bluez_output.AA_BB_CC_DD_EE_FF.1" >> /tmp/maidbt-g/state/sinks
sleep 5
grep -q "set-default bluez_output.AA_BB_CC_DD_EE_FF.1" /tmp/maidbt-g/state/calls || fail "no auto-switch to new headset"
grep -q "move 11 -> bluez_output.AA_BB_CC_DD_EE_FF.1" /tmp/maidbt-g/state/calls || fail "streams not moved"
if grep -q "move 14 ->" /tmp/maidbt-g/state/calls; then
  fail "EasyEffects stream was moved out of the effect chain"
fi
[ "$(cat /tmp/maidbt-g/state/default)" = "bluez_output.AA_BB_CC_DD_EE_FF.1" ] || fail "default not flipped"
ok "new headset grabbed + routed"
n_before=$(grep -c "testsink-fallback" /tmp/maidbt-g/state/calls || true)
sed -i '/bluez_output/d' /tmp/maidbt-g/state/sinks
sleep 7
n_after=$(grep -c "testsink-fallback" /tmp/maidbt-g/state/calls || true)
[ "$n_after" -gt "$n_before" ] || fail "vanished default not parked"
ok "vanished device parked on fallback"
kill "$DPID" 2>/dev/null || true
wait 2>/dev/null || true
rm -rf /tmp/maidbt-g
export PATH=$(echo "$PATH" | sed 's|/tmp/maidbt-g/stubs:||')
unset STUBSTATE

echo "== stale sink index fails loud =="
rm -rf /tmp/maidbt-x; mkdir -p /tmp/maidbt-x/stubs /tmp/maidbt-x/.config /tmp/maidbt-x/state
cat > /tmp/maidbt-x/stubs/bluetoothctl <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *show*) printf 'Controller STUB\n\tPowered: yes\n' ;;
  *info*) printf 'Alias: Test Buds\n\tConnected: no\n' ;;
  *connect*) echo "Failed to connect"; exit 1 ;;
  *) exit 1 ;;
esac
exit 0
EOF
cat > /tmp/maidbt-x/stubs/pactl <<'EOF'
#!/usr/bin/env bash
S="${STUBSTATE:-/tmp}"
case "$*" in
  *short*sinks*) cat "$S/sinks" 2>/dev/null ;;
  *short*sink-inputs*) : ;;
  *info*) echo "Default Sink: $(cat "$S/default" 2>/dev/null)" ;;
  *set-default-sink*) echo "set-default $2" >> "$S/calls" ;;
  *suspend-sink*|*move-sink-input*|*short*cards*|*list*cards*) : ;;
esac
exit 0
EOF
chmod +x /tmp/maidbt-x/stubs/*
# silence cross-boundary side effects: no real phone pings, no real popups.
printf '#!/usr/bin/env bash\nexit 1\n' > /tmp/maidbt-x/stubs/kdeconnect-cli
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-x/stubs/notify-send
chmod +x /tmp/maidbt-x/stubs/*
printf 'BUDS_MAC="11:22:33:44:55:66"\nFALLBACK_SINK="3543"\n' > /tmp/maidbt-x/.config/bluetooth-buds.conf
echo "77 bluez_output.11_22_33_44_55_66.1" > /tmp/maidbt-x/state/sinks
echo "bluez_output.11_22_33_44_55_66.1" > /tmp/maidbt-x/state/default
STUBSTATE=/tmp/maidbt-x/state PATH="/tmp/maidbt-x/stubs:$PATH" XDG_RUNTIME_DIR=/tmp/maidbt-x \
  HOME=/tmp/maidbt-x timeout 30 bash "$PKGDIR/bin/buds-fallback.sh" > /tmp/maidbt-x/daemon.log 2>&1 &
XPID=$!
sleep 9
grep -q "is a pulse index" /tmp/maidbt-x/daemon.log || fail "stale index config not warned"
grep -q 'fallback sink "3543" not found' /tmp/maidbt-x/daemon.log || fail "missing fallback not logged"
[ ! -f /tmp/maidbt-x/state/calls ] || fail "parked blind onto a stale index"
kill "$XPID" 2>/dev/null || true
wait 2>/dev/null || true
ok "stale sink index fails loud"
rm -rf /tmp/maidbt-x

echo "== quality lock pins A2DP =="
rm -rf /tmp/maidbt-q; mkdir -p /tmp/maidbt-q/stubs /tmp/maidbt-q/.config /tmp/maidbt-q/state
cat > /tmp/maidbt-q/stubs/bluetoothctl <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *show*) printf 'Controller STUB\n\tPowered: yes\n' ;;
  *11:22:33:44:55:66*) printf 'Device 11:22:33:44:55:66 Test Buds\n\tConnected: yes\n' ;;
  *) exit 1 ;;
esac
exit 0
EOF
cat > /tmp/maidbt-q/stubs/pactl <<'EOF'
#!/usr/bin/env bash
S="${STUBSTATE:-/tmp}"
case "$*" in
  *short*cards*) echo "99 bluez_card.11_22_33_44_55_66" ;;
  *list*cards*) printf 'Card #99\n\tName: bluez_card.11_22_33_44_55_66\n\tActive Profile: a2dp-sink-sbc\n' ;;
  *set-card-profile*) echo "profile $2 -> $3" >> "$S/calls" ;;
  *short*sinks*) echo "77 bluez_output.11_22_33_44_55_66.1" ;;
  *short*sink-inputs*) : ;;
  *info*) echo "Default Sink: bluez_output.11_22_33_44_55_66.1" ;;
  *set-default-sink*|*suspend-sink*|*move-sink-input*) : ;;
esac
exit 0
EOF
chmod +x /tmp/maidbt-q/stubs/*
# silence cross-boundary side effects: no real phone pings, no real popups.
printf '#!/usr/bin/env bash\nexit 1\n' > /tmp/maidbt-q/stubs/kdeconnect-cli
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-q/stubs/notify-send
chmod +x /tmp/maidbt-q/stubs/*
printf 'BUDS_MAC="11:22:33:44:55:66"\nFALLBACK_SINK="test-sink"\nQUALITY_LOCK=1\n' > /tmp/maidbt-q/.config/bluetooth-buds.conf
STUBSTATE=/tmp/maidbt-q/state PATH="/tmp/maidbt-q/stubs:$PATH" XDG_RUNTIME_DIR=/tmp/maidbt-q \
  HOME=/tmp/maidbt-q timeout 6 bash "$PKGDIR/bin/buds-fallback.sh" > /tmp/maidbt-q/daemon.log 2>&1 || true
grep -q "quality lock -> A2DP/LDAC (was a2dp-sink-sbc)" /tmp/maidbt-q/daemon.log || fail "quality lock did not fire"
grep -q "profile bluez_card.11_22_33_44_55_66 -> a2dp-sink" /tmp/maidbt-q/state/calls || fail "A2DP profile not set"
ok "quality lock pins A2DP"
rm -rf /tmp/maidbt-q

echo "== hsp rescue needs free mic =="
rm -rf /tmp/maidbt-h; mkdir -p /tmp/maidbt-h/stubs /tmp/maidbt-h/.config /tmp/maidbt-h/state
cat > /tmp/maidbt-h/stubs/bluetoothctl <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *show*) printf 'Controller STUB\n\tPowered: yes\n' ;;
  *11:22:33:44:55:66*) printf 'Device 11:22:33:44:55:66 Test Buds\n\tConnected: yes\n' ;;
  *) exit 1 ;;
esac
exit 0
EOF
cat > /tmp/maidbt-h/stubs/pactl <<'EOF'
#!/usr/bin/env bash
S="${STUBSTATE:-/tmp}"
case "$*" in
  *short*cards*) echo "99 bluez_card.11_22_33_44_55_66" ;;
  *list*cards*) printf 'Card #99\n\tName: bluez_card.11_22_33_44_55_66\n\tActive Profile: headset-head-unit\n' ;;
  *set-card-profile*) echo "profile $2 -> $3" >> "$S/calls" ;;
  *short*sinks*) echo "77 bluez_output.11_22_33_44_55_66.1" ;;
  *short*sink-inputs*) : ;;
  *short*sources*) echo "3 bluez_input.11_22_33_44_55_66.0" ;;
  *source-outputs*)
    if [ "${MIC_BUSY:-0}" = "1" ]; then
      printf 'Source Output #7\n\tSource: 3\n\tProperties:\n\tapplication.name = "TestCall"\n'
    fi
    ;;
  *info*) echo "Default Sink: bluez_output.11_22_33_44_55_66.1" ;;
  *set-default-sink*|*suspend-sink*|*move-sink-input*) : ;;
esac
exit 0
EOF
chmod +x /tmp/maidbt-h/stubs/*
# silence cross-boundary side effects: no real phone pings, no real popups.
printf '#!/usr/bin/env bash\nexit 1\n' > /tmp/maidbt-h/stubs/kdeconnect-cli
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-h/stubs/notify-send
chmod +x /tmp/maidbt-h/stubs/*
printf 'BUDS_MAC="11:22:33:44:55:66"\nFALLBACK_SINK="test-sink"\nQUALITY_LOCK=1\n' > /tmp/maidbt-h/.config/bluetooth-buds.conf
# free mic: stuck HSP gets rescued to LDAC
MIC_BUSY=0 STUBSTATE=/tmp/maidbt-h/state PATH="/tmp/maidbt-h/stubs:$PATH" XDG_RUNTIME_DIR=/tmp/maidbt-h \
  HOME=/tmp/maidbt-h timeout 6 bash "$PKGDIR/bin/buds-fallback.sh" > /tmp/maidbt-h/daemon.log 2>&1 || true
grep -q "rescued HSP -> LDAC (mic free)" /tmp/maidbt-h/daemon.log || fail "hsp rescue did not fire"
grep -q "profile bluez_card.11_22_33_44_55_66 -> a2dp-sink" /tmp/maidbt-h/state/calls || fail "rescue did not set LDAC"
# busy mic: a real call means hands off, no rescue, no profile write
rm -f /tmp/maidbt-h/state/calls /tmp/maidbt-h/daemon.log
MIC_BUSY=1 STUBSTATE=/tmp/maidbt-h/state PATH="/tmp/maidbt-h/stubs:$PATH" XDG_RUNTIME_DIR=/tmp/maidbt-h \
  HOME=/tmp/maidbt-h timeout 6 bash "$PKGDIR/bin/buds-fallback.sh" > /tmp/maidbt-h/daemon.log 2>&1 || true
grep -q "rescued HSP" /tmp/maidbt-h/daemon.log && fail "rescued during a call!"
[ -s /tmp/maidbt-h/state/calls ] && fail "profile written during a call!"
ok "hsp rescue needs free mic"
rm -rf /tmp/maidbt-h

echo "== multipoint release parks all day =="
rm -rf /tmp/maidbt-m; mkdir -p /tmp/maidbt-m/stubs /tmp/maidbt-m/.config
cat > /tmp/maidbt-m/stubs/bluetoothctl <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *show*) printf 'Controller STUB\n\tPowered: yes\n' ;;
  *11:22:33:44:55:66*) printf 'Device 11:22:33:44:55:66 Test Buds\n\tConnected: yes\n' ;;
  *) exit 1 ;;
esac
exit 0
EOF
cat > /tmp/maidbt-m/stubs/pactl <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *info*) echo "Default Sink: testsink" ;;
  *short*sinks*) echo "77 bluez_output.11_22_33_44_55_66.1" ;;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-m/stubs/systemctl
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-m/stubs/notify-send
printf '#!/usr/bin/env bash\nexit 1\n' > /tmp/maidbt-m/stubs/kdeconnect-cli
chmod +x /tmp/maidbt-m/stubs/*
printf 'BUDS_MAC="11:22:33:44:55:66"\nFALLBACK_SINK="test-sink"\nMULTIPOINT=1\n' > /tmp/maidbt-m/.config/bluetooth-buds.conf
PATH="/tmp/maidbt-m/stubs:$PATH" XDG_RUNTIME_DIR=/tmp/maidbt-m HOME=/tmp/maidbt-m \
  bash "$PKGDIR/bin/bluetooth-toggle.sh" release >/dev/null 2>&1
[ "$(awk '{print $2}' /tmp/maidbt-m/bt-hands-off 2>/dev/null)" = "28800" ] || fail "multipoint release did not park 8h"
printf 'BUDS_MAC="11:22:33:44:55:66"\nFALLBACK_SINK="test-sink"\n' > /tmp/maidbt-m/.config/bluetooth-buds.conf
rm -f /tmp/maidbt-m/bt-hands-off
PATH="/tmp/maidbt-m/stubs:$PATH" XDG_RUNTIME_DIR=/tmp/maidbt-m HOME=/tmp/maidbt-m \
  bash "$PKGDIR/bin/bluetooth-toggle.sh" release >/dev/null 2>&1
[ "$(awk '{print NF}' /tmp/maidbt-m/bt-hands-off 2>/dev/null)" = "1" ] || fail "single-link release lost its short window"
ok "multipoint release parks all day"
rm -rf /tmp/maidbt-m

echo "== intent server auth =="
rm -rf /tmp/maidbt-i; mkdir -p /tmp/maidbt-i/.config
"$PYTHON3" -c "import secrets; print(secrets.token_urlsafe(24))" > /tmp/maidbt-i/.config/bt-intent.token
chmod 600 /tmp/maidbt-i/.config/bt-intent.token
HOME=/tmp/maidbt-i MAID_INTENT_PORT=8891 "$PYTHON3" "$PKGDIR/bin/bt-intent-server.py" > /tmp/maidbt-i/srv.log 2>&1 &
SRV=$!
sleep 2
TOK=$(cat /tmp/maidbt-i/.config/bt-intent.token)
[ "$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:8891/health?token=wrong")" = "403" ] || fail "bad token not rejected"
[ "$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:8891/health?token=$TOK")" = "403" ] || fail "query token accepted without opt-in"
[ "$(curl -s -H "X-Token: $TOK" "http://127.0.0.1:8891/health")" = "ok" ] || fail "good header token rejected"
[ "$(curl -s -o /dev/null -w "%{http_code}" -H "X-Token: $TOK" "http://127.0.0.1:8891/nope")" = "404" ] || fail "unknown path not 404"
kill "$SRV" 2>/dev/null || true
wait "$SRV" 2>/dev/null || true
grep -q "$TOK" /tmp/maidbt-i/srv.log && fail "token leaked into logs"
# legacy query auth still works when explicitly enabled
HOME=/tmp/maidbt-i MAID_INTENT_PORT=8892 MAID_INTENT_ALLOW_QUERY_TOKEN=1 "$PYTHON3" "$PKGDIR/bin/bt-intent-server.py" > /tmp/maidbt-i/srv2.log 2>&1 &
SRV=$!
sleep 2
[ "$(curl -s "http://127.0.0.1:8892/health?token=$TOK")" = "ok" ] || fail "opted-in query token rejected"
kill "$SRV" 2>/dev/null || true
wait "$SRV" 2>/dev/null || true
ok "intent server auth"
rm -rf /tmp/maidbt-i

echo "== model db auto-recognize =="
# stored names can be placeholders ("My Earbuds") while the buds announce
# their real model over Bluetooth. cmd_model must fall back to the live
# BlueZ alias for the same MAC so the Equalizer page lights up without a
# name hunt. stub bluetoothctl answers one MAC and stays silent on another.
rm -rf /tmp/maidbt-m && mkdir -p /tmp/maidbt-m/stubs /tmp/maidbt-m/.config/maid-watcher
cat > /tmp/maidbt-m/stubs/bluetoothctl <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    11:22:33:44:55:66)
      echo "Device 11:22:33:44:55:66 (public)"
      echo "	Alias: soundcore Liberty 5"
      echo "	Connected: no"
      exit 0 ;;
  esac
done
echo "Device 11:22:33:44:55:66 (public)"; exit 1
EOF
chmod +x /tmp/maidbt-m/stubs/bluetoothctl
cat > /tmp/maidbt-m/.config/maid-watcher/config.json <<'EOF'
{"devices": [
  {"mac": "11:22:33:44:55:66", "name": "My Earbuds", "short": "Buds 1",
   "priority": 1},
  {"mac": "22:33:44:55:66:77", "name": "Unknown Buds", "short": "Buds 2",
   "priority": 2}
]}
EOF
PATH="/tmp/maidbt-m/stubs:$PATH" HOME=/tmp/maidbt-m ${PYTHON3:-python3} - "$PKGDIR/watcher" <<'PYEOF5' || fail "model autorecognize failed"
import io, os, sys
from unittest.mock import MagicMock
sys.path.insert(0, sys.argv[1])
for m in ["dbus", "dbus.mainloop", "dbus.mainloop.glib", "gi", "gi.repository"]:
    sys.modules[m] = MagicMock()
g = {"__name__": "model-test", "__file__": os.path.join(sys.argv[1], "maid-watcher")}
code = open(os.path.join(sys.argv[1], "maid-watcher")).read()
exec(compile(code, "maid-watcher", "exec"), g)

buf, old = io.StringIO(), sys.stdout
sys.stdout = buf
try:
    g["cmd_model"]("My Earbuds")       # placeholder for the real buds
    g["cmd_model"]("Buds 1")           # short alias reaches the same MAC
    g["cmd_model"]("Unknown Buds")     # no BlueZ alias: no invention
finally:
    sys.stdout = old
out = buf.getvalue().splitlines()
assert len(out) == 3, out
assert "-> soundcore Liberty 5" in out[0], out[0]
assert "device-control" in out[0], out[0]
assert "-> soundcore Liberty 5" in out[1], out[1]
assert "not in the model database" in out[2], out[2]
print("model autorecognize passed")
PYEOF5
ok "model db auto-recognize"
rm -rf /tmp/maidbt-m

echo "== volume resume remembers and returns =="
# a fresh A2DP path starts at the adapter default and buds come back too
# quiet. the toggle must remember the buds' level on the way out and
# hand it back on the way in - but never guess on a first ever pairing.
rm -rf /tmp/maidbt-v; mkdir -p /tmp/maidbt-v/stubs /tmp/maidbt-v/.config /tmp/maidbt-v/state
cat > /tmp/maidbt-v/stubs/bluetoothctl <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *show*) printf 'Controller STUB\n\tPowered: yes\n' ;;
  *connect*) echo "Connection successful" ;;
  *disconnect*) echo "Successfully disconnected" ;;
  *info*) printf 'Device 11:22:33:44:55:66 (public)\n\tAlias: soundcore Liberty 5\n\tConnected: yes\n' ;;
  *) exit 1 ;;
esac
exit 0
EOF
cat > /tmp/maidbt-v/stubs/pactl <<'EOF'
#!/usr/bin/env bash
S="${STUBSTATE:-/tmp/maidbt-v/state}"
case "$*" in
  *short*sinks*) cat "$S/sinks" 2>/dev/null ;;
  *short*sink-inputs*) echo "11 testsink 10 PipeWire" ;;
  *short*cards*) : ;;
  *list*cards*) : ;;
  *list*sinks*) : ;;
  *get-sink-volume*) printf 'Volume: front-left: 23760 / 36%% / -8.69 dB\n\tfront-right: 23760 / 36%% / -8.69 dB\n' ;;
  *set-sink-volume*) printf '%s\n' "$*" >> "$S/calls" ;;
  *set-default-sink*) echo "set-default $2" >> "$S/calls"; echo "bluez_output.11_22_33_44_55_66.1" > "$S/default" ;;
  *suspend-sink*) : ;;
  *move-sink-input*) : ;;
  *info*) echo "Default Sink: $(cat "$S/default" 2>/dev/null)" ;;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\necho "0: hci0: Bluetooth"; echo "Soft blocked: no"; echo "Hard blocked: no"\n' > /tmp/maidbt-v/stubs/rfkill
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-v/stubs/notify-send
printf '#!/usr/bin/env bash\nexit 1\n' > /tmp/maidbt-v/stubs/kdeconnect-cli
chmod +x /tmp/maidbt-v/stubs/*
printf 'BUDS_MAC="11:22:33:44:55:66"\nFALLBACK_SINK="testsink-fallback"\n' > /tmp/maidbt-v/.config/bluetooth-buds.conf
printf 'agent-Bluetooth\n' > /tmp/maidbt-v/agent
# fresh pairing never gets a guessed volume applied
printf '33 bluez_output.11_22_33_44_55_66.1\n50 testsink-fallback\n' > /tmp/maidbt-v/state/sinks
rm -rf /tmp/maidbt-v/statedata; mkdir -p /tmp/maidbt-v/statedata
XDG_RUNTIME_DIR=/tmp/maidbt-v STUBSTATE=/tmp/maidbt-v/state HOME=/tmp/maidbt-v \
XDG_STATE_HOME=/tmp/maidbt-v/statedata PATH="/tmp/maidbt-v/stubs:$PATH" \
timeout 60 bash "$PKGDIR/bin/bluetooth-toggle.sh" on > /tmp/maidbt-v/one.log 2>&1
! grep -q "set-sink-volume" /tmp/maidbt-v/state/calls 2>/dev/null || fail "fresh pairing got a guessed volume"
# the level leaves with the buds: release remembers what was on them
XDG_RUNTIME_DIR=/tmp/maidbt-v STUBSTATE=/tmp/maidbt-v/state HOME=/tmp/maidbt-v \
XDG_STATE_HOME=/tmp/maidbt-v/statedata PATH="/tmp/maidbt-v/stubs:$PATH" \
timeout 60 bash "$PKGDIR/bin/bluetooth-toggle.sh" release > /tmp/maidbt-v/rel.log 2>&1
[ "$(tail -n 1 /tmp/maidbt-v/statedata/maid-bt/earbuds-volume 2>/dev/null)" = "36" ] \
  || fail "release did not remember the buds volume: $(cat /tmp/maidbt-v/statedata/maid-bt/earbuds-volume 2>/dev/null)"
# ...and the next connect returns to that remembered state, not to 100
: > /tmp/maidbt-v/state/calls
XDG_RUNTIME_DIR=/tmp/maidbt-v STUBSTATE=/tmp/maidbt-v/state HOME=/tmp/maidbt-v \
XDG_STATE_HOME=/tmp/maidbt-v/statedata PATH="/tmp/maidbt-v/stubs:$PATH" \
timeout 60 bash "$PKGDIR/bin/bluetooth-toggle.sh" on > /tmp/maidbt-v/two.log 2>&1
grep -q "set-sink-volume bluez_output.11_22_33_44_55_66.1 36%" /tmp/maidbt-v/state/calls \
  || fail "connect did not return to the last volume state"
rm -rf /tmp/maidbt-v
ok "volume resume remembers and returns"

echo "== controllers never count as headsets =="
# DualSense-class (CoD major device class "Peripheral") gear can expose
# speaker caps - the any-headset grab must leave it alone entirely.
rm -rf /tmp/maidbt-c2; mkdir -p /tmp/maidbt-c2/stubs /tmp/maidbt-c2/.config /tmp/maidbt-c2/state
cat > /tmp/maidbt-c2/stubs/bluetoothctl <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *show*) printf 'Controller STUB\n\tPowered: yes\n' ;;
  *info*11:22:33:44:55:66*) printf 'Device 11:22:33:44:55:66 (public)\n\tAlias: soundcore Liberty 5\n\tConnected: yes\n' ;;
  *info*44:55:66:77:88:99*) printf 'Device 44:55:66:77:88:99 (public)\n\tAlias: Sony Wireless\n\tClass: 0x00002508 (9480)\n\tUUID: Audio Sink (0000110b-0000-1000-8000-00805f9b34fb)\n\tConnected: no\n' ;;
  *connect*) echo "Connection successful" ;;
  *) exit 1 ;;
esac
exit 0
EOF
cat > /tmp/maidbt-c2/stubs/pactl <<'EOF'
#!/usr/bin/env bash
S="${STUBSTATE:-/tmp/maidbt-c2/state}"
case "$*" in
  *short*sinks*) cat "$S/sinks" 2>/dev/null ;;
  *short*sink-inputs*) echo "11 testsink 10 PipeWire" ;;
  *info*) echo "Default Sink: $(cat "$S/default" 2>/dev/null)" ;;
  *set-default-sink*) echo "set-default $2" >> "$S/calls"; echo "$2" > "$S/default" ;;
  *suspend-sink*) : ;;
  *move-sink-input*) echo "move $2 -> $3" >> "$S/calls" ;;
  *list*cards*) : ;;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > /tmp/maidbt-c2/stubs/notify-send
printf '#!/usr/bin/env bash\nexit 1\n' > /tmp/maidbt-c2/stubs/kdeconnect-cli
chmod +x /tmp/maidbt-c2/stubs/*
printf 'BUDS_MAC="11:22:33:44:55:66"\nFALLBACK_SINK="testsink-fallback"\n' > /tmp/maidbt-c2/.config/bluetooth-buds.conf
printf '11 testsink\n50 testsink-fallback\n' > /tmp/maidbt-c2/state/sinks
echo "testsink" > /tmp/maidbt-c2/state/default
export STUBSTATE=/tmp/maidbt-c2/state
export PATH="/tmp/maidbt-c2/stubs:$PATH" XDG_RUNTIME_DIR=/tmp/maidbt-c2
HOME=/tmp/maidbt-c2 timeout 30 bash "$PKGDIR/bin/buds-fallback.sh" > /tmp/maidbt-c2/daemon.log 2>&1 &
DPID=$!
sleep 3
# the controller's sink shows up mid-run, exactly like the generic
# headset test above: if the guard is gone, this grab must fail the suite
printf '44 bluez_output.44_55_66_77_88_99.1\n' >> /tmp/maidbt-c2/state/sinks
sleep 5
[ -f /tmp/maidbt-c2/state/calls ] && fail "audio was moved onto a controller"
grep -q "is a controller - audio stays put" /tmp/maidbt-c2/daemon.log \
  || fail "controller not recognized as one"
kill -9 "$DPID" 2>/dev/null || true
wait "$DPID" 2>/dev/null || true
rm -rf /tmp/maidbt-c2
ok "controllers never count as headsets"

echo "== radio recovery + settings helper =="
rm -rf /tmp/maidbt-c; mkdir -p /tmp/maidbt-c/.config
printf '%s\n' '# keep this comment' \
  'BUDS_MAC="AA:BB:CC:DD:EE:FF"' 'FALLBACK_SINK=""' \
  'APP_CYCLE=1' 'QUALITY_LOCK=0' 'MULTIPOINT=0' \
  > /tmp/maidbt-c/.config/bluetooth-buds.conf
"$PYTHON3" - "$PKGDIR/bin/maid-bt-config" <<'PYEOF' || fail "settings helper failed"
import json, os, stat, subprocess, sys, urllib.parse
tool = sys.argv[1]
home = "/tmp/maidbt-c"
env = dict(os.environ, HOME=home)
def run(*args):
    return subprocess.run([tool, *args], env=env, text=True, capture_output=True)
r = run("get")
assert r.returncode == 0, r.stderr
base = json.loads(r.stdout)
assert base["app_cycle"] is True and base["mac"] == "AA:BB:CC:DD:EE:FF"
payload = {
    "mac": "11:22:33:44:55:66", "name": "Test Buds", "short": "Buds",
    "fallback_sink": "alsa_output.test", "app_cycle": False,
    "quality_lock": True, "multipoint": False,
    "battery_warn_percent": 30, "battery_critical_percent": 10,
}
r = run("apply", urllib.parse.quote(json.dumps(payload)))
assert r.returncode == 0, (r.stdout, r.stderr)
conf = open(home + "/.config/bluetooth-buds.conf").read()
assert "# keep this comment" in conf
assert "APP_CYCLE=0" in conf and "QUALITY_LOCK=1" in conf and "MULTIPOINT=0" in conf
current = json.loads(run("get").stdout)
assert current["mac"] == payload["mac"] and current["battery_warn_percent"] == 30
assert current["app_cycle"] is False and current["quality_lock"] is True
assert stat.S_IMODE(os.stat(home + "/.config/bluetooth-buds.conf").st_mode) == 0o600
before = conf
r = run("apply", urllib.parse.quote(json.dumps({"mac": "not-a-mac"})))
assert r.returncode != 0
assert open(home + "/.config/bluetooth-buds.conf").read() == before, "bad MAC still wrote"
r = run("apply", urllib.parse.quote(json.dumps({"battery_warn_percent": 10,
                                                  "battery_critical_percent": 20})))
assert r.returncode != 0
r = run("apply", urllib.parse.quote(json.dumps({"no_such_key": 1})))
assert r.returncode != 0
print("settings helper passed")
PYEOF
ok "settings helper"
rm -rf /tmp/maidbt-c

echo "== third-party contract =="

# on|off|release from its settings. those names are the promise other
# apps build on: dispatch must answer all three, the usage line must
# keep them, and the pairing must stay documented.
grep -q 'on) do_on' "$PKGDIR/bin/bluetooth-toggle.sh" || fail "on action missing"
grep -q 'off) do_off' "$PKGDIR/bin/bluetooth-toggle.sh" || fail "off action missing"
grep -q 'release) do_release' "$PKGDIR/bin/bluetooth-toggle.sh" || fail "release action missing"
grep -q 'porcelain)' "$PKGDIR/bin/bluetooth-toggle.sh" || fail "porcelain readout missing"
grep -q 'on|off|release' "$PKGDIR/bin/bluetooth-toggle.sh" || fail "usage line drops contract actions"

# radio recovery: another app can leave the radio soft-blocked, and an
# unprivileged unblock can never undo that - the pkexec fallback is the
# reason a panel tap actually turns Bluetooth back on (plasma 6.8 panel
# tap-through). the watcher's sticky-off must never fail silently.
grep -q "pkexec" "$PKGDIR/bin/bluetooth-toggle.sh" || fail "rfkill has no pkexec recovery"
grep -q "rfkill block not permitted" "$PKGDIR/bin/buds-fallback.sh" || fail "sticky-off hides rfkill failures"
ok "third-party contract"

echo "== TUI =="
# the TUI is a screen app: it must stay parseable, refuse to draw
# without a terminal, keep the uninstaller (users expect real removal,
# not just "stop services"), and hand every menu action to the engine.
[ -x "$PKGDIR/bin/tui-install.sh" ] || fail "tui-install.sh not executable"
out="$(printf 'q\n' | MAID_FAST=1 bash "$PKGDIR/bin/tui-install.sh" 2>&1)"
rc=$?
[ "$rc" = "2" ] || fail "tui without a tty should exit 2, got $rc"
case "$out" in
  *"tui needs a terminal"*) : ;;
  *) fail "no-tty refusal message missing" ;;
esac
# same door from the engine side: install.sh --tui must hand over
out="$(printf 'q\n' | bash "$PKGDIR/install.sh" --tui 2>&1)"
rc=$?
[ "$rc" = "2" ] || fail "install.sh --tui should refuse without tty, got $rc"
grep -q "do_uninstall" "$PKGDIR/bin/tui-install.sh" || fail "TUI uninstaller missing"
grep -q -- "--uninstall" "$PKGDIR/bin/tui-install.sh" || fail "TUI uninstall not wired to the engine"
grep -q -- "--purge" "$PKGDIR/bin/tui-install.sh" || fail "TUI uninstall cannot purge"
grep -q "detect_terminal" "$PKGDIR/bin/tui-install.sh" || fail "terminal detection missing"
grep -q "n64_boot" "$PKGDIR/bin/tui-install.sh" || fail "MAIDWARE boot intro missing"
case "$(sed -n '/^main() {/,/^}/p' "$PKGDIR/bin/tui-install.sh")" in
  *"n64_boot"*) ok "boot intro runs before the menu" ;;
  *) fail "n64_boot not called in main()" ;;
esac
# pty smoke: the menu must actually render end to end. a set -u
# "$1" crash inside rule()/head() used to kill the shell the moment
# the menu drew - suite greps cannot see that, a pty run can.
if command -v script >/dev/null 2>&1; then
  CAP="$(mktemp /tmp/maidbt-tui.XXXXXX)"
  timeout 15 script -qec "bash '$PKGDIR/bin/tui-install.sh'" "$CAP" </dev/null >/dev/null 2>&1
  grep -q 'M  A  I  D  W  A  R  E' "$CAP" || fail "boot intro never settled on screen"
  grep -q "MAID BT" "$CAP" && grep -q "uninstall" "$CAP" || fail "main menu never rendered"
  grep -q "cancel" "$CAP" || fail "menu does not offer cancel"
  rm -f "$CAP"
fi
ok "tui"

echo "== cleanup =="
rm -rf /tmp/maidbt-t
ok "cleanup"
echo "ALL $PASS PASSED"
