"""Apple AirPods vendor control over the accessory protocol (AAP/AACP).

Independent Python implementation for the Maidware project, same license
as the rest of Maid BT (GPL-3.0-or-later), with full credit to the
LibrePods project (https://github.com/librepods-org/librepods,
GPL-3.0-or-later) for reverse-engineering and documenting the protocol.
No LibrePods code was copied or translated into this file; only wire
facts (PSM, handshake, opcodes, control ids, field layouts) and their
"AAP Definitions" notes were used as the reference.

Transport: Bluetooth Classic L2CAP, PSM 0x1001, SOCK_SEQPACKET, one
packet per send/recv. The 4-byte header 04 00 04 00 prefixes every data
packet; the initial handshake is a fixed 16-byte packet with no header.

Notifications used here:
  battery           04 00 04 00 04 00 <count> (<component> 01 <level>
                    <status> 01) * count
  control command   04 00 04 00 09 00 <id> <value:4>
  ear detection     04 00 04 00 06 00 <primary> <secondary>
  conversational    04 00 04 00 4B 00 02 00 01 <level>
  metadata          04 00 04 00 1D 00 ... null-terminated UTF-8 strings

Wire-compatible with what the Android app on Linux/Android does; the
AirPods must be paired and connected (audio stays on stock BlueZ +
PipeWire). Unrecognised packets are ignored so a firmware update cannot
break the session.
"""
import errno
import fcntl
import os
import select
import socket
import time

PSM = 0x1001
HEADER = b"\x04\x00\x04\x00"

# opcodes (post-header byte 4)
OP_BATTERY_INFO = 0x04
OP_EAR_DETECTION = 0x06
OP_CONTROL_COMMAND = 0x09
OP_CONVERSATION_AWARENESS = 0x4B
OP_REQUEST_NOTIFICATIONS = 0x0F
OP_INFORMATION = 0x1D
OP_RENAME = 0x1A
OP_STEM_PRESS = 0x19
OP_SET_FEATURE_FLAGS = 0x4D
OP_PROXIMITY_KEYS_RSP = 0x31
OP_SMART_ROUTING_RESP = 0x11
OP_UNUSED = 0x29

# control command identifiers (first payload byte after opcode's 0x00)
CMD_OWNS_CONNECTION = 0x06
CMD_LISTENING_MODE = 0x0D
CMD_CONVERSATION_DETECT = 0x28
CMD_AUTO_ANC_STRENGTH = 0x2E
CMD_ALLOW_OFF_OPTION = 0x34

NOISE_MODES = {"off": 0x01, "anc": 0x02, "transparency": 0x03, "adaptive": 0x04}
NOISE_BY_NAMES = {
    "off": "off", "anc": "anc", "noise": "anc", "noise-cancel": "anc",
    "noise-cancellation": "anc", "cancel": "anc",
    "transparency": "transparency", "transparent": "transparency",
    "adaptive": "adaptive",
}
NOISE_BY_BYTE = {v: k for k, v in NOISE_MODES.items()}

BATTERY_COMPONENTS = {0x01: "headphone", 0x02: "right", 0x04: "left",
                      0x08: "case"}
BATTERY_STATUS = {0x00: "unknown", 0x01: "charging",
                  0x02: "discharging", 0x04: "disconnected"}
EAR_STATUS = {0x00: "in-ear", 0x01: "out-of-ear", 0x02: "in-case",
              0x03: "disconnected"}
STEM_PRESS = {0x05: "single", 0x06: "double", 0x07: "triple",
              0x08: "long"}
STEM_BUD = {0x01: "left", 0x02: "right"}

INFO_FIELDS = ("name", "model_number", "manufacturer", "serial_number",
               "version1", "version2", "hardware_revision",
               "updater_identifier", "left_serial_number",
               "right_serial_number", "version3")

# fixed 16-byte handshake; not framed with HEADER
HANDSHAKE = bytes((0x00, 0x00, 0x04, 0x00, 0x01, 0x00, 0x02, 0x00,
                   0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00))

def handshake_packet():
    return HANDSHAKE


def packet(opcode, payload=b""):
    """Frame one AAP data packet (header + opcode + 0x00 + payload)."""
    return HEADER + bytes((opcode, 0x00)) + bytes(payload)


def feature_flags_packet():
    # enables conversational awareness during playback and adaptive audio
    return packet(OP_SET_FEATURE_FLAGS, bytes((0xFF, 0, 0, 0, 0, 0, 0, 0)))


def notification_request_packet():
    return packet(OP_REQUEST_NOTIFICATIONS, b"\xff\xff\xff\xff")


def info_packet():
    # harmless extra request LibrePods sends during setup
    return packet(OP_UNUSED, b"\xff" * 8)


def control_packet(identifier, value=b""):
    raw = bytes(value)[:4]
    raw += b"\x00" * (4 - len(raw))
    return packet(OP_CONTROL_COMMAND, bytes((identifier,)) + raw)


def rename_packet(name):
    raw = str(name).encode("utf-8")
    if not raw:
        raise ValueError("name cannot be empty")
    if len(raw) > 255:
        raise ValueError("name is too long (max 255 bytes)")
    return packet(OP_RENAME, bytes((0x01, len(raw), 0x00)) + raw)


def mode_key(name):
    """Normalise a CLI/UI mode name -> protocol key."""
    key = NOISE_BY_NAMES.get(str(name).strip().lower())
    if key is None:
        raise ValueError("mode must be off/anc/transparency/adaptive, got %r"
                         % (name,))
    return key


def parse_battery(data):
    if len(data) < 7:
        return None
    count = data[6]
    if len(data) < 7 + count * 5:
        return None
    entries = []
    for i in range(count):
        base = 7 + i * 5
        component = BATTERY_COMPONENTS.get(data[base])
        status = BATTERY_STATUS.get(data[base + 3], "unknown")
        if component is None:
            continue
        entries.append({
            "component": component,
            "level": int(data[base + 2]),
            "status": status,
            "charging": status == "charging",
        })
    return {"kind": "battery", "batteries": entries}


def parse_ear(data):
    if len(data) < 8:
        return None
    primary, secondary = data[6], data[7]
    return {
        "kind": "ear_detection",
        "primary": EAR_STATUS.get(primary, "unknown(%d)" % primary),
        "secondary": EAR_STATUS.get(secondary, "unknown(%d)" % secondary),
        "primary_raw": primary,
        "secondary_raw": secondary,
    }


def parse_control(data):
    if len(data) < 11:
        return None
    identifier = data[6]
    value = data[7:11].rstrip(b"\x00") or b"\x00"
    return {"kind": "control", "id": identifier, "value": value}


def parse_information(data):
    if len(data) < 10:
        return None
    # metadata's leading bytes carry length/model framing before the
    # null-terminated UTF-8 strings; LibrePods' notes show the first
    # collected chunk is a framing byte ("\x04"), dropped below.
    body = bytes(data[6:])
    index = 0
    while index < len(body) and body[index] != 0x00:
        index += 1
    chunks = []
    while index < len(body):
        while index < len(body) and body[index] == 0x00:
            index += 1
        if index >= len(body):
            break
        start = index
        while index < len(body) and body[index] != 0x00:
            index += 1
        try:
            chunks.append(body[start:index].decode("utf-8"))
        except UnicodeDecodeError:
            continue
    if chunks:
        chunks.pop(0)
    info = {"kind": "information"}
    for field, value in zip(INFO_FIELDS, chunks):
        info[field] = value
    return info


def parse_packet(data):
    """Parse one inbound AAP packet -> event dict (or None if unknown)."""
    if not isinstance(data, (bytes, bytearray)):
        return None
    data = bytes(data)
    if len(data) < 6 or data[:4] != HEADER:
        return None
    opcode = data[4]
    if opcode == OP_BATTERY_INFO:
        return parse_battery(data)
    if opcode == OP_EAR_DETECTION:
        return parse_ear(data)
    if opcode == OP_CONTROL_COMMAND:
        return parse_control(data)
    if opcode == OP_CONVERSATION_AWARENESS:
        if len(data) < 10:
            return None
        return {"kind": "conversational_awareness", "level": data[9]}
    if opcode == OP_INFORMATION:
        return parse_information(data)
    if opcode == OP_STEM_PRESS:
        if len(data) < 8:
            return None
        return {"kind": "stem_press",
                "press": STEM_PRESS.get(data[6], "unknown(%d)" % data[6]),
                "bud": STEM_BUD.get(data[7], "unknown(%d)" % data[7])}
    if opcode == OP_SMART_ROUTING_RESP:
        text = data[6:].decode("utf-8", "replace")
        if "SetOwnershipToFalse" in text:
            return {"kind": "ownership_to_false"}
        return {"kind": "smart_routing", "text": text}
    return None


def in_ear(event):
    """True when at least one pod reports in-ear."""
    return event.get("primary") == "in-ear" \
        or event.get("secondary") == "in-ear"


def _empty_state():
    return {
        "battery": {"left": None, "right": None, "case": None,
                    "headphone": None},
        "charging": {"left": False, "right": False, "case": False,
                     "headphone": False},
        "battery_status": {"left": None, "right": None, "case": None,
                           "headphone": None},
        "noise_mode": None,
        "conversation_awareness": None,
        "adaptive_noise": None,
        "allow_off": None,
        "owns_connection": None,
        "ear": None,
        "conversation_level": None,
        "information": {},
        "controls": {},
    }


def _mac_bytes_le(mac):
    return bytes(int(part, 16) for part in str(mac).split(":")[::-1])


def _human_link_error(exc):
    text = str(exc or "").lower()
    if "timed out" in text or "timeout" in text:
        return ("the AirPods did not answer (out of range, in the case, or "
                "held by another control app)")
    if "refused" in text:
        return ("the AirPods refused the control channel (audio can still "
                "work; another app may be holding it)")
    if "host is down" in text or "host down" in text:
        return "the AirPods are powered off, in the case, or out of range"
    if "network is down" in text:
        return "the Bluetooth adapter is off or not ready"
    return ""


class _RawFd:
    """Minimal socket-compatible wrapper for a ctypes-created fd."""

    def __init__(self, fd, timeout):
        self.fd = fd
        self.timeout = timeout

    def fileno(self):
        return self.fd

    def send(self, data):
        return os.write(self.fd, bytes(data))

    def recv(self, size):
        return os.read(self.fd, size)

    def close(self):
        try:
            os.close(self.fd)
        except OSError:
            pass
        self.fd = -1


def _connect_ctypes(mac, timeout):
    """L2CAP connect via libc for Pythons built without AF_BLUETOOTH."""
    import ctypes
    from ctypes import c_ubyte, c_ushort

    class SockaddrL2(ctypes.Structure):
        _fields_ = [("family", c_ushort), ("psm", c_ushort),
                    ("bdaddr", c_ubyte * 6), ("cid", c_ushort),
                    ("bdaddr_type", c_ubyte)]

    libc = ctypes.CDLL(None, use_errno=True)
    libc.socket.restype = ctypes.c_int
    libc.socket.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int]
    libc.connect.restype = ctypes.c_int
    libc.connect.argtypes = [ctypes.c_int, ctypes.c_void_p,
                             ctypes.c_uint]
    libc.close.argtypes = [ctypes.c_int]
    libc.getsockopt.restype = ctypes.c_int
    libc.getsockopt.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int,
                               ctypes.c_void_p, ctypes.c_void_p]

    af_bluetooth = 31
    btproto_l2cap = 0
    sock_seqpacket = 5
    sock_nonblock = 0x800
    sol_socket = 1
    so_error = 4

    fd = libc.socket(af_bluetooth, sock_seqpacket | sock_nonblock,
                     btproto_l2cap)
    if fd < 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))
    try:
        os.set_inheritable(fd, False)
    except OSError:
        pass
    addr = SockaddrL2()
    addr.family = af_bluetooth
    addr.psm = PSM
    for i, byte in enumerate(_mac_bytes_le(mac)):
        addr.bdaddr[i] = byte
    addr.cid = 0
    addr.bdaddr_type = 0
    if libc.connect(fd, ctypes.byref(addr), ctypes.sizeof(addr)) != 0:
        err = ctypes.get_errno()
        if err not in (errno.EINPROGRESS, errno.EAGAIN):
            libc.close(fd)
            raise OSError(err, os.strerror(err))
        ready = select.select([], [fd], [fd], timeout)
        if not ready[1] and not ready[2]:
            libc.close(fd)
            raise TimeoutError("L2CAP connect timed out")
        so = ctypes.c_int(0)
        slen = ctypes.c_uint(ctypes.sizeof(so))
        if libc.getsockopt(fd, sol_socket, so_error, ctypes.byref(so),
                           ctypes.byref(slen)) != 0 or so.value != 0:
            err = so.value or ctypes.get_errno()
            libc.close(fd)
            raise OSError(err, os.strerror(err))
    flags = fcntl.fcntl(fd, fcntl.F_GETFL)
    fcntl.fcntl(fd, fcntl.F_SETFL, flags & ~os.O_NONBLOCK)
    return _RawFd(fd, timeout)


def _connect_l2cap(mac, timeout):
    """Open a sequential-packet L2CAP channel to AAP PSM 0x1001."""
    mac = str(mac).upper()
    if not hasattr(socket, "AF_BLUETOOTH"):
        return _connect_ctypes(mac, timeout)
    sock = None
    try:
        sock = socket.socket(socket.AF_BLUETOOTH, socket.SOCK_SEQPACKET,
                             socket.BTPROTO_L2CAP)
        sock.settimeout(timeout)
        sock.connect((mac, PSM))
        sock.settimeout(None)
        return sock
    except OSError as exc:
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass
        # some non-distro Pythons (e.g. brew) expose the constants but
        # were built without L2CAP address support in socketmodule
        if "bad family" in str(exc).lower():
            return _connect_ctypes(mac, timeout)
        raise


def _control_lock_path():
    base = os.environ.get("XDG_RUNTIME_DIR") or "/tmp"
    folder = os.path.join(base, "maid-bt")
    try:
        os.makedirs(folder, mode=0o700, exist_ok=True)
    except OSError:
        folder = "/tmp"
    return os.path.join(folder, "airpods-control.lock")


def _take_control_lock(timeout):
    """Serialise short-lived CLI sessions (watcher uses its own link)."""
    fd = os.open(_control_lock_path(), os.O_CREAT | os.O_RDWR, 0o600)
    end = time.time() + timeout
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            os.ftruncate(fd, 0)
            os.write(fd, str(os.getpid()).encode())
            return fd
        except BlockingIOError:
            if time.time() >= end:
                os.close(fd)
                raise RuntimeError(
                    "the AirPods control channel is busy (another Maid BT "
                    "action is still running); try again in a moment")
            time.sleep(0.1)


class Connection:
    """One live AAP L2CAP connection (no locks, no threads)."""

    def __init__(self, mac, timeout=8.0):
        self.mac = str(mac).upper()
        self.timeout = float(timeout)
        self._sock = None

    def connect(self):
        if self._sock is not None:
            return self
        try:
            self._sock = _connect_l2cap(self.mac, self.timeout)
        except Exception as exc:
            human = _human_link_error(exc)
            if human:
                raise RuntimeError(human) from exc
            raise RuntimeError(
                "could not open the AirPods control channel: %s" % exc
            ) from exc
        return self

    def fileno(self):
        if self._sock is None:
            return -1
        return self._sock.fileno()

    def send(self, data):
        if self._sock is None:
            raise RuntimeError("control connection is not open")
        sent = self._sock.send(bytes(data))
        if sent != len(data):
            raise OSError("short L2CAP write (%d/%d)" % (sent, len(data)))

    def initialize(self):
        """Handshake + feature flags + notification subscription."""
        self.send(handshake_packet())
        time.sleep(0.3)
        self.send(feature_flags_packet())
        time.sleep(0.3)
        self.send(notification_request_packet())
        self.send(info_packet())
        return self

    def wait_readable(self, timeout):
        if self._sock is None:
            return False
        try:
            ready, _, _ = select.select([self._sock.fileno()], [], [],
                                        max(0.0, float(timeout)))
        except (OSError, ValueError):
            return False
        return bool(ready)

    def recv_packet(self, timeout=0.5):
        if self._sock is None:
            return None
        if not self.wait_readable(timeout):
            return None
        return self._sock.recv(4096)

    def recv_now(self):
        """Drain packets currently queued (non-blocking, GLib-friendly)."""
        packets = []
        if self._sock is None:
            return packets
        while True:
            try:
                ready, _, _ = select.select([self._sock.fileno()], [], [], 0)
            except (OSError, ValueError):
                break
            if not ready:
                break
            data = self._sock.recv(4096)
            if not data:
                raise EOFError("the AirPods closed the control channel")
            packets.append(data)
        return packets

    def close(self):
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None


class Device:
    """Short-lived stateful client for one pair of AirPods (CLI / tests)."""

    def __init__(self, mac, timeout=8.0, dwell=1.1, use_lock=True):
        self.mac = str(mac).upper()
        self.timeout = float(timeout)
        self.dwell = float(dwell)
        self._use_lock = bool(use_lock)
        self._lock_fd = None
        self._conn = None
        self.state = _empty_state()
        self.events = []

    def open(self):
        if self._conn is not None:
            return self
        if self._use_lock and self._lock_fd is None:
            self._lock_fd = _take_control_lock(self.timeout + 2)
        try:
            self._conn = Connection(self.mac, self.timeout).connect()
            self._conn.initialize()
            self._drain(self.dwell)
        except Exception:
            self._close_conn()
            self._release_lock()
            raise
        return self

    def _close_conn(self):
        if self._conn is not None:
            self._conn.close()
            self._conn = None

    def _release_lock(self):
        if self._lock_fd is not None:
            try:
                fcntl.flock(self._lock_fd, fcntl.LOCK_UN)
            except OSError:
                pass
            try:
                os.close(self._lock_fd)
            except OSError:
                pass
            self._lock_fd = None

    def close(self):
        self._close_conn()
        self._release_lock()

    def __enter__(self):
        return self.open()

    def __exit__(self, *exc):
        self.close()

    def _require_open(self):
        if self._conn is None:
            raise RuntimeError("Device.open() first")

    def _drain(self, seconds):
        end = time.monotonic() + max(0.0, seconds)
        while True:
            left = end - time.monotonic()
            if left <= 0:
                return
            self.poll(min(0.2, left))

    def poll(self, timeout=0.5):
        self._require_open()
        data = self._conn.recv_packet(timeout)
        if data is None:
            return None
        if data == b"":
            raise EOFError("the AirPods closed the control channel")
        event = parse_packet(data)
        if event is not None:
            self._apply(event)
        return event

    def _apply(self, event):
        kind = event.get("kind")
        st = self.state
        if kind == "battery":
            for entry in event["batteries"]:
                component = entry["component"]
                st["battery"][component] = entry["level"]
                st["battery_status"][component] = entry["status"]
                st["charging"][component] = entry["status"] == "charging"
        elif kind == "control":
            identifier = event["id"]
            value = event["value"]
            first = value[0] if value else 0
            st["controls"]["0x%02x" % identifier] = value.hex()
            if identifier == CMD_LISTENING_MODE:
                st["noise_mode"] = NOISE_BY_BYTE.get(first)
            elif identifier == CMD_CONVERSATION_DETECT:
                st["conversation_awareness"] = {
                    0x01: True, 0x02: False}.get(first)
            elif identifier == CMD_AUTO_ANC_STRENGTH:
                st["adaptive_noise"] = first
            elif identifier == CMD_ALLOW_OFF_OPTION:
                st["allow_off"] = {0x01: True, 0x02: False}.get(first)
            elif identifier == CMD_OWNS_CONNECTION:
                st["owns_connection"] = bool(first)
        elif kind == "ear_detection":
            st["ear"] = {"primary": event["primary"],
                         "secondary": event["secondary"]}
        elif kind == "conversational_awareness":
            st["conversation_level"] = event["level"]
        elif kind == "information":
            info = {k: v for k, v in event.items() if k != "kind"}
            st["information"] = info
        self.events.append(event)
        if len(self.events) > 64:
            del self.events[:-64]
        return event

    def _wait_control(self, identifier, timeout=2.5):
        """Read until a control reply for `identifier` arrives."""
        self._require_open()
        end = time.monotonic() + timeout
        while True:
            left = end - time.monotonic()
            if left <= 0:
                return None
            event = self.poll(min(0.25, left))
            if event and event.get("kind") == "control" \
                    and event.get("id") == identifier:
                return event

    def set_mode(self, mode):
        """Set noise control mode: off/anc/transparency/adaptive."""
        self._require_open()
        key = mode_key(mode)
        self._conn.send(control_packet(CMD_LISTENING_MODE,
                                       bytes((NOISE_MODES[key],))))
        event = self._wait_control(CMD_LISTENING_MODE)
        if event is None:
            raise RuntimeError("the AirPods did not confirm the %s mode"
                               % key)
        if self.state["noise_mode"] != key:
            raise RuntimeError(
                "the AirPods answered with %r instead of %r (that mode may "
                "not be available on this model/firmware)"
                % (self.state["noise_mode"], key))
        return self.state

    def set_conversation(self, enabled):
        self._require_open()
        self._conn.send(control_packet(
            CMD_CONVERSATION_DETECT,
            bytes((0x01 if enabled else 0x02,))))
        # AirPods do not always echo control changes back (LibrePods
        # updates its own state optimistically when sending); take a
        # matching reply when it arrives, reject a contradictory one,
        # otherwise keep the requested state locally.
        event = self._wait_control(CMD_CONVERSATION_DETECT, timeout=1.5)
        if event is None:
            self.state["conversation_awareness"] = bool(enabled)
            self.state["controls"]["0x%02x" % CMD_CONVERSATION_DETECT] = \
                "01" if enabled else "02"
            return self.state
        if self.state["conversation_awareness"] != bool(enabled):
            raise RuntimeError(
                "the AirPods did not change conversational awareness "
                "(model/firmware may not support it)")
        return self.state

    def set_adaptive(self, level):
        self._require_open()
        try:
            level = int(level)
        except (TypeError, ValueError):
            raise ValueError("adaptive noise level must be 0-100")
        if not 0 <= level <= 100:
            raise ValueError("adaptive noise level must be 0-100")
        self._conn.send(control_packet(CMD_AUTO_ANC_STRENGTH,
                                       bytes((level,))))
        event = self._wait_control(CMD_AUTO_ANC_STRENGTH, timeout=1.5)
        if event is None:
            self.state["adaptive_noise"] = level
            self.state["controls"]["0x%02x" % CMD_AUTO_ANC_STRENGTH] = \
                bytes((level,)).hex()
            return self.state
        if self.state["adaptive_noise"] != level:
            raise RuntimeError(
                "the AirPods reported adaptive noise strength %r instead "
                "of %d" % (self.state["adaptive_noise"], level))
        return self.state

    def rename(self, name):
        self._require_open()
        self._conn.send(rename_packet(name))
        end = time.monotonic() + 1.5
        while True:
            left = end - time.monotonic()
            if left <= 0:
                break
            event = self.poll(min(0.25, left))
            if event and event.get("kind") == "information":
                break
        self.state["information"]["name"] = str(name)
        return self.state

    def info_dict(self):
        info = self.state.get("information") or {}
        out = {
            "protocol": "airpods",
            "battery": {
                "left": self.state["battery"]["left"],
                "right": self.state["battery"]["right"],
                "case": self.state["battery"]["case"],
                "headphone": self.state["battery"]["headphone"],
            },
            "charging": {
                "left": self.state["charging"]["left"],
                "right": self.state["charging"]["right"],
                "case": self.state["charging"]["case"],
                "headphone": self.state["charging"]["headphone"],
            },
            "battery_status": {
                "left": self.state["battery_status"]["left"],
                "right": self.state["battery_status"]["right"],
                "case": self.state["battery_status"]["case"],
                "headphone": self.state["battery_status"]["headphone"],
            },
            "noise_mode": self.state["noise_mode"],
            "conversation_awareness": self.state["conversation_awareness"],
            "adaptive_noise": self.state["adaptive_noise"],
            "allow_off": self.state["allow_off"],
            "ear": self.state["ear"],
            "name": info.get("name", ""),
            "model": info.get("name", ""),
            "model_number": info.get("model_number", ""),
            "manufacturer": info.get("manufacturer", ""),
            "serial_number": info.get("serial_number", ""),
            "firmware": info.get("version1", ""),
            "firmware_version2": info.get("version2", ""),
            "hardware_revision": info.get("hardware_revision", ""),
            "controls": dict(self.state["controls"]),
        }
        return out
