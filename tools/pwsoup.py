#!/usr/bin/env python3
"""Host side of SoupBinTCP on ProtoWeave (protocol compiler families soupbin_rx and soupbin_tx,
jx/pwc/protocols_soup.jl).

soupbin_rx frames the stream, absorbs server heartbeats and reports silence; soupbin_tx sends the host's packets
and the client heartbeat. Here: the packet builders (login request, logout, unsequenced data) and the decoder of
the RX FIFO words. TCP is the host's: the chip sees the stream as bytes on pins. Formats: docs/FIX.md.

Command line: `pwsoup.py selftest`; `pwsoup.py decode words.json [head]`.
"""
import json
import sys

MARK_FRAMING, MARK_SILENCE = 0x8004, 0x8006


def soup_packet(type_, payload=b""):
    """Two-byte big-endian length of (type + payload), the type character, the payload."""
    assert len(payload) + 1 <= 0xFFFF
    return (len(payload) + 1).to_bytes(2, "big") + type_.encode() + bytes(payload)


def soup_tx_words(pkt):
    return list(pkt) + [0x8000]


def soup_login_request(username, password, session="", sequence=0):
    """'L': username (6), password (10), requested session (10, blank = current), requested sequence number (20)."""
    assert len(username) <= 6 and len(password) <= 10 and len(session) <= 10
    return soup_packet("L", (username.ljust(6) + password.ljust(10) + session.ljust(10) + str(sequence).rjust(20)).encode())


def soup_login_accepted(payload):
    return payload[:10].decode().strip(), int(payload[10:30].decode())


class SoupRxDecoder:
    """RX FIFO words of soupbin_rx -> events ("packet", type, length, payload) / ("silence",) / ("framing",).
    `head`: the channel's head parameter (None = the whole payload is forwarded)."""

    def __init__(self, head=None):
        self.head, self.buf = head, []

    def feed(self, words):
        self.buf += [w & 0xFFFF for w in words]
        out, w, k = [], self.buf, 0
        while k < len(w):
            h = w[k]
            if h == MARK_SILENCE:
                out.append(("silence",)); k += 1
            elif h == MARK_FRAMING:
                out.append(("framing",)); k += 1
            elif h & 0xFF00 == 0x8100:
                if k + 1 >= len(w):
                    break
                n = w[k + 1] if self.head is None else min(w[k + 1], self.head)
                if k + 2 + n > len(w):
                    break
                out.append(("packet", chr(h & 0xFF), w[k + 1], bytes(x & 0xFF for x in w[k + 2:k + 2 + n])))
                k += 2 + n
            else:
                raise ValueError(f"word {k} (0x{h:04x}) is not a packet header")
        self.buf = w[k:]
        return out


def selftest():
    assert soup_packet("R") == b"\x00\x01R" and soup_packet("U", b"ab") == b"\x00\x03Uab"
    lg = soup_login_request("USER01", "secret", sequence=1)
    assert len(lg) == 49 and lg[:3] == b"\x00\x2fL" and lg[3:9] == b"USER01" and lg[-20:] == b"1".rjust(20)
    d = SoupRxDecoder()
    acc = ("S1".rjust(10) + "7".rjust(20)).encode()
    words = [0x8100 | ord("A"), 30] + list(acc) + [0x8100 | ord("S"), 2, 9, 8, MARK_SILENCE, 0x8100 | ord("Z"), 0]
    ev = d.feed(words[:20]) + d.feed(words[20:])
    assert ev == [("packet", "A", 30, acc), ("packet", "S", 2, b"\x09\x08"), ("silence",), ("packet", "Z", 0, b"")], ev
    assert soup_login_accepted(ev[0][3]) == ("S1", 7)
    assert SoupRxDecoder(head=1).feed([0x8100 | ord("S"), 36, 5]) == [("packet", "S", 36, b"\x05")]
    print("pwsoup selftest ok")


def main(argv):
    if not argv or argv[0] == "selftest":
        selftest()
    elif argv[0] == "decode":
        words = json.load(open(argv[1]))
        ev = SoupRxDecoder(int(argv[2]) if len(argv) > 2 else None).feed(words)
        print(json.dumps([[x.hex() if isinstance(x, bytes) else x for x in e] for e in ev]))
    else:
        print(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
