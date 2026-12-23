# SPDX-License-Identifier: Apache-2.0
"""Host side of the ProtoWeave radio mode (silicon 4.8, docs/RADIO.md): the register values of a link, and tuning
the ring oscillator against the chip's clock. Independent of the transport, like pwhost.

    pw = pwhost.ProtoWeave(xfer)
    tune, hz = pwradio.tune(pw, 13.56e6)                   # once per chip (and again if it warms up a lot)
    pw.load(rx_program, 1, start=False)
    for addr, words in pwradio.link(13.56e6, p=0, n=1, key=8, rx=8, v=1):
        pw.write(addr, words)                              # the link first: its virtual pin idles high from now on
    pw.wsm(1, "ctrl", 1)
"""
import time

RF_CTRL, RF_TUNE, RF_PINS, RF_WIN, RF_BAND, RF_STAT = 0x4C0, 0x4C1, 0x4C2, 0x4C3, 0x4C4, 0x4C5
OSC, TX, RX, KEY_INV, OUT_INV, MUTE, FILT, N_EN, SRC_RO, CW = (1 << k for k in range(10))


def count(f_hz, wexp, clock_hz=50e6):
    """Level changes a carrier makes in one detector window of 16 << wexp clocks."""
    return 2 * f_hz * (16 << wexp) / clock_hz


def stat(word):
    return {"cnt": word & 0x1FFF, "carrier": bool(word >> 16 & 1), "seen": bool(word >> 17 & 1),
            "running": bool(word >> 18 & 1), "key": bool(word >> 19 & 1)}


def link(f_hz, clock_hz=50e6, p=0, n=None, key=8, key_active=0, rx=8, v=1, out_carrier=0, wexp=1, tol=0.25,
         mute=True, hang=4, filt=False, transmit=True, receive=True):
    """The register writes of a link, in order (CTRL last: it restarts the oscillator). p / n: pads 0-14 for the
    carrier and its complement; key: the pin (0-31) that keys it, on at level key_active; rx: 0-7 = uio, 8-12 = ui0-4;
    v: the result goes to virtual pin 24 + v, at level out_carrier while a carrier is present."""
    c = count(f_hz, wexp, clock_hz)
    lo, hi = int(c * (1 - tol)), int(-(-c * (1 + tol) // 1))
    if lo < 3:
        raise ValueError("too few level changes per window: use a longer window")
    ctrl = OSC | (TX if transmit else 0) | (RX if receive else 0) | (0 if key_active else KEY_INV) | \
        (0 if out_carrier else OUT_INV) | (MUTE if mute else 0) | (FILT if filt else 0) | (0 if n is None else N_EN)
    pins = p | ((n or 0) << 4) | (key << 8) | (rx << 16) | (v << 20)
    return [(RF_PINS, [pins, wexp | (hang << 4), lo | (hi << 16)]), (RF_CTRL, [ctrl])]


class Tuner:
    """Bisection of TUNE (the frequency falls as TUNE rises). Use: while t.tune is not None: t.feed(measured_hz);
    then t.best = (tune, hz). `measured_hz` is the oscillator at TUNE = t.tune."""

    def __init__(self, f_hz):
        self.f, self.lo, self.hi, self.tune, self.best, self._last = f_hz, 0, 255, 127, None, False

    def feed(self, hz):
        if self.best is None or abs(hz - self.f) < abs(self.best[1] - self.f):
            self.best = (self.tune, hz)
        if self._last:
            self.tune = None
            return
        if self.lo < self.hi:
            if hz > self.f:
                self.lo = self.tune + 1
            else:
                self.hi = self.tune
        if self.lo < self.hi:
            self.tune = (self.lo + self.hi) >> 1
        else:                                   # the smallest tune not above f was measured or is lo; try both sides
            nxt = [t for t in (self.lo, self.lo - 1) if t >= 0 and t != self.best[0] and t != self.tune]
            self._last = len(nxt) <= 1
            self.tune = nxt[0] if nxt else None


def tune(pw, f_hz, clock_hz=50e6, wexp=7, sleep=time.sleep):
    """Set TUNE so that the oscillator is as near f_hz as its steps allow; returns (tune, measured Hz). The detector
    counts the oscillator itself for one window per step; CTRL and WIN are restored. f_hz must be below 0.8 x the
    clock: with two samples per clock the count aliases above the clock frequency."""
    if f_hz >= 0.8 * clock_hz:
        raise ValueError("carrier too near the sampling limit")
    ctrl, win = pw.read(RF_CTRL)[0], pw.read(RF_WIN)[0]
    pw.write(RF_WIN, [wexp])
    pw.write(RF_CTRL, [OSC | SRC_RO])
    t = Tuner(f_hz)
    w = 16 << wexp
    while t.tune is not None:
        pw.write(RF_TUNE, [t.tune])
        sleep((2 * w + 64) / clock_hz)          # hold-off, then one whole window
        t.feed(stat(pw.read(RF_STAT)[0])["cnt"] * clock_hz / (2 * w))
    pw.write(RF_TUNE, [t.best[0]])
    pw.write(RF_WIN, [win])
    pw.write(RF_CTRL, [ctrl])
    return t.best
