"""QCY H3 Pro BLE RCSP control (minimal).

Targets the BLE control peripheral (QCY H3 Pro) over
BlueZ D-Bus GATT. Protocol: JieLi RCSP (service A002, write 0001, notify 0002).
"""

from __future__ import annotations

import json
import os
import time
from typing import List, Optional

try:
    from gi.repository import Gio, GLib
except ImportError:  # pure protocol/state helpers stay importable without GLib
    Gio = None
    GLib = None

BLUEZ = "org.bluez"
OM_IFACE = "org.freedesktop.DBus.ObjectManager"
DEV_IFACE = "org.bluez.Device1"
GATT_SVC_IFACE = "org.bluez.GattService1"
GATT_CHR_IFACE = "org.bluez.GattCharacteristic1"

SERVICE = "0000a002-0000-1000-8000-00805f9b34fb"
WRITE = "00000001-0000-1000-8000-00805f9b34fb"
NOTIFY = "00000002-0000-1000-8000-00805f9b34fb"


def _u16le(v: int) -> List[int]:
    v = int(v) & 0xFFFF
    return [v & 0xFF, (v >> 8) & 0xFF]


def _s16le(v: int) -> List[int]:
    if v < 0:
        v = (1 << 16) + v
    return _u16le(v)


def rcsp_frame(opcode: int, sn: int, payload: bytes = b"") -> bytes:
    params = bytes([sn & 0xFF]) + payload
    flags = 0xC0
    return bytes([0xFE, 0xDC, 0xBA, flags, opcode & 0xFF, (len(params) >> 8) & 0xFF, len(params) & 0xFF]) + params + bytes([0xEF])


def rcsp_custom(item: int, value: bytes, sn: int) -> bytes:
    payload = bytes([item & 0xFF, len(value) & 0xFF]) + value
    return rcsp_frame(0xFF, sn, payload)


def anc_frame(mode: str, sn: int) -> bytes:
    modes = {
        "off": (0x02, 0x00, 0x00),
        "normal": (0x02, 0x00, 0x00),
        "anc": (0x01, 0x05, 0x00),
        "adaptive": (0x01, 0x05, 0x00),
        "indoor": (0x01, 0x03, 0x02),
        "commuting": (0x01, 0x02, 0x02),
        "noisy": (0x01, 0x01, 0x02),
        "anti-wind": (0x01, 0x04, 0x00),
        "transparency": (0x03, 0x01, 0x04),
    }
    value = bytes(modes.get(mode.lower(), (0x02, 0x00, 0x00)))
    return rcsp_custom(0x17, value, sn)


def eq_frame(gains_db: List[int], sn: int) -> bytes:
    freqs = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    qs = [40, 120, 150, 150, 120, 80, 120, 120, 120, 120]
    gains = [max(-8, min(8, int(g))) for g in gains_db][:10]
    while len(gains) < 10:
        gains.append(0)
    master = (-max([g for g in gains if g > 0] or [0])) * 100
    out = [0xFF] + _s16le(master)
    for i in range(10):
        out += _u16le(freqs[i]) + _s16le(gains[i] * 100) + _u16le(qs[i]) + [0]
    return rcsp_custom(0x22, bytes(out), sn)


PRESETS = {
    "default": [0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    "bass": [6, 4, 2, 0, 0, 0, 0, 0, 0, 0],
    "pop": [2, 4, 5, 2, -1, -1, 1, 2, 3, 2],
    "rock": [5, 3, 1, -1, -2, 0, 2, 4, 5, 4],
    "soft": [2, 1, 0, -1, -1, 0, 1, 2, 2, 1],
    "classic": [3, 2, 0, -1, -1, 0, 2, 3, 4, 3],
}

ANC_MODES = ("off", "adaptive", "indoor", "commuting", "noisy",
             "anti-wind", "transparency")
ANC_ALIASES = {
    "off": "off", "normal": "off",
    "anc": "adaptive", "adaptive": "adaptive",
    "indoor": "indoor", "commuting": "commuting", "noisy": "noisy",
    "anti-wind": "anti-wind", "antiwind": "anti-wind",
    "transparency": "transparency",
}

DEFAULT_STATE = {
    "anc_mode": "adaptive",
    "eq_preset": "default",
    "eq": [0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    "gaming_mode": False,
    "ldac": True,
    "multipoint": False,
    "balance": 50,
    "auto_off_minutes": 0,
    "disconnect_power_off": False,
}


def normalize_anc(mode: str) -> str:
    key = str(mode or "").strip().lower()
    if key not in ANC_ALIASES:
        raise ValueError("anc mode must be one of: " + ", ".join(ANC_MODES))
    return ANC_ALIASES[key]


def _state_path() -> str:
    base = os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state")
    return os.path.join(base, "maid-bt", "qcy-state.json")


def _clean_eq(values) -> List[int]:
    out = []
    try:
        for v in list(values)[:10]:
            out.append(max(-8, min(8, int(v))))
    except (TypeError, ValueError):
        pass
    while len(out) < 10:
        out.append(0)
    return out


def load_state() -> dict:
    st = dict(DEFAULT_STATE)
    st["eq"] = list(DEFAULT_STATE["eq"])
    try:
        with open(_state_path()) as f:
            raw = json.load(f)
    except (OSError, ValueError, TypeError):
        return st
    if not isinstance(raw, dict):
        return st
    anc = raw.get("anc_mode")
    if anc in ANC_MODES:
        st["anc_mode"] = anc
    preset = raw.get("eq_preset")
    if isinstance(preset, str) and (preset in PRESETS or preset == "custom"):
        st["eq_preset"] = preset
    if "eq" in raw:
        st["eq"] = _clean_eq(raw.get("eq"))
    for key in ("gaming_mode", "ldac", "multipoint",
                "disconnect_power_off"):
        if key in raw:
            st[key] = bool(raw[key])
    if "balance" in raw:
        try:
            st["balance"] = max(0, min(100, int(raw["balance"])))
        except (TypeError, ValueError):
            pass
    if "auto_off_minutes" in raw:
        try:
            st["auto_off_minutes"] = max(0, int(raw["auto_off_minutes"]))
        except (TypeError, ValueError):
            pass
    return st


def save_state(state: dict) -> None:
    path = _state_path()
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(state, f, indent=1, sort_keys=True)
            f.write("\n")
        try:
            os.chmod(tmp, 0o600)
        except OSError:
            pass
        os.replace(tmp, path)
    except OSError:
        pass


class Device:
    def __init__(self, name: str = "QCY H3 Pro"):
        if Gio is None:
            raise RuntimeError("PyGObject (gi) is required for QCY BLE control")
        self.name = name
        self.bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
        self.sn = 0
        self.device_path = None
        self.write_path = None
        self.notify_path = None
        self.state = load_state()

    def __enter__(self):
        self.open()
        return self

    def __exit__(self, exc_type, exc, tb):
        self.close()
        return False

    def _objects(self):
        return self.bus.call_sync(BLUEZ, "/", OM_IFACE, "GetManagedObjects", None, None, Gio.DBusCallFlags.NONE, -1, None).unpack()[0]

    def _pick_device(self, objects):
        candidates = []
        for path, ifaces in objects.items():
            dev = ifaces.get(DEV_IFACE)
            if not dev:
                continue
            name = str(dev.get("Name", dev.get("Alias", "")))
            alias = str(dev.get("Alias", ""))
            lname = (name or alias or "").lower()
            if self.name.lower() not in lname and "qcy h3 pro" not in lname:
                continue
            uuids = [str(u).lower() for u in (dev.get("UUIDs") or [])]
            has_rcsp = SERVICE.lower() in uuids
            is_le_app = "app" in lname
            score = (2 if has_rcsp else 0) + (1 if is_le_app else 0)
            # prefer LE control endpoint (has APP or has RCSP uuid) over classic audio device
            candidates.append((score, path, name or alias))
        if not candidates:
            return None
        candidates.sort(reverse=True)
        return candidates[0]

    def open(self):
        objects = self._objects()
        pick = self._pick_device(objects)
        # The classic A2DP/HFP device has the same name but no BLE RCSP
        # service. Only a pick with score >= 1 is a usable control endpoint;
        # otherwise scan LE briefly to bring up the QCY H3 Pro BLE device.
        if not pick or pick[0] < 1:
            try:
                adapter = Gio.DBusProxy.new_sync(self.bus, Gio.DBusProxyFlags.NONE, None, BLUEZ, "/org/bluez/hci0", "org.bluez.Adapter1", None)
                filt = GLib.Variant("(a{sv})", ({"Transport": GLib.Variant("s", "le")},))
                adapter.call_sync("SetDiscoveryFilter", filt, Gio.DBusCallFlags.NONE, -1, None)
                adapter.call_sync("StartDiscovery", None, Gio.DBusCallFlags.NONE, -1, None)
                for _ in range(20):
                    time.sleep(0.5)
                    objects = self._objects()
                    pick = self._pick_device(objects)
                    if pick and pick[0] >= 1:
                        break
            except Exception:
                pass
            finally:
                try:
                    adapter.call_sync("StopDiscovery", None, Gio.DBusCallFlags.NONE, -1, None)
                except Exception:
                    pass
        if not pick or pick[0] < 1:
            raise RuntimeError(f"QCY H3 Pro BLE control endpoint not found (turn the headset on and keep it near)")
        _score, dev_path, found_name = pick
        self.name = found_name
        self.device_path = dev_path
        # ensure connected
        dev_props = objects[dev_path][DEV_IFACE]
        if not bool(dev_props.get("Connected", False)):
            self.bus.call_sync(BLUEZ, dev_path, DEV_IFACE, "Connect", None, None, Gio.DBusCallFlags.NONE, 30000, None)
            time.sleep(1)
            objects = self._objects()
        # find chars
        for path, ifaces in objects.items():
            if not path.startswith(dev_path + "/"):
                continue
            svc = ifaces.get(GATT_SVC_IFACE)
            if svc and str(svc.get("UUID", "")).lower() == SERVICE:
                # scan chars under this service
                for cpath, cifaces in objects.items():
                    if not cpath.startswith(path + "/"):
                        continue
                    chr_ = cifaces.get(GATT_CHR_IFACE)
                    if not chr_:
                        continue
                    uuid = str(chr_.get("UUID", "")).lower()
                    if uuid == WRITE:
                        self.write_path = cpath
                    elif uuid == NOTIFY:
                        self.notify_path = cpath
        if not self.write_path:
            raise RuntimeError("JieLi RCSP write characteristic not found (service A002/0001)")
        if self.notify_path:
            try:
                self.bus.call_sync(BLUEZ, self.notify_path, GATT_CHR_IFACE, "StartNotify", None, None, Gio.DBusCallFlags.NONE, -1, None)
            except Exception:
                pass

    def close(self):
        return

    def _next(self) -> int:
        v = self.sn & 0xFF
        self.sn = (self.sn + 1) & 0xFF
        return v

    def write_frame(self, frame: bytes):
        if not self.write_path:
            raise RuntimeError("not connected")
        # ay = byte array
        val = GLib.Variant("(aya{sv})", ([int(b) for b in frame], {}))
        self.bus.call_sync(BLUEZ, self.write_path, GATT_CHR_IFACE, "WriteValue", val, None, Gio.DBusCallFlags.NONE, -1, None)

    def _persist(self, **changes):
        self.state.update(changes)
        save_state(self.state)

    def set_anc(self, mode: str):
        canon = normalize_anc(mode)
        self.write_frame(anc_frame(canon, self._next()))
        self._persist(anc_mode=canon)

    def set_eq_preset(self, preset: str):
        key = str(preset).lower()
        if key not in PRESETS:
            raise ValueError("eq preset must be one of: " + ", ".join(PRESETS))
        gains = list(PRESETS[key])
        self.write_frame(eq_frame(gains, self._next()))
        self._persist(eq_preset=key, eq=gains)

    def set_eq_gains(self, gains):
        cleaned = _clean_eq(gains)
        self.write_frame(eq_frame(cleaned, self._next()))
        self._persist(eq_preset="custom", eq=cleaned)

    def set_game(self, on: bool):
        on = bool(on)
        self.write_frame(rcsp_custom(0x09, bytes([0x01 if on else 0x02]), self._next()))
        self._persist(gaming_mode=on)

    def set_ldac(self, on: bool):
        on = bool(on)
        self.write_frame(rcsp_custom(0x23, bytes([0x01 if on else 0x00]), self._next()))
        changes = {"ldac": on}
        if on:
            changes["multipoint"] = False
        self._persist(**changes)

    def set_multipoint(self, on: bool):
        on = bool(on)
        self.write_frame(rcsp_custom(0x24, bytes([0x01 if on else 0x00]), self._next()))
        changes = {"multipoint": on}
        if on:
            changes["ldac"] = False
        self._persist(**changes)

    def set_balance(self, value: int):
        v = max(0, min(100, int(value)))
        self.write_frame(rcsp_custom(0x16, bytes([v]), self._next()))
        self._persist(balance=v)

    def set_auto_off(self, minutes: int):
        minutes = int(minutes)
        canonical = 0 if minutes <= 0 else min(0xFFFE, minutes)
        m = 0xFFFF if canonical == 0 else canonical
        self.write_frame(rcsp_custom(0x14, bytes([m & 0xFF, (m >> 8) & 0xFF, 0x00, 0x00]), self._next()))
        self._persist(auto_off_minutes=canonical)

    def set_disconnect_power_off(self, on: bool):
        on = bool(on)
        self.write_frame(rcsp_custom(0x1F, bytes([0x01 if on else 0x02]), self._next()))
        self._persist(disconnect_power_off=on)

    def find_tone(self):
        self.write_frame(rcsp_custom(0x0A, bytes([0x01]), self._next()))

    def info_dict(self):
        out = {
            "protocol": "qcy",
            "name": self.name,
            "model": "QCY H3 Pro",
            "device": self.device_path,
            "write": self.write_path,
            "notify": self.notify_path,
        }
        out.update(self.state)
        return out
