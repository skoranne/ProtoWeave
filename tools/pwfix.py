#!/usr/bin/env python3
"""Host side of FIX (tag=value) on ProtoWeave (protocol compiler families fix_rx and fix_tx, jx/pwc/protocols_fix.jl).

The chip does the per-byte work of the wire format: fix_rx checks BodyLength and CheckSum of every message and
reports MsgType, MsgSeqNum and chosen tags; fix_tx appends the CheckSum trailer. The session layer is here:
`FixSession` (Logon, Heartbeat, TestRequest, ResendRequest, SequenceReset, Logout, sequence numbers).
TCP is the host's: the chip sees the messages as bytes on pins. Formats: docs/FIX.md.

    from pwhost import ProtoWeave
    pw = ProtoWeave(xfer); img = pw.load_image("out/image.json")
    rx = pw.channel_sm(img, "in", "rx"); tx = pw.channel_sm(img, "out", "tx")
    s = FixSession("PWEAVE", "BROKER"); dec = FixRxDecoder()
    for frame in s.logon(): pw.push(tx, fix_tx_words(frame))
    for m in dec.feed(pw.pop(rx, n)):
        for frame in s.receive(m): pw.push(tx, fix_tx_words(frame))

Command line: `pwfix.py selftest`; `pwfix.py decode words.json` prints the messages of a list of RX FIFO words.
"""
import json
import sys

SOH = 1
MARK_TYPE, MARK_SEQ, MARK_FRAMING, MARK_TAG, MARK_END = 1, 2, 4, 5, 0x10


def fix_frame(fields, begin_string="FIX.4.4"):
    """[(tag, value), ...] after BeginString and BodyLength -> the message up to the SOH before the trailer."""
    body = b"".join(f"{t}={v}".encode() + b"\x01" for t, v in fields)
    return f"8={begin_string}".encode() + b"\x01" + f"9={len(body)}".encode() + b"\x01" + body


def fix_trailer(frame):
    """What fix_tx appends: 10=ddd SOH, the sum of the bytes modulo 256 as three digits."""
    return b"10=%03d\x01" % (sum(frame) % 256)


def fix_tx_words(frame):
    return list(frame) + [0x8000]


def fix_check(msg):
    """A whole message (with trailer) -> (checksum_ok, bodylength_ok, [(tag, value), ...]); what fix_rx computes."""
    fields, starts, i = [], [], 0
    while i < len(msg):
        j = msg.index(b"\x01", i)
        t, v = msg[i:j].split(b"=", 1)
        fields.append((int(t), v.decode("latin-1"))); starts.append(i); i = j + 1
    body0 = starts[2] if len(starts) > 2 else len(msg)
    ck = sum(msg[:starts[-1]]) % 256
    return (fields[-1][0] == 10 and int(fields[-1][1]) == ck,
            fields[1][0] == 9 and int(fields[1][1]) == starts[-1] - body0, fields)


class FixRxDecoder:
    """RX FIFO words of fix_rx -> messages: dicts with msgtype, seq (MsgSeqNum mod 65536), tags, checksum_ok,
    bodylength_ok, cut (the message before it was cut short by SOP). Feed the words as they arrive."""

    def __init__(self):
        self.buf = []
        self._new()

    def _new(self):
        self.mt, self.sq, self.tags, self.cut = None, None, {}, False

    def feed(self, words):
        self.buf += [w & 0xFFFF for w in words]
        out, w, k = [], self.buf, 0
        while k < len(w):
            h = w[k]
            assert h & 0x8000, f"word {k} (0x{h:04x}) is not a marker"
            code = h & 0x7FFF
            if code in (MARK_TYPE, MARK_SEQ):
                if k + 1 >= len(w):
                    break
                v = w[k + 1]
                if code == MARK_TYPE:
                    self.mt = bytes(b for b in (v >> 8, v & 0xFF) if b).decode("latin-1")
                else:
                    self.sq = v
                k += 2
            elif code == MARK_TAG:
                j = k + 2
                while j < len(w) and not w[j] & 0x8000:
                    j += 1
                if k + 1 >= len(w) or j >= len(w):
                    break
                self.tags[w[k + 1]] = bytes(x & 0xFF for x in w[k + 2:j]).decode("latin-1")
                k = j
            elif code == MARK_FRAMING:
                self._new(); self.cut = True; k += 1
            elif code & 0x7FF0 == MARK_END:
                out.append(dict(msgtype=self.mt, seq=self.sq, tags=self.tags, checksum_ok=bool(code & 1),
                                bodylength_ok=bool(code & 2), cut=self.cut))
                self._new(); k += 1
            else:
                raise ValueError(f"unknown marker 0x{h:04x}")
        self.buf = w[k:]
        return out


def full_seq(low, expected):
    """The full MsgSeqNum from its low 16 bits: the value nearest the expected one."""
    base = expected - expected % 65536 + low
    return min((base - 65536, base, base + 65536), key=lambda v: abs(v - expected))


class FixSession:
    """FIX 4.4 session layer (see PWC.FixSession in jx/pwc/protocols_fix.jl for the rules; the two are the same)."""

    def __init__(self, sender, target, heartbeat_s=30, clock=lambda: "20270101-00:00:00.000"):
        self.sender, self.target, self.heartbeat_s, self.clock = sender, target, heartbeat_s, clock
        self.next_out, self.expect_in, self.logged_on, self.logout_sent, self.app = 1, 1, False, False, []

    def send(self, msgtype, fields=(), seq=None, extra_header=()):
        n = self.next_out if seq is None else seq
        if seq is None:
            self.next_out += 1
        hdr = [(35, msgtype), (49, self.sender), (56, self.target), (34, n), (52, self.clock())]
        return fix_frame(hdr + list(extra_header) + list(fields))

    def logon(self):
        return [self.send("A", [(98, 0), (108, self.heartbeat_s)])]

    def heartbeat(self):
        return [self.send("0")]

    def test_request(self, ident):
        return [self.send("1", [(112, ident)])]

    def receive(self, m):
        out = []
        if not (m["checksum_ok"] and m["bodylength_ok"]) or m["msgtype"] is None or m["seq"] is None:
            return out
        seq, t, tags = full_seq(m["seq"], self.expect_in), m["msgtype"], m["tags"]
        if t == "4":
            new = tags.get(36, "")
            if new.isdigit() and int(new) > self.expect_in:
                self.expect_in = int(new)
            return out
        if seq > self.expect_in:
            if t == "A" and not self.logged_on:
                self.logged_on = True
                out += self.logon()
            out.append(self.send("2", [(7, self.expect_in), (16, 0)]))
            return out
        if seq < self.expect_in:
            if tags.get(43, "N") != "Y":
                self.logout_sent = True
                out.append(self.send("5", [(58, f"MsgSeqNum too low, expecting {self.expect_in} but received {seq}")]))
            return out
        self.expect_in += 1
        if t == "A":
            if not self.logged_on:
                out += self.logon()
            self.logged_on = True
        elif t == "0":
            pass
        elif t == "1":
            out.append(self.send("0", [(112, tags.get(112, ""))]))
        elif t == "2":
            frm = int(tags[7]) if tags.get(7, "").isdigit() else self.next_out
            out.append(self.send("4", [(123, "Y"), (36, self.next_out)], seq=frm,
                                 extra_header=[(43, "Y"), (122, self.clock())]))
        elif t == "5":
            if not self.logout_sent:
                out.append(self.send("5"))
            self.logged_on = False
        else:
            self.app.append(m)
        return out


def selftest():
    # BodyLength counts 35=0| 49=A| 56=B| 34=1| 52=...| = 5 + 5 + 5 + 5 + 25 bytes
    f = fix_frame([(35, "0"), (49, "A"), (56, "B"), (34, 1), (52, "20270104-09:30:00.000")])
    msg = f + fix_trailer(f)
    assert f.startswith(b"8=FIX.4.4\x019=45\x0135=0\x01"), f
    assert fix_check(msg)[:2] == (True, True)
    assert fix_check(msg[:-3] + b"99\x01")[0] is False
    words = [0x8001, ord("A"), 0x8002, 1, 0x8013, 0x8001, ord("1"), 0x8002, 2, 0x8005, 112, ord("T"), ord("7"), 0x8013]
    d = FixRxDecoder()
    ms = d.feed(words[:11]) + d.feed(words[11:])
    assert [m["msgtype"] for m in ms] == ["A", "1"] and ms[1]["tags"] == {112: "T7"} and not d.buf
    s = FixSession("PWEAVE", "BROKER")
    out = s.receive(ms[0]) + s.receive(ms[1])
    fs = [dict(fix_check(o + fix_trailer(o))[2]) for o in out]
    assert [x[35] for x in fs] == ["A", "0"] and fs[1][112] == "T7" and fs[1][34] == "2" and s.logged_on
    gap = s.receive(dict(msgtype="D", seq=9, tags={}, checksum_ok=True, bodylength_ok=True, cut=False))
    assert dict(fix_check(gap[0] + fix_trailer(gap[0]))[2])[7] == "3"
    assert full_seq(2, 65535) == 65538 and full_seq(65535, 65538) == 65535
    print("pwfix selftest ok")


def main(argv):
    if not argv or argv[0] == "selftest":
        selftest()
    elif argv[0] == "decode":
        words = json.load(open(argv[1])) if len(argv) > 1 else json.load(sys.stdin)
        print(json.dumps(FixRxDecoder().feed(words)))
    else:
        print(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
