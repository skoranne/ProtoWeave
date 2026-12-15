"""Host side of CAN 2.0A on ProtoWeave (protocols `can`, `can_tx`, `can_rx` of the protocol compiler, jx/pwc).

The state machines move bits; the host frames them: CRC-15, bit stuffing, the arbitration length (can_tx), and
destuffing / parsing / CRC check of the raw bits (can_rx). Same as PWC.can_tx_words / PWC.can_rx_decode in Julia.

    img = pw.load_image("out/image.json")
    tx, rx = pw.channel_sm(img, "can", "tx"), pw.channel_sm(img, "can", "rx")
    pw.push(tx, can_tx_words(0x123, b"\\x01\\x02"))
    result = pw.pop(tx, 1)[0]       # 1 ACKed, 2 no ACK, 3 arbitration lost, 4 bit error
    frames = can_rx_decode(words)   # words popped from the rx SM: [(id, rtr, data, crc_ok) or None]
"""


def crc15(bits):
    crc = 0
    for b in bits:
        nxt = b ^ ((crc >> 14) & 1)
        crc = (crc << 1) & 0x7FFF
        if nxt:
            crc ^= 0x4599
    return crc


def _bits(v, n):
    return [(v >> (n - 1 - k)) & 1 for k in range(n)]


def frame_bits(ident, data, rtr=False):
    """Unstuffed bits SOF .. CRC of a standard frame, and the number of arbitration bits (SOF, ID, RTR)."""
    assert 0 <= ident < 2048 and len(data) <= 8
    b = [0] + _bits(ident, 11) + [1 if rtr else 0, 0, 0] + _bits(len(data), 4)
    if not rtr:
        for x in data:
            b += _bits(x, 8)
    return b + _bits(crc15(b), 15), 13


def stuff(bits):
    out, pos, run, last = [], [], 0, -1
    for b in bits:
        out.append(b)
        pos.append(len(out))
        run = run + 1 if b == last else 1
        last = b
        if run == 5:
            out.append(1 - b)
            last, run = 1 - b, 1
    return out, pos


def can_tx_words(ident, data, rtr=False):
    """TX FIFO words for can_tx: N-1, N-A, then the stuffed bits MSB first, 16 per word."""
    f, arb = frame_bits(ident, data, rtr)
    s, pos = stuff(f)
    n, a = len(s), pos[arb - 1]
    words = [n - 1, n - a]
    for k in range(0, n, 16):
        v = 0
        for j in range(16):
            v = (v << 1) | (s[k + j] if k + j < n else 1)
        words.append(v)
    return words


def parse(raw):
    bits, run, last, need, k = [], 0, -1, 19, 0
    while k < len(raw) and len(bits) < need:
        b = raw[k]
        k += 1
        if run == 5:
            if b == last:
                return None                     # stuff error
            run, last = 1, b
            continue
        bits.append(b)
        run = run + 1 if b == last else 1
        last = b
        if len(bits) == 19:
            dlc = min(int("".join(map(str, bits[15:19])), 2), 8)
            need = 19 + (0 if bits[12] else 8 * dlc) + 15
    if len(bits) < need:
        return None
    val = lambda a, b: int("".join(map(str, bits[a:b])), 2) if b > a else 0
    rtr = bits[12] == 1
    dlc = min(val(15, 19), 8)
    data = b"" if rtr else bytes(val(19 + 8 * i, 27 + 8 * i) for i in range(dlc))
    return val(1, 12), rtr, data, crc15(bits[:-15]) == val(len(bits) - 15, len(bits))


def can_rx_decode(words):
    """Raw can_rx FIFO words (15 bits each, MSB first; 0x8000 ends a frame) -> list of parse() results."""
    frames, cur = [], []
    for w in words:
        if w & 0x8000:
            frames.append(parse(cur))
            cur = []
        else:
            cur += _bits(w & 0x7FFF, 15)
    return frames


def uart_check(word, data_bits, parity, msb_first=False):
    """A uart_rx FIFO word -> (data, parity ok)."""
    if parity == "none":
        return word & ((1 << data_bits) - 1), True
    d, p = ((word >> 1) & ((1 << data_bits) - 1), word & 1) if msb_first else \
        (word & ((1 << data_bits) - 1), (word >> data_bits) & 1)
    ones = bin(d).count("1") & 1
    want = {"even": ones, "odd": 1 - ones, "mark": 1, "space": 0}[parity]
    return d, p == want


if __name__ == "__main__":                      # self-check: round trip through the raw-bit format
    for ident, data in ((0x123, b"\x01\x02\x03"), (0x7FF, b""), (0, bytes(8))):
        w = can_tx_words(ident, data)
        s = []
        for x in w[2:]:
            s += _bits(x, 16)
        s = s[:w[0] + 1] + [1] * 10
        words = [int("".join(map(str, (s + [1] * 15)[k:k + 15])), 2) for k in range(0, len(s), 15)] + [0x8000]
        r = can_rx_decode(words)[0]
        assert r == (ident, False, data, True), r
    print("ok")
