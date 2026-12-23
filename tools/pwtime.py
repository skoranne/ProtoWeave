#!/usr/bin/env python3
"""Host side of the time code and heartbeat families on ProtoWeave (jx/pwc/protocols_time.jl):

  irig_b_tx / irig_b_rx   IRIG-B (DC level shift, B00x): `irig_b_frame` gives the 100 elements of one second,
                          `irig_b_words` packs them for the TX FIFO, `IrigDecoder` turns the RX FIFO words into times.
  heartbeat_rx            `heartbeat_interval` converts a reported interval to seconds.

The chip times the pulses; the time of day comes from the host (or goes to it). Formats: docs/TIMECODE.md.

    import time
    t = time.gmtime(); pw.push(sm, irig_b_words(irig_b_frame(t.tm_sec, t.tm_min, t.tm_hour, t.tm_yday, t.tm_year % 100))[0])

Command line: `pwtime.py selftest`; `pwtime.py decode words.json`.
"""
import json
import sys

P = 2


def irig_b_frame(second, minute, hour, day, year=None, control=0, sbs=True):
    """Elements 0 / 1 / 2 (position identifier) of one frame: BCD time of year, year (elements 50-58), 18 control
    bits (60-68, 70-78), straight binary seconds of the day (80-88, 90-97)."""
    assert 0 <= second <= 60 and 0 <= minute <= 59 and 0 <= hour <= 23 and 1 <= day <= 366
    e = [0] * 100

    def put(at, bits, v):
        for k in range(bits):
            e[at + k] = (v >> k) & 1
    put(1, 4, second % 10); put(6, 3, second // 10)
    put(10, 4, minute % 10); put(15, 3, minute // 10)
    put(20, 4, hour % 10); put(25, 2, hour // 10)
    put(30, 4, day % 10); put(35, 4, day // 10 % 10); put(40, 2, day // 100)
    if year is not None:
        put(50, 4, year % 10); put(55, 4, year // 10 % 10)
    put(60, 9, control & 0x1FF); put(70, 9, (control >> 9) & 0x1FF)
    if sbs:
        s = hour * 3600 + minute * 60 + second
        put(80, 9, s & 0x1FF); put(90, 8, (s >> 9) & 0xFF)
    for k in [0] + list(range(9, 100, 10)):
        e[k] = P
    return e


def irig_b_words(elements):
    """Elements -> (TX FIFO words: eight elements per word, the first in bits 1:0; the elements left over)."""
    n = len(elements) // 8
    return [sum(elements[8 * k + j] << (2 * j) for j in range(8)) for k in range(n)], elements[8 * n:]


class IrigDecoder:
    """RX FIFO words of irig_b_rx -> frames: dicts second, minute, hour, day, year, control, sbs, ok."""

    def __init__(self):
        self.buf = []

    def feed(self, words):
        self.buf += [w & 0xFFFF for w in words]
        w, out, k = self.buf, [], 0
        while k < len(w):
            if not w[k] & 0x8000:
                k += 1
                continue
            j = k + 1
            while j < len(w) and not w[j] & 0xC000 and j - k < 10:
                j += 1
            if j >= len(w) and j - k < 10:
                break
            g, e, ok = w[k:j], [0] * 100, j - k == 10
            for gi, x in enumerate(g):
                n = (x >> 10) & 15
                if n != (8 if gi == 0 else 9):
                    ok = False
                    continue
                base = 1 if gi == 0 else 10 * gi
                for m in range(n):
                    e[base + m] = (x >> (n - 1 - m)) & 1

            def get(at, bits):
                return sum(e[at + m] << m for m in range(bits))
            out.append(dict(second=get(1, 4) + 10 * get(6, 3), minute=get(10, 4) + 10 * get(15, 3),
                            hour=get(20, 4) + 10 * get(25, 2), day=get(30, 4) + 10 * get(35, 4) + 100 * get(40, 2),
                            year=get(50, 4) + 10 * get(55, 4), control=get(60, 9) | get(70, 9) << 9,
                            sbs=get(80, 9) | get(90, 8) << 9, ok=ok))
            k = j
        self.buf = w[k:]
        return out


def heartbeat_scale(clock_hz, timeout_ms):
    """(tick in seconds, timeout in ticks, ticks to add to a reported interval) of a heartbeat_rx channel."""
    T = int(min(50000, timeout_ms * 1e-3 * clock_hz // 4))
    q = round(clock_hz * timeout_ms * 1e-3 / (4 * T) * 256) / 256
    return 4 * q / clock_hz, T, 8 + 2 * (1 if T < 8192 else (3 if T & 0xFF else 2))


def heartbeat_interval(word, clock_hz, timeout_ms):
    tick, _, overhead = heartbeat_scale(clock_hz, timeout_ms)
    return (word + overhead) * tick


def selftest():
    e = irig_b_frame(37, 48, 19, 254, 99)
    assert e.count(P) == 11 and e[0] == P and e[99] == P and e[9] == P
    assert e[1:9] == [1, 1, 1, 0, 0, 1, 1, 0]                       # 37 s: units 7 = 1,1,1,0 ; index ; tens 3 = 1,1,0
    words, rest = irig_b_words(e)
    assert len(words) == 12 and len(rest) == 4 and words[0] & 3 == P
    # the groups as the chip reports them: first element in the highest bit, the count in bits 13:10
    groups = [e[1:9]] + [e[10 * g:10 * g + 9] for g in range(1, 10)]
    rx = [(0x8000 if i == 0 else 0) | len(g) << 10 | int("".join(map(str, g)), 2) for i, g in enumerate(groups)]
    d = IrigDecoder()
    fr = d.feed([0x1234 & 0x3FFF] + rx[:4]) + d.feed(rx[4:])
    assert len(fr) == 1 and fr[0] == dict(second=37, minute=48, hour=19, day=254, year=99, control=0,
                                           sbs=19 * 3600 + 48 * 60 + 37, ok=True), fr
    tick, T, ov = heartbeat_scale(50e6, 2500)
    assert T == 50000 and abs(tick - 50e-6) < 1e-12 and ov == 14
    print("pwtime selftest ok")


def main(argv):
    if not argv or argv[0] == "selftest":
        selftest()
    elif argv[0] == "decode":
        print(json.dumps(IrigDecoder().feed(json.load(open(argv[1])))))
    else:
        print(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
