#!/usr/bin/env python3
"""Host side of the financial protocols on ProtoWeave (protocol compiler families, jx/pwc/protocols_finance.jl):

  itch_moldudp64_rx  NASDAQ TotalView-ITCH 5.0 over MoldUDP64: the chip parses the packets, filters the messages by
                     type and Stock Locate and checks the sequence numbers; `itch_decode` turns its RX FIFO words
                     into events.
  ouch_soupbin_tx    NASDAQ OUCH 4.2 Enter Order over SoupBinTCP with a pre-trade risk gate: `ouch_order_words`
                     builds the TX FIFO words of an order, `OUCH_RESULTS` names the result word.

Also builders for test traffic: ITCH 5.0 messages (every type, with the specification's lengths), MoldUDP64
packets, OUCH 4.2 Enter Orders and SoupBinTCP packets. Formats: docs/FINANCE.md.

    from pwhost import ProtoWeave
    pw = ProtoWeave(xfer); img = pw.load_image("out/image.json")
    feed = pw.channel_sm(img, "feed", "rx"); orders = pw.channel_sm(img, "orders", "tx")
    dec = ItchDecoder()
    for ev in dec.feed(pw.pop(feed, n)): ...          # ("msg", bytes) / ("gap", expected, received) / ...
    pw.push(orders, ouch_order_words(ouch_enter(token="A1", side="B", shares=100, stock="AAPL", price=1500000)))
    print(OUCH_RESULTS[pw.pop(orders, 1)[0]])          # "sent", "max_shares", "throttle", "kill", ...

Command line: `pwfin.py decode words.json` (a JSON list of FIFO words) prints the events as JSON;
`pwfin.py order --token A1 --side B --shares 100 --stock AAPL --price 1500000` prints the 25 TX FIFO words;
`pwfin.py selftest` checks the builders and codecs against fixed vectors.
"""
import json
import random
import struct
import sys

MARK_GAP, MARK_EOS, MARK_FRAMING = 1, 2, 3
OUCH_RESULTS = {1: "sent", 2: "max_shares", 3: "throttle", 4: "kill", 5: "not_enter_order"}

# ITCH 5.0: type -> field sizes after the common header (type 1, locate 2, tracking 2, timestamp 6)
ITCH_BODY = {
    "S": [1], "R": [8, 1, 1, 4, 1, 1, 2, 1, 1, 1, 1, 1, 4, 1], "H": [8, 1, 1, 4], "Y": [8, 1], "L": [4, 8, 1, 1, 1],
    "V": [8, 8, 8], "W": [1], "K": [8, 4, 1, 4], "J": [8, 4, 4, 4, 4], "h": [8, 1, 1], "A": [8, 1, 4, 8, 4],
    "F": [8, 1, 4, 8, 4, 4], "E": [8, 4, 8], "C": [8, 4, 8, 1, 4], "X": [8, 4], "D": [8], "U": [8, 8, 4, 4],
    "P": [8, 1, 4, 8, 4, 8], "Q": [8, 8, 4, 8, 1], "B": [8], "I": [8, 8, 1, 8, 4, 4, 4, 1, 1], "N": [8, 1],
    "O": [8, 1, 4, 4, 4, 8, 4, 4]}
ITCH_LEN = {t: 11 + sum(f) for t, f in ITCH_BODY.items()}


# ------------------------------------------------------------------------------------------------ ITCH / MoldUDP64
def itch_msg(t, locate=0, tracking=0, ts=0, body=None, rng=None):
    """An ITCH 5.0 message of type t; `body` (bytes after the 11-byte header) or random fields."""
    if body is None:
        rng = rng or random.Random(0)
        body = bytes(rng.randrange(256) for _ in range(ITCH_LEN[t] - 11))
    assert len(body) == ITCH_LEN[t] - 11, f"{t}: body is {ITCH_LEN[t] - 11} bytes"
    return t.encode() + struct.pack(">HH", locate, tracking) + ts.to_bytes(6, "big") + body


def mold_packet(session, seq, msgs, count=None):
    """MoldUDP64 packet: Session (10), SequenceNumber (u64), MessageCount (u16, 0xFFFF end of session), blocks."""
    s = session.encode() if isinstance(session, str) else session
    assert len(s) == 10
    p = s + struct.pack(">QH", seq, len(msgs) if count is None else count)
    for m in msgs:
        p += struct.pack(">H", len(m)) + m
    return p


class ItchDecoder:
    """Streaming decoder of the itch_moldudp64_rx RX FIFO: feed() any number of words, get the complete events."""

    def __init__(self):
        self.buf = []

    def feed(self, words):
        self.buf += [w & 0xFFFF for w in words]
        ev, k, w = [], 0, self.buf
        while k < len(w):
            h = w[k]
            if h & 0x8000:
                code = h & 0x7FFF
                need = 4 if code == MARK_GAP else 2 if code == MARK_EOS else 0
                if k + need >= len(w):
                    break
                v = lambda i: (w[k + i] << 16) | w[k + i + 1]
                if code == MARK_GAP:
                    ev.append(("gap", v(1), v(3)))
                elif code == MARK_EOS:
                    ev.append(("eos", v(1)))
                elif code == MARK_FRAMING:
                    ev.append(("framing",))
                else:
                    ev.append(("unknown", h))
                k += need + 1
            else:
                n = (h + 1) // 2
                if k + n >= len(w):
                    break
                b = b"".join(struct.pack(">H", x) for x in w[k + 1:k + 1 + n])
                ev.append(("msg", b[:h]))
                k += n + 1
        self.buf = w[k:]
        return ev


def itch_decode(words):
    return ItchDecoder().feed(words)


def itch_fields(m):
    """The common header of an ITCH message: (type, locate, tracking, timestamp ns)."""
    return chr(m[0]), struct.unpack(">H", m[1:3])[0], struct.unpack(">H", m[3:5])[0], int.from_bytes(m[5:11], "big")


# ------------------------------------------------------------------------------------------------ OUCH / SoupBinTCP
def _alpha(s, n):
    b = s.encode() if isinstance(s, str) else bytes(s)
    assert len(b) <= n
    return b.ljust(n, b" ")


def ouch_enter(token="ORD1", side="B", shares=100, stock="AAPL", price=1500000, tif=99998, firm="PWVE",
               display="Y", capacity="A", ise="N", minqty=0, cross="N", customer="R"):
    """OUCH 4.2 Enter Order, 49 bytes."""
    m = (b"O" + _alpha(token, 14) + side.encode() + struct.pack(">I", shares) + _alpha(stock, 8) +
         struct.pack(">II", price, tif) + _alpha(firm, 4) + (display + capacity + ise).encode() +
         struct.pack(">I", minqty) + (cross + customer).encode())
    assert len(m) == 49
    return m


def ouch_order_words(msg):
    """The 25 TX FIFO words of ouch_soupbin_tx for a 49-byte Enter Order: shares (hi, lo), bytes 0-15, 20-48."""
    assert len(msg) == 49
    sh = struct.unpack(">I", msg[16:20])[0]
    b = msg[:16] + msg[20:] + b"\0"
    return [sh >> 16, sh & 0xFFFF] + [(b[i] << 8) | b[i + 1] for i in range(0, len(b), 2)]


def soup_unsequenced(payload):
    """SoupBinTCP Unsequenced Data packet: u16 length (payload + 1), 'U', payload. What the chip puts on the wire."""
    return struct.pack(">H", len(payload) + 1) + b"U" + payload


# ------------------------------------------------------------------------------------------------ command line
def selftest():
    assert ITCH_LEN == {"S": 12, "R": 39, "H": 25, "Y": 20, "L": 26, "V": 35, "W": 12, "K": 28, "J": 35, "h": 21,
                        "A": 36, "F": 40, "E": 31, "C": 36, "X": 23, "D": 19, "U": 35, "P": 44, "Q": 40, "B": 19,
                        "I": 50, "N": 20, "O": 48}
    a = itch_msg("A", locate=0x1234, tracking=7, ts=1, body=bytes(25))
    assert itch_fields(a) == ("A", 0x1234, 7, 1)
    words = [36] + [(a[i] << 8) | (a[i + 1] if i + 1 < 36 else 0) for i in range(0, 36, 2)]
    words += [0x8001, 0, 5, 0, 9, 0x8002, 0, 14, 0x8003]
    d = ItchDecoder()
    ev = d.feed(words[:7]) + d.feed(words[7:])
    assert ev == [("msg", a), ("gap", 5, 9), ("eos", 14), ("framing",)], ev
    o = ouch_enter(token="T1", shares=0x12345678)
    w = ouch_order_words(o)
    assert len(w) == 25 and w[0] == 0x1234 and w[1] == 0x5678 and w[2] == 0x4F54
    assert soup_unsequenced(o)[:3] == b"\x00\x32U"
    p = mold_packet("SESSION001", 1, [a])
    assert len(p) == 20 + 2 + 36
    print("pwfin selftest ok")


def main(argv):
    if not argv or argv[0] == "selftest":
        selftest()
    elif argv[0] == "decode":
        words = json.load(open(argv[1])) if len(argv) > 1 else json.load(sys.stdin)
        out = []
        for e in itch_decode(words):
            out.append([e[0]] + [x.hex() if isinstance(x, bytes) else x for x in e[1:]])
        print(json.dumps(out))
    elif argv[0] == "order":
        import argparse
        ap = argparse.ArgumentParser()
        for k, v in (("token", "ORD1"), ("side", "B"), ("stock", "AAPL"), ("firm", "PWVE")):
            ap.add_argument("--" + k, default=v)
        for k, v in (("shares", 100), ("price", 1500000), ("tif", 99998), ("minqty", 0)):
            ap.add_argument("--" + k, type=int, default=v)
        a = ap.parse_args(argv[1:])
        m = ouch_enter(token=a.token, side=a.side, shares=a.shares, stock=a.stock, price=a.price, tif=a.tif,
                       firm=a.firm, minqty=a.minqty)
        print(json.dumps(ouch_order_words(m)))
    else:
        print(__doc__)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
