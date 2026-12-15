"""Host-side helpers for programs/usb_ls_dev.pws, the USB low-speed device that runs on one ProtoWeave state machine.

The state machine handles everything with a deadline (bit level, CRC16, ACK / NAK / IN replies). The host software
does the rest: it decodes the RX FIFO stream into packets with `RxParser`, answers requests and stages the next IN
reply with `in_reply_words` / `stage_in_reply`.

RX FIFO words (bit 0 is a tag):
  tag 0  15 received bits in [15:1], oldest in bit 1 (PID first, LSB first, stuff bits removed)
  tag 1  end of packet: [15:4] Y (packet bits = 8 + 4095 - Y), bit 1 CRC16 good, bit 2 bit-stuff error; the word
         before it holds the last (packet bits mod 15) bits, top aligned
TX FIFO: header [7:0] PID (DATA0 0xC3 / DATA1 0x4B), [15:8] 8*n-1 (n = 1..8 bytes) or 0 for a zero-length packet,
         then the data, two bytes per word, low byte first.
"""

PID_OUT, PID_IN, PID_SOF, PID_SETUP = 0xE1, 0x69, 0xA5, 0x2D
PID_DATA0, PID_DATA1 = 0xC3, 0x4B
PID_ACK, PID_NAK, PID_STALL = 0xD2, 0x5A, 0x1E


def crc16(data):
    """USB CRC16 as transmitted (complemented; append low byte first)."""
    crc = 0xFFFF
    for b in data:
        for k in range(8):
            fb = (crc ^ (b >> k)) & 1
            crc = (crc >> 1) ^ (0xA001 if fb else 0)
    return ~crc & 0xFFFF


def crc5(v11):
    """USB CRC5 of an 11-bit token field (address | endpoint << 7), as transmitted."""
    crc = 0x1F
    for k in range(11):
        fb = (crc ^ (v11 >> k)) & 1
        crc = (crc >> 1) ^ (0x14 if fb else 0)
    return ~crc & 0x1F


def token(pid, addr, endp):
    v = addr | (endp << 7)
    f = v | (crc5(v) << 11)
    return bytes([pid, f & 0xFF, f >> 8])


def data_packet(pid, payload):
    c = crc16(payload)
    return bytes([pid]) + bytes(payload) + bytes([c & 0xFF, c >> 8])


def in_reply_words(pid, payload):
    """(header word, data words) for an IN reply of up to 8 bytes."""
    n = len(payload)
    if n > 8:
        raise ValueError("low-speed packets carry at most 8 bytes")
    header = pid | ((8 * n - 1) << 8 if n else 0)
    words = [payload[i] | ((payload[i + 1] << 8) if i + 1 < n else 0) for i in range(0, n, 2)]
    return header, words


def stage_in_reply(pw, sm, pid, payload, timeout=10000):
    """Stage the reply to the next IN token (pw: pwhost.ProtoWeave). The header goes first; the state machine moves
    it into OSR, which frees the four FIFO words for the data."""
    header, words = in_reply_words(pid, payload)
    pw.push(sm, [header])
    for _ in range(timeout):
        if pw.tx_level(sm) == 0:
            break
    else:
        raise TimeoutError("header not taken (is an earlier reply still staged?)")
    if words:
        pw.push(sm, words)


class RxParser:
    """Feed RX FIFO words, get packets: dicts with bytes (PID first), crc_ok (meaningful for DATA packets) and
    error (bit-stuff error or a length that is not whole bytes)."""

    def __init__(self):
        self.cur = []

    def feed(self, words):
        out = []
        for w in words:
            if not w & 1:
                self.cur.append(w)
                continue
            nbits = 8 + 4095 - ((w >> 4) & 0xFFF)
            full, rem = self.cur[:-1], (self.cur[-1] if self.cur else 0)
            self.cur = []
            r = nbits - 15 * len(full)
            bits = [(x >> k) & 1 for x in full for k in range(1, 16)]
            ok = not (w & 4) and 0 <= r <= 14 and nbits % 8 == 0
            if ok:
                bits += [(rem >> k) & 1 for k in range(16 - r, 16)]
                data = bytes(sum(bits[8 * i + j] << j for j in range(8)) for i in range(nbits // 8))
            else:
                data = b""
            out.append({"bytes": data, "crc_ok": bool(w & 2), "error": not ok})
        return out
