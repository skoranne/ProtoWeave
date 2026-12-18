#!/usr/bin/env python3
"""Host side of the LIN, DMX512, MIDI and 1-Wire protocol-compiler families (jx/pwc/protocols_serial2.jl).

The same codecs as jx/pwc/host_serial2.jl (PWC.lin_*, dmx_*, midi_*, ow_*), for a Python host driving the chip
through tools/pwhost.py:

    pw = ProtoWeave(xfer); img = pw.load_image("out/image.json")
    tx, rx = pw.channel_sm(img, "bus", "tx"), pw.channel_sm(img, "bus", "rx")
    pw.push(tx, lin_frame_words(0x10, [1, 2, 3]))          # LIN commander publishes a frame

    python3 tools/pwserial2.py --selftest
"""
import sys

# ------------------------------------------------------------------------------------------------------- LIN


def lin_pid(fid):
    """Protected identifier: ID[5:0], P0 = ID0^ID1^ID2^ID4 (bit 6), P1 = !(ID1^ID3^ID4^ID5) (bit 7)."""
    b = [(fid >> k) & 1 for k in range(6)]
    return (fid & 0x3F) | ((b[0] ^ b[1] ^ b[2] ^ b[4]) << 6) | ((1 ^ b[1] ^ b[3] ^ b[4] ^ b[5]) << 7)


def lin_checksum(data, fid=None, enhanced=True):
    """Inverted 8-bit sum with carry over the data (classic) or PID + data (enhanced; IDs 60-63 always classic)."""
    s = lin_pid(fid) if (enhanced and fid is not None and (fid & 0x3F) < 60) else 0
    for b in data:
        s += b
        if s >= 256:
            s -= 255
    return (~s) & 0xFF


def lin_header_words(fid, pid=None):
    return [0x100 | 0x55, (lin_pid(fid) if pid is None else pid) & 0xFF]


def lin_frame_words(fid, data, enhanced=True):
    return lin_header_words(fid) + list(data) + [lin_checksum(data, fid, enhanced)]


def lin_response_words(fid, data, enhanced=True):
    w = list(data) + [lin_checksum(data, fid, enhanced)]
    w[0] |= 0x200
    return w


def lin_frames(words):
    """Split lin RX words at the breaks (0x100)."""
    fr = []
    for w in words:
        if w == 0x100:
            fr.append([])
        elif fr:
            fr[-1].append(w)
    return fr


def lin_check(f, n, enhanced=True):
    """Frame words [sync, PID, n data, checksum] -> dict(id, sync_ok, parity_ok, data, checksum_ok)."""
    if len(f) < n + 3 or any(w > 0xFF for w in f[:n + 3]):
        return dict(id=-1, sync_ok=False, parity_ok=False, data=b"", checksum_ok=False)
    fid = f[1] & 0x3F
    data = bytes(f[2:2 + n])
    return dict(id=fid, sync_ok=f[0] == 0x55, parity_ok=lin_pid(fid) == f[1], data=data,
                checksum_ok=lin_checksum(data, fid, enhanced) == f[2 + n])

# ------------------------------------------------------------------------------------------------------- DMX


def dmx_tx_words(start_code, slots):
    """n (start code + slots, 1..513), then the bytes two per word, low byte first."""
    b = bytes([start_code]) + bytes(slots)
    if not 1 <= len(b) <= 513:
        raise ValueError("DMX: at most 512 slots")
    return [len(b)] + [b[k] | ((b[k + 1] << 8) if k + 1 < len(b) else 0) for k in range(0, len(b), 2)]


def dmx_packets(words):
    """dmx_rx words -> [dict(start_code, slots, framing_errors)] per break."""
    out = []
    for w in words:
        if w == 0x100:
            out.append(dict(start_code=-1, slots=bytearray(), framing_errors=0))
        elif out:
            p = out[-1]
            if w > 0xFF:
                p["framing_errors"] += 1
            if p["start_code"] < 0:
                p["start_code"] = w & 0xFF
            else:
                p["slots"].append(w & 0xFF)
    return out

# ------------------------------------------------------------------------------------------------------ MIDI


def midi_len(s):
    if s < 0xF0:
        return 1 if (s & 0xE0) == 0xC0 else 2
    return 1 if s in (0xF1, 0xF3) else 2 if s == 0xF2 else 0


class MidiParser:
    """MIDI 1.0 byte stream -> messages (status, bytes): running status, real time anywhere, SysEx as (0xF0, payload)."""

    def __init__(self):
        self.running = 0
        self.status = 0
        self.data = []
        self.sysex = False
        self.stray = 0

    def feed(self, b):
        out = []
        if b >= 0xF8:
            return [(b, b"")]
        if b >= 0x80:
            if self.sysex:
                out.append((0xF0, bytes(self.data)))
                self.sysex = False
                self.data = []
                if b == 0xF7:
                    return out
            self.data = []
            if b == 0xF0:
                self.sysex, self.running, self.status = True, 0, 0
            elif b >= 0xF0:
                self.running = 0
                if b == 0xF7:
                    self.status = 0
                elif midi_len(b) == 0:
                    out.append((b, b""))
                    self.status = 0
                else:
                    self.status = b
            else:
                self.running = self.status = b
            return out
        if self.sysex:
            self.data.append(b)
            return out
        if self.status == 0:
            if self.running == 0:
                self.stray += 1
                return out
            self.status = self.running
        self.data.append(b)
        if len(self.data) == midi_len(self.status):
            out.append((self.status, bytes(self.data)))
            self.data = []
            self.status = 0
        return out


def midi_messages(stream):
    p = MidiParser()
    out = []
    for b in stream:
        out += p.feed(b & 0xFF)
    return out


def midi_bytes(msgs, running_status=True):
    out = bytearray()
    run = 0
    for s, d in msgs:
        if s == 0xF0:
            out += bytes([0xF0]) + bytes(d) + bytes([0xF7])
            run = 0
        elif s >= 0xF8:
            out.append(s)
        else:
            if not (running_status and s < 0xF0 and s == run):
                out.append(s)
            run = s if s < 0xF0 else 0
            out += bytes(d)
    return bytes(out)

# ---------------------------------------------------------------------------------------------------- 1-Wire


def ow_reset(overdrive=False):
    return 0x8000 | (0x1000 if overdrive else 0)


def ow_bits(bits, n, read=True, overdrive=False):
    return (bits & ((1 << n) - 1)) | ((n - 1) << 8) | (0x800 if read else 0) | (0x1000 if overdrive else 0)


def ow_write(byte, overdrive=False):
    return ow_bits(byte, 8, read=False, overdrive=overdrive)


def ow_read(overdrive=False):
    return ow_bits(0xFF, 8, read=True, overdrive=overdrive)


def ow_rx_bits(w, n):
    return (w >> (16 - n)) & ((1 << n) - 1)


def ow_crc8(data):
    """Dallas / Maxim CRC-8 (x^8 + x^5 + x^4 + 1, reflected 0x8C, init 0)."""
    c = 0
    for b in data:
        for _ in range(8):
            mix = (c ^ b) & 1
            c >>= 1
            b >>= 1
            if mix:
                c ^= 0x8C
    return c


def ow_search(touch, overdrive=False):
    """SEARCH ROM over single slots (Maxim AN187). touch(cmds) -> RX words of the reset / read commands."""
    roms, rom, last = [], [0] * 64, 0
    while True:
        if touch([ow_reset(overdrive)])[0] != 1:
            return roms
        touch([ow_write(0xF0, overdrive)])
        lastzero = 0
        for b in range(1, 65):
            r = ow_rx_bits(touch([ow_bits(0b11, 2, True, overdrive)])[0], 2)
            idb, cmp = r & 1, r >> 1
            if idb == 1 and cmp == 1:
                return roms
            if idb != cmp:
                d = idb
            else:
                d = rom[b - 1] if b < last else 1 if b == last else 0
                if d == 0:
                    lastzero = b
            rom[b - 1] = d
            touch([ow_bits(d, 1, False, overdrive)])
        roms.append(bytes(sum(rom[8 * k + j] << j for j in range(8)) for k in range(8)))
        last = lastzero
        if last == 0:
            return roms


def _selftest():
    assert lin_pid(0x3C) == 0x3C and lin_pid(0x3D) == 0x7D and lin_pid(0x10) == 0x50
    assert lin_checksum([0x4A, 0x55, 0x93, 0xE5], 0x3C) == 0xE6         # LIN 2.2A classic example
    f = lin_frame_words(0x10, [1, 2, 3])
    r = lin_check(f[:], 3)
    assert r["checksum_ok"] is False                                   # the header word still has the break flag
    r = lin_check([0x55] + f[1:], 3)
    assert r["checksum_ok"] and r["parity_ok"] and r["id"] == 0x10
    assert dmx_tx_words(0, [1, 2]) == [3, 0x0100, 0x02]
    p = dmx_packets([0x100, 0, 7, 8, 0x100, 0xCC, 0x201])
    assert p[0]["slots"] == bytearray([7, 8]) and p[1]["start_code"] == 0xCC and p[1]["framing_errors"] == 1
    msgs = [(0x90, bytes([60, 100])), (0x90, bytes([62, 0])), (0xF8, b""), (0xC0, bytes([5])), (0xF0, bytes([1, 2]))]
    enc = midi_bytes(msgs)
    assert enc == bytes([0x90, 60, 100, 62, 0, 0xF8, 0xC0, 5, 0xF0, 1, 2, 0xF7])
    assert midi_messages(enc) == msgs
    assert ow_crc8([0x02, 0x1C, 0xB8, 0x01, 0, 0, 0]) == 0xA2
    assert ow_rx_bits(ow_bits(0b101, 3) | (0b101 << 13), 3) == 0b101
    print("pwserial2 selftest ok")


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        _selftest()
    else:
        print(__doc__)
