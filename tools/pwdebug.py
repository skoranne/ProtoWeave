#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Host side of the ProtoWeave debug and human-interface families: JTAG (jtag_ctrl), ARM Serial Wire Debug
(swd_ctrl), Serial Wire Output (swo_rx) and PS/2 (ps2_host, ps2_device). The same code as jx/pwc/host_debug.jl,
for a Python host (the SVF player is in the Julia version only).

The sessions talk to the chip through one function, io(tx_words, nrx) -> rx_words: push the TX FIFO words of the
channel's state machine in order and return its next nrx RX FIFO words. fifo_io() makes one from tools/pwhost.py:

    pw = ProtoWeave(xfer); img = pw.load_image("out/image.json")       # examples/protocols/debug.md
    jtag = JtagHost(fifo_io(pw, pw.channel_sm(img, "jtag", "jtag")))
    print(jtag.chain())                                                # IDCODEs on the scan chain
    swd = SwdHost(fifo_io(pw, pw.channel_sm(img, "swd", "swd")))
    print(hex(swd.connect())); swd.powerup(); print(swd.mem_read(0xE000ED00))   # DPIDR, then the CPUID register
"""


def fifo_io(pw, sm):
    """io(tx_words, nrx) for state machine `sm` of a pwhost.ProtoWeave: feeds the 4-word TX FIFO as it empties and
    collects nrx words from the RX FIFO."""
    def io(tx, nrx):
        tx, rx = list(tx), []
        while tx or len(rx) < nrx:
            n = min(4 - pw.tx_level(sm), len(tx))
            if n:
                pw.push(sm, tx[:n])
                del tx[:n]
            m = min(pw.rx_level(sm), nrx - len(rx))
            if m:
                rx += pw.pop(sm, m)
        return rx
    return io


# ------------------------------------------------------------------------------------------------------ JTAG


def bits_word(bits):
    return sum(b << i for i, b in enumerate(bits))


def int_bits(v, n):
    return [(v >> k) & 1 for k in range(n)]


def jtag_hdr(n, kind=0, level=0, capture=False):
    """Header word: [3:0] n-1, [5:4] kind (0 shift, 1 TMS vector, 2 reset pins), [6] level, [7] capture."""
    return (n - 1) | (kind << 4) | ((level & 1) << 6) | (0x80 if capture else 0)


def jtag_tms_words(bits, tdi=0):
    """TX words that clock the TMS bits (a list of 0 / 1) with TDI at `tdi`: TAP navigation."""
    w = []
    for i in range(0, len(bits), 16):
        c = bits[i:i + 16]
        w += [jtag_hdr(len(c), kind=1, level=tdi), bits_word(c)]
    return w


def jtag_pins_words(trst=False, srst=False):
    """TX words that set the reset pins: True = asserted (the pins are active low)."""
    return [jtag_hdr(1, kind=2), (0 if trst else 1) | (0 if srst else 2)]


def jtag_shift_words(bits, exit=True, capture=True):
    """TX words that shift the TDI bits; exit: TMS is 1 on the last bit. Returns (words, lens): the bit counts of
    the RX words that come back when capture is set."""
    w, lens = [], []
    body = bits[:-1] if exit else bits
    for i in range(0, len(body), 16):
        c = body[i:i + 16]
        w += [jtag_hdr(len(c), capture=capture), bits_word(c)]
        lens.append(len(c))
    if exit:
        w += [jtag_hdr(1, level=1, capture=capture), bits[-1]]
        lens.append(1)
    return w, (lens if capture else [])


def jtag_rx_bits(w, n):
    """The n TDO bits of one RX word, first bit first."""
    return [(w >> (16 - n + i)) & 1 for i in range(n)]


class JtagHost:
    """A JTAG session. The TAPs are left in Run-Test/Idle between calls."""

    def __init__(self, io):
        self.io = io

    def reset(self):
        """Test-Logic-Reset (five TCKs with TMS high), then Run-Test/Idle."""
        self.io(jtag_tms_words([1, 1, 1, 1, 1, 0]), 0)

    def pins(self, trst=False, srst=False):
        """Drive the reset pins (True = asserted). The host times the pulse between two calls."""
        self.io(jtag_pins_words(trst, srst), 0)

    def scan(self, ir, bits):
        """One scan from Run-Test/Idle and back; returns the TDO bits."""
        sw, lens = jtag_shift_words(bits)
        rx = self.io(jtag_tms_words([1, 1, 0, 0] if ir else [1, 0, 0]) + sw + jtag_tms_words([1, 0]), len(lens))
        out = []
        for w, n in zip(rx, lens):
            out += jtag_rx_bits(w, n)
        return out

    def ir(self, value, n):
        return bits_word(self.scan(True, int_bits(value, n)))

    def dr(self, value, n):
        return bits_word(self.scan(False, int_bits(value, n)))

    def chain(self, max_devices=8):
        """IDCODEs on the chain, nearest TDO first; None for a TAP without one (it selects BYPASS after reset)."""
        self.reset()
        bits = self.scan(False, [1] * (33 * max_devices))
        ids, i = [], 0
        while i < len(bits):
            if bits[i] == 0:
                ids.append(None)
                i += 1
            else:
                if i + 32 > len(bits):
                    break
                v = bits_word(bits[i:i + 32])
                i += 32
                if v == 0xFFFFFFFF:
                    break
                ids.append(v)
        self.reset()
        return ids


# ------------------------------------------------------------------------------------------------------- SWD
SWD_OK, SWD_WAIT, SWD_FAULT, SWD_NONE = 1, 2, 4, 7


def swd_request(ap, rnw, addr):
    """The 8-bit request, bit 0 first on the wire: start, APnDP, RnW, A[2], A[3], parity, stop, park."""
    a2, a3 = (addr >> 2) & 1, (addr >> 3) & 1
    par = (int(ap) + int(rnw) + a2 + a3) & 1
    return 0x01 | (int(ap) << 1) | (int(rnw) << 2) | (a2 << 3) | (a3 << 4) | (par << 5) | 0x80


SWD_DATA_ANYWAY = 0x200         # TX header bit: run the data phase whatever the ACK is


def swd_read_words(ap, addr, anyway=False):
    return [1 | (swd_request(ap, True, addr) << 1) | (SWD_DATA_ANYWAY if anyway else 0)]


def swd_write_words(ap, addr, data, anyway=False):
    return [1 | (swd_request(ap, False, addr) << 1) | (SWD_DATA_ANYWAY if anyway else 0), data & 0xFFFF,
            (data >> 16) & 0xFFFF]


def swd_targetsel_words(target_id):
    """SWD multi-drop: write the target's id to TARGETSEL (DP 0xC). No target drives the ACK of this write."""
    return swd_write_words(False, 0xC, target_id, anyway=True)


def swd_raw_words(value, n):
    return [(n - 1) << 1, value & 0xFFFF]


def swd_line_reset_words():
    """64 SWCLK cycles with SWDIO high (at least 50), then 8 idle cycles."""
    return swd_raw_words(0xFFFF, 16) * 4 + swd_raw_words(0, 8)


def swd_select_words():
    """JTAG-to-SWD select for an SWJ-DP: line reset, 0xE79E (LSB first), line reset."""
    return swd_raw_words(0xFFFF, 16) * 4 + swd_raw_words(0xE79E, 16) + swd_line_reset_words()


# ADIv5.2 B5.3: the 128-bit Selection Alert sequence, sent LSB first (four 32-bit words, first word first)
SWD_ALERT = [0x6209F392, 0x86852D95, 0xE3DDAFE9, 0x19BC0EA2]


def swd_dormant_wake_words():
    """Wake a dormant SW-DP: 8 cycles high, the Selection Alert sequence, 4 cycles low, the SWD activation code
    0x1A, then a line reset."""
    w = swd_raw_words(0xFF, 8)
    for a in SWD_ALERT:
        w += swd_raw_words(a & 0xFFFF, 16) + swd_raw_words(a >> 16, 16)
    return w + swd_raw_words(0, 4) + swd_raw_words(0x1A, 8) + swd_line_reset_words()


def swd_to_dormant_words():
    """SWD to dormant state: line reset, then 0xE3BC (LSB first)."""
    return swd_raw_words(0xFFFF, 16) * 4 + swd_raw_words(0xE3BC, 16)


class SwdError(Exception):
    pass


class SwdHost:
    """An SWD session; a WAIT acknowledge is tried again up to `retries` times."""

    def __init__(self, io, retries=8):
        self.io, self.retries, self.waits, self.select = io, retries, 0, None
        self.anyway = False     # overrun-detection mode (CTRL/STAT.ORUNDETECT): every transfer has its data phase

    def xfer(self, ap, rnw, addr, data=0):
        """One transfer: (ack, value, parity_error)."""
        ack, r = SWD_NONE, [0, 0, 0]
        for _ in range(self.retries + 1):
            tx = swd_read_words(ap, addr, self.anyway) if rnw else swd_write_words(ap, addr, data, self.anyway)
            ack = self.io(tx, 1)[0]
            if rnw and (self.anyway or ack == SWD_OK):
                r = self.io([], 3)                     # the data words a read returns
            if ack != SWD_WAIT:
                break
            self.waits += 1
        if not (rnw and ack == SWD_OK):
            return ack, 0, False
        return ack, r[0] | (r[1] << 16), r[2] != 0

    def read(self, ap, addr):
        ack, v, perr = self.xfer(ap, True, addr)
        if ack != SWD_OK or perr:
            raise SwdError(f"read {'AP' if ap else 'DP'} 0x{addr:x}: ACK {ack}{', parity error' if perr else ''}")
        return v

    def write(self, ap, addr, data):
        ack, _, _ = self.xfer(ap, False, addr, data)
        if ack != SWD_OK:
            raise SwdError(f"write {'AP' if ap else 'DP'} 0x{addr:x}: ACK {ack}")

    def connect(self, swj=True, dormant=False, targetsel=None):
        """Select SWD and read DPIDR. swj: JTAG-to-SWD sequence first (else a plain line reset); dormant: wake a
        dormant DP; targetsel: on a multi-drop bus, select that target after the line reset."""
        self.io(swd_dormant_wake_words() if dormant else swd_select_words() if swj else swd_line_reset_words(), 0)
        self.select, self.anyway = None, False
        if targetsel is not None:
            self.io(swd_targetsel_words(targetsel), 1)         # the ACK word: nobody drives it
        return self.read(False, 0x0)

    def dp_read(self, addr, bank=0):
        """A DP register in a DPBANKSEL bank: (0x4, 1) DLCR, (0x4, 2) TARGETID, (0x4, 3) DLPIDR."""
        self._select(bank & 0xF)
        return self.read(False, addr)

    def dp_write(self, addr, v, bank=0):
        self._select(bank & 0xF)
        self.write(False, addr, v)

    def powerup(self):
        """Clear the sticky flags (ABORT), request debug and system power-up; returns CTRL/STAT."""
        self.write(False, 0x0, 0x1E)
        self._select(0)                                        # CTRL/STAT is DP register 0x4 in bank 0
        self.write(False, 0x4, 0x50000000)
        return self.read(False, 0x4)

    def _select(self, v):
        if self.select != v:
            self.write(False, 0x8, v)
            self.select = v

    def ap_read(self, reg, apsel=0):
        """AP register reg = bank << 4 | address; AP reads are posted, the value comes from RDBUFF."""
        self._select((apsel << 24) | (reg & 0xF0))
        self.read(True, reg & 0xC)
        return self.read(False, 0xC)

    def ap_write(self, reg, v, apsel=0):
        self._select((apsel << 24) | (reg & 0xF0))
        self.write(True, reg & 0xC, v)

    def mem_read(self, addr, n=1):
        """n 32-bit words of target memory through the MEM-AP (32-bit accesses, auto-increment)."""
        self.ap_write(0x00, 0x23000012)
        self.ap_write(0x04, addr)
        self.read(True, 0xC)
        v = [self.read(True, 0xC) for _ in range(n - 1)]
        v.append(self.read(False, 0xC))
        return v

    def mem_write(self, addr, words):
        self.ap_write(0x00, 0x23000012)
        self.ap_write(0x04, addr)
        for w in words:
            self.write(True, 0xC, w)
        self.read(False, 0xC)


# ------------------------------------------------------------------------------------------------- SWO / ITM
def itm_decode(data):
    """Decode ITM / DWT packets from the bytes of a swo_rx channel. Returns (packets, rest): rest is an incomplete
    packet at the end. Packets are dicts: kind 'sw' / 'hw' (port, value, size), 'sync', 'overflow', 'lts' (tc,
    value), 'gts' (value), 'ext' (value), 'reserved' (value)."""
    b, out, i, n = list(data), [], 0, len(data)

    def cont(i, mx):
        v, k = 0, 0
        while True:
            if i + k >= n:
                return None
            x = b[i + k]
            v |= (x & 0x7F) << (7 * k)
            k += 1
            if x & 0x80 == 0 or k == mx:
                return v, i + k

    while i < n:
        h = b[i]
        if h == 0x00:
            j = i
            while j < n and b[j] == 0x00:
                j += 1
            if j >= n:
                break
            out.append({"kind": "sync"} if (b[j] == 0x80 and j - i >= 5) else {"kind": "reserved", "value": b[j]})
            i = j + 1
        elif h == 0x70:
            out.append({"kind": "overflow"})
            i += 1
        elif h & 0x03:
            sz = (1, 2, 4)[(h & 0x03) - 1]
            if i + sz >= n:
                break
            v = sum(b[i + 1 + k] << (8 * k) for k in range(sz))
            out.append({"kind": "hw" if h & 0x04 else "sw", "port": h >> 3, "value": v, "size": sz})
            i += 1 + sz
        elif h & 0x0F == 0x00:
            if h & 0x80:
                r = cont(i + 1, 4)
                if r is None:
                    break
                out.append({"kind": "lts", "tc": (h >> 4) & 3, "value": r[0]})
                i = r[1]
            else:
                out.append({"kind": "lts", "tc": 0, "value": (h >> 4) & 7})
                i += 1
        elif h in (0x94, 0xB4):
            r = cont(i + 1, 4 if h == 0x94 else 6)
            if r is None:
                break
            out.append({"kind": "gts", "value": r[0]})
            i = r[1]
        elif h & 0x0B == 0x08:
            v = (h >> 4) & 7
            if h & 0x80:
                r = cont(i + 1, 4)
                if r is None:
                    break
                v |= r[0] << 3
                i = r[1]
            else:
                i += 1
            out.append({"kind": "ext", "value": v})
        else:
            out.append({"kind": "reserved", "value": h})
            i += 1
    return out, b[i:]


def itm_text(packets, port=0):
    """The text written to an ITM stimulus port (ITM_SendChar writes port 0, one byte per packet)."""
    return bytes((p["value"] >> (8 * k)) & 0xFF for p in packets if p["kind"] == "sw" and p["port"] == port
                 for k in range(p["size"])).decode("latin-1")


# ------------------------------------------------------------------------------------------------------ PS/2
def ps2_rx(w):
    """One RX FIFO word of ps2_host: ('byte', v), ('frame_error', 0), ('timeout', 0), ('sent', acknowledged),
    ('no_clock', 0)."""
    if w < 0x100:
        return "byte", w
    if w == 0x100:
        return "frame_error", 0
    if w == 0x200:
        return "timeout", 0
    if w & 0x700 == 0x400:
        return "sent", w & 1 == 0
    if w == 0x500:
        return "no_clock", 0
    return "unknown", w


# Scan code set 2 (the keyboard default). Key names: the unshifted character, or a name for the others.
PS2_SET2 = {
    "a": 0x1C, "b": 0x32, "c": 0x21, "d": 0x23, "e": 0x24, "f": 0x2B, "g": 0x34, "h": 0x33, "i": 0x43, "j": 0x3B,
    "k": 0x42, "l": 0x4B, "m": 0x3A, "n": 0x31, "o": 0x44, "p": 0x4D, "q": 0x15, "r": 0x2D, "s": 0x1B, "t": 0x2C,
    "u": 0x3C, "v": 0x2A, "w": 0x1D, "x": 0x22, "y": 0x35, "z": 0x1A, "0": 0x45, "1": 0x16, "2": 0x1E, "3": 0x26,
    "4": 0x25, "5": 0x2E, "6": 0x36, "7": 0x3D, "8": 0x3E, "9": 0x46, "`": 0x0E, "-": 0x4E, "=": 0x55, "\\": 0x5D,
    "[": 0x54, "]": 0x5B, ";": 0x4C, "'": 0x52, ",": 0x41, ".": 0x49, "/": 0x4A, " ": 0x29, "\n": 0x5A, "\t": 0x0D,
    "backspace": 0x66, "esc": 0x76, "capslock": 0x58, "lshift": 0x12, "rshift": 0x59, "lctrl": 0x14, "lalt": 0x11,
    "numlock": 0x77, "scrolllock": 0x7E, "f1": 0x05, "f2": 0x06, "f3": 0x04, "f4": 0x0C, "f5": 0x03, "f6": 0x0B,
    "f7": 0x83, "f8": 0x0A, "f9": 0x01, "f10": 0x09, "f11": 0x78, "f12": 0x07}
PS2_SET2_EXT = {                # keys with the 0xE0 prefix
    "rctrl": 0x14, "ralt": 0x11, "insert": 0x70, "home": 0x6C, "pageup": 0x7D, "delete": 0x71, "end": 0x69,
    "pagedown": 0x7A, "up": 0x75, "left": 0x6B, "down": 0x72, "right": 0x74, "kp_enter": 0x5A, "kp_slash": 0x4A,
    "lgui": 0x1F, "rgui": 0x27, "apps": 0x2F}
PS2_PAUSE = [0xE1, 0x14, 0x77, 0xE1, 0xF0, 0x14, 0xF0, 0x77]
PS2_SHIFTED = {"1": "!", "2": "@", "3": "#", "4": "$", "5": "%", "6": "^", "7": "&", "8": "*", "9": "(", "0": ")",
               "-": "_", "=": "+", "[": "{", "]": "}", "\\": "|", ";": ":", "'": '"', ",": "<", ".": ">", "/": "?",
               "`": "~"}
PS2_UNSHIFT = {v: k for k, v in PS2_SHIFTED.items()}
PS2_REV = {v: k for k, v in PS2_SET2.items()}
PS2_REV_EXT = {v: k for k, v in PS2_SET2_EXT.items()}


def ps2_key_bytes(name, release=False):
    """The bytes for a key going down (or up, release=True) in scan code set 2."""
    n = name if name in ("\n", "\t", " ") else name.lower()
    if n == "pause":
        return [] if release else list(PS2_PAUSE)
    if n in PS2_SET2:
        return [0xF0, PS2_SET2[n]] if release else [PS2_SET2[n]]
    if n in PS2_SET2_EXT:
        return [0xE0, 0xF0, PS2_SET2_EXT[n]] if release else [0xE0, PS2_SET2_EXT[n]]
    raise KeyError(f"PS/2: unknown key '{name}'")


def ps2_type_bytes(text):
    """The bytes a keyboard sends when text is typed on a US layout (Shift around capitals and symbols)."""
    out = []
    for c in text:
        sh = c.isupper() or c in PS2_UNSHIFT
        k = PS2_UNSHIFT.get(c, c.lower())
        if sh:
            out += ps2_key_bytes("lshift")
        out += ps2_key_bytes(k) + ps2_key_bytes(k, release=True)
        if sh:
            out += ps2_key_bytes("lshift", release=True)
    return out


class Ps2KeyDecoder:
    """Scan code set 2 decoder: feed(byte) returns None or (key name, pressed); text collects what was typed."""

    def __init__(self):
        self.brk = self.ext = self.caps = False
        self.e1 = self.shift = 0
        self.text, self.events = [], []

    def feed(self, b):
        if self.e1 > 0:
            self.e1 -= 1
            if self.e1 == 0:
                self.events.append(("pause", True))
                return "pause", True
            return None
        if b == 0xE1:
            self.e1 = 7
            return None
        if b == 0xE0:
            self.ext = True
            return None
        if b == 0xF0:
            self.brk = True
            return None
        name = (PS2_REV_EXT if self.ext else PS2_REV).get(b)
        pressed = not self.brk
        self.brk = self.ext = False
        if name is None:
            return None
        if name in ("lshift", "rshift"):
            self.shift = max(0, self.shift + (1 if pressed else -1))
        elif name == "capslock":
            if pressed:
                self.caps = not self.caps
        elif pressed and (len(name) == 1 or name in ("kp_enter", "kp_slash")):
            c = "\n" if name == "kp_enter" else "/" if name == "kp_slash" else name
            if c.isalpha():
                if (self.shift > 0) != self.caps:
                    c = c.upper()
            elif self.shift > 0 and c in PS2_SHIFTED:
                c = PS2_SHIFTED[c]
            self.text.append(c)
        self.events.append((name, pressed))
        return name, pressed


def ps2_keys(data):
    """The text typed in a scan code set 2 byte stream."""
    d = Ps2KeyDecoder()
    for b in data:
        d.feed(b)
    return "".join(d.text)


def ps2_mouse_packet(dx, dy, left=False, right=False, middle=False, dz=None):
    """A mouse movement packet: 3 bytes, or 4 with the wheel (dz, IntelliMouse)."""
    xo, yo = not -256 <= dx <= 255, not -256 <= dy <= 255
    x, y = max(-256, min(255, dx)), max(-256, min(255, dy))
    b0 = (int(left) | (int(right) << 1) | (int(middle) << 2) | 0x08 | (int(x < 0) << 4) | (int(y < 0) << 5) |
          (int(xo) << 6) | (int(yo) << 7))
    p = [b0, x & 0xFF, y & 0xFF]
    if dz is not None:
        p.append(max(-8, min(7, dz)) & 0xFF)
    return p


def ps2_mouse_decode(data, wheel=False):
    """Decode mouse packets into dicts; a first byte without bit 3 is skipped (resynchronisation)."""
    out, b, n, i = [], list(data), 4 if wheel else 3, 0
    while i + n <= len(b):
        if b[i] & 0x08 == 0:
            i += 1
            continue
        dz = (b[i + 3] - 256 if b[i + 3] >= 0x80 else b[i + 3]) if wheel else 0
        out.append({"dx": b[i + 1] - (256 if b[i] & 0x10 else 0), "dy": b[i + 2] - (256 if b[i] & 0x20 else 0),
                    "dz": dz, "left": bool(b[i] & 1), "right": bool(b[i] & 2), "middle": bool(b[i] & 4),
                    "overflow": bool(b[i] & 0xC0)})
        i += n
    return out


def ps2_typematic_delay(code):
    return 0.25 * (((code >> 5) & 3) + 1)


def ps2_typematic_period(code):
    return (8 + (code & 7)) * (1 << ((code >> 3) & 3)) * 0.00417


class Ps2Keyboard:
    """Keyboard firmware for a ps2_device channel: command(word) takes an RX FIFO word and returns the bytes to
    push; key(name, pressed, now) the scan codes of a key event; tick(now) the typematic repeats that are due."""

    def __init__(self):
        self.leds, self.enabled, self.typematic, self.pending = 0, True, 0x2B, None
        self.last, self.held, self.t_next, self.commands = [], None, 0.0, []

    def command(self, w):
        if w == 0x100:
            self.last = [0xFE]
            return self.last
        b = w & 0xFF
        self.commands.append(b)
        if self.pending:
            if self.pending == "leds":
                self.leds = b & 7
            elif self.pending == "rate":
                self.typematic = b & 0x7F
            self.pending = None
            self.last = [0xFA]
            return self.last
        if b == 0xFF:
            self.leds, self.enabled, self.typematic, self.held = 0, True, 0x2B, None
            r = [0xFA, 0xAA]
        elif b == 0xF2:
            r = [0xFA, 0xAB, 0x83]
        elif b in (0xED, 0xF3, 0xF0):
            self.pending = {0xED: "leds", 0xF3: "rate", 0xF0: "set"}[b]
            r = [0xFA]
        elif b in (0xF4, 0xF5, 0xF6):
            self.enabled = b != 0xF5
            if b == 0xF6:
                self.typematic = 0x2B
            r = [0xFA]
        elif b == 0xEE:
            r = [0xEE]
        elif b == 0xFE:
            return list(self.last)
        else:
            r = [0xFE]
        self.last = r
        return r

    def key(self, name, pressed, now=0.0):
        if not self.enabled:
            return []
        if pressed:
            self.held, self.t_next = name, now + ps2_typematic_delay(self.typematic)
        elif self.held == name:
            self.held = None
        self.last = ps2_key_bytes(name, release=not pressed)
        return self.last

    def tick(self, now):
        out = []
        while self.enabled and self.held is not None and now >= self.t_next:
            out += ps2_key_bytes(self.held)
            self.t_next += ps2_typematic_period(self.typematic)
        return out


class Ps2Mouse:
    """Mouse firmware for a ps2_device channel, with the IntelliMouse wheel (sample rates 200, 100, 80)."""

    def __init__(self):
        self.id, self.enabled, self.rate, self.resolution, self.scaling = 0, False, 100, 2, False
        self.pending, self.last, self.rates, self.buttons = None, [], [], 0

    def command(self, w):
        if w == 0x100:
            self.last = [0xFE]
            return self.last
        b = w & 0xFF
        if self.pending:
            if self.pending == "rate":
                self.rate = b
                self.rates.append(b)
                if self.rates[-3:] == [200, 100, 80]:
                    self.id = 3
            else:
                self.resolution = b & 3
            self.pending = None
            self.last = [0xFA]
            return self.last
        if b == 0xFF:
            self.__init__()
            r = [0xFA, 0xAA, 0x00]
        elif b == 0xF2:
            r = [0xFA, self.id]
        elif b in (0xF3, 0xE8):
            self.pending = "rate" if b == 0xF3 else "resolution"
            r = [0xFA]
        elif b in (0xE6, 0xE7):
            self.scaling = b == 0xE7
            r = [0xFA]
        elif b in (0xF4, 0xF5):
            self.enabled = b == 0xF4
            r = [0xFA]
        elif b == 0xF6:
            self.rate, self.resolution, self.scaling, self.enabled = 100, 2, False, False
            r = [0xFA]
        elif b == 0xE9:
            r = [0xFA, (int(self.enabled) << 5) | (int(self.scaling) << 4) | self.buttons, self.resolution, self.rate]
        elif b == 0xEB:
            r = [0xFA] + ps2_mouse_packet(0, 0, dz=0 if self.id == 3 else None)
        elif b == 0xFE:
            return list(self.last)
        else:
            r = [0xFE]
        self.last = r
        return r

    def move(self, dx, dy, left=False, right=False, middle=False, dz=0):
        if not self.enabled:
            return []
        self.buttons = int(left) | (int(right) << 1) | (int(middle) << 2)
        self.last = ps2_mouse_packet(dx, dy, left, right, middle, dz if self.id == 3 else None)
        return self.last


class Ps2Error(Exception):
    pass


class Ps2HostDriver:
    """PC-side driver for a ps2_host channel. push(byte) writes the TX FIFO; pop() returns the next RX FIFO word
    or None when there is none yet. Data bytes that arrive while a command runs are kept in rxq."""

    def __init__(self, push, pop, polls=4000):
        self.push, self.pop, self.polls, self.rxq, self.resends = push, pop, polls, [], 0

    def _word(self):
        for _ in range(self.polls):
            w = self.pop()
            if w is not None:
                return w
        raise Ps2Error("no answer from the device")

    def send_byte(self, b):
        self.push(b)
        while True:
            kind, v = ps2_rx(self._word())
            if kind == "sent":
                return v
            if kind == "no_clock":
                raise Ps2Error("the device does not clock (no device?)")
            if kind == "byte":
                self.rxq.append(v)

    def response(self):
        """The next byte from the device; a frame with a parity / stop error is asked for again (0xFE)."""
        while True:
            kind, v = ps2_rx(self._word())
            if kind == "byte":
                return v
            if kind == "frame_error":
                self.resends += 1
                self.send_byte(0xFE)

    def command(self, *data, reply=0, tries=3):
        """Send a command and its argument bytes (each answered with 0xFA); returns the reply bytes after it."""
        for b in data:
            for _ in range(tries):
                if not self.send_byte(b):
                    raise Ps2Error(f"command 0x{b:02x} was not acknowledged on the wire")
                r = self.response()
                while r not in (0xFA, 0xFE, 0xEE):
                    self.rxq.append(r)
                    r = self.response()
                if r != 0xFE:
                    break
                self.resends += 1
            else:
                raise Ps2Error(f"command 0x{b:02x} refused")
        return [self.response() for _ in range(reply)]

    def read(self, n):
        return [self.rxq.pop(0) if self.rxq else self.response() for _ in range(n)]

    def kbd_init(self, leds=0):
        """Reset a keyboard and bring it up: (self-test result, id bytes); 0xAA and [0xAB, 0x83] for an MF2."""
        bat = self.command(0xFF, reply=1)[0]
        ident = self.command(0xF2, reply=2)
        self.command(0xED, leds)
        self.command(0xF4)
        return bat, ident

    def mouse_init(self, wheel=True):
        """Reset a mouse, try the wheel, enable reporting: (self-test result, id); id 3 = 4-byte packets."""
        r = self.command(0xFF, reply=2)
        if wheel:
            self.command(0xF3, 200, 0xF3, 100, 0xF3, 80)
        ident = self.command(0xF2, reply=1)[0]
        self.command(0xF4)
        return r[0], ident


if __name__ == "__main__":
    # self-check of the word formats and codecs against the values in jx/test_debug.jl
    w, lens = jtag_shift_words([1] * 40)
    assert lens == [16, 16, 7, 1] and w[0] == 0x8F and w[6] == 0xC0 and len(w) == 8
    assert jtag_tms_words([1, 1, 0, 0]) == [0x13, 0b0011] and jtag_rx_bits(0xA000, 3) == [1, 0, 1]
    assert jtag_pins_words(trst=True) == [0x20, 0b10] and jtag_pins_words(srst=True) == [0x20, 0b01]
    assert [swd_request(False, True, 0), swd_request(False, False, 0), swd_request(False, True, 4),
            swd_request(False, False, 8), swd_request(False, True, 0xC), swd_request(True, False, 0xC)] == \
        [0xA5, 0x81, 0x8D, 0xB1, 0xBD, 0xBB]
    assert swd_write_words(False, 8, 0x12345678) == [1 | (0xB1 << 1), 0x5678, 0x1234]
    assert swd_targetsel_words(0x01002927) == [0x333, 0x2927, 0x0100]
    assert len(swd_select_words()) == 20 and len(swd_dormant_wake_words()) == 32
    text = "Hello, World! (42)\n"
    assert ps2_keys(ps2_type_bytes(text)) == text
    assert ps2_rx(0x1C) == ("byte", 0x1C) and ps2_rx(0x400) == ("sent", True) and ps2_rx(0x401) == ("sent", False)
    e = ps2_mouse_decode(ps2_mouse_packet(-200, 127, right=True, dz=1) + ps2_mouse_packet(300, -4, dz=0), wheel=True)
    assert (e[0]["dx"], e[0]["dy"], e[0]["dz"], e[0]["right"]) == (-200, 127, 1, True) and e[1]["overflow"]
    kb = Ps2Keyboard()
    assert kb.command(0xFF) == [0xFA, 0xAA] and kb.command(0xF2) == [0xFA, 0xAB, 0x83] and kb.command(0x100) == [0xFE]
    kb.command(0xF3), kb.command(0x00), kb.key("a", True, now=10.0)
    assert kb.tick(10.0 + 0.25 + 3.5 * 8 * 0.00417) == [0x1C] * 4
    ms = Ps2Mouse()
    for c in (0xFF, 0xF3, 200, 0xF3, 100, 0xF3, 80):
        ms.command(c)
    assert ms.command(0xF2) == [0xFA, 3]
    itm = [0, 0, 0, 0, 0, 0x80, 0x01, 0x48, 0x01, 0x69, 0x0B, 0xEF, 0xBE, 0xAD, 0xDE, 0x50, 0x70, 0xD0, 0xC5, 0xC6, 0x04]
    pk, rest = itm_decode(itm)
    assert rest == [] and itm_text(pk) == "Hi" and pk[0] == {"kind": "sync"} and pk[-1] == {"kind": "lts", "tc": 1, "value": 0x12345}
    assert {"kind": "sw", "port": 1, "value": 0xDEADBEEF, "size": 4} in pk and {"kind": "overflow"} in pk
    print("pwdebug: word formats and codecs ok")
