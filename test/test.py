# SPDX-License-Identifier: Apache-2.0
"""cocotb tests for ProtoWeave (RTL and gate level).

Everything goes through the real host interface: the tests bit-bang the host SPI port (ui[7:5], uo[7]), load
programs assembled by tools/pwasm.py with tools/pwhost.py, and check the protocol pins with independent Python
protocol models (UART receiver, SPI loopback, I2C target with open-drain bus resolution).
"""
import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "tools"))
import pwasm  # noqa: E402
import pwhost  # noqa: E402

PROG_DIR = os.path.join(HERE, "..", "programs")
HALF = 8                     # host SCK half period in clocks (SCK = clk / 16)
TS = 4                       # barrel: each state machine steps once every TS clocks


def u(sig):
    """Integer value of a signal, X/Z bits read as 0 (gate-level start-up)."""
    v = sig.value
    try:
        return v.to_unsigned()
    except (ValueError, AttributeError):
        s = str(v).lower().replace("x", "0").replace("z", "0")
        return int(s, 2) if s else 0


def program(name, clkdiv=None, **defs):
    with open(os.path.join(PROG_DIR, name + ".pws")) as fh:
        p = pwasm.assemble(fh.read(), defs, name)
    if clkdiv is not None:
        p["regs"]["clkdiv"] = int(round(clkdiv * 256)) << 8
    return p


class Board:
    """The demo board around the chip: host SPI master, protocol peers, pull-ups on the bidirectional pins."""

    def __init__(self, dut):
        self.dut = dut
        self.host_ui = 0x80          # CS_n high, SCK low
        self.peer_ui = 0x1F          # protocol inputs idle high
        self.peer_low = 0x00         # peers pulling uio lines low (open drain)
        self.line = 0xFF
        self.peers = []
        self.cycle = 0
        self.pw = pwhost.ProtoWeave(None)

    async def start(self):
        dut = self.dut
        cocotb.start_soon(Clock(dut.clk, 20, unit="ns").start())
        dut.ena.value = 1
        dut.ui_in.value = self.host_ui | self.peer_ui
        dut.uio_in.value = 0xFF
        dut.rst_n.value = 0
        await ClockCycles(dut.clk, 10)
        dut.rst_n.value = 1
        cocotb.start_soon(self._bus())
        await ClockCycles(dut.clk, 4)

    async def _bus(self):
        dut = self.dut
        while True:
            await FallingEdge(dut.clk)
            self.cycle += 1
            uo = u(dut.uo_out)
            for p in self.peers:
                p(self, uo)
            oe, out = u(dut.uio_oe), u(dut.uio_out)
            self.line = ~((oe & ~out) | self.peer_low) & 0xFF
            dut.uio_in.value = self.line
            dut.ui_in.value = (self.host_ui & 0xE0) | (self.peer_ui & 0x1F)

    # ---- host SPI (mode 0, MSB first) ----
    async def xfer(self, tx):
        clk = self.dut.clk
        rx = bytearray()
        self.host_ui = 0x80
        await ClockCycles(clk, HALF)
        self.host_ui = 0x00
        await ClockCycles(clk, HALF)
        for b in tx:
            r = 0
            for k in range(7, -1, -1):
                self.host_ui = ((b >> k) & 1) << 5
                await ClockCycles(clk, HALF)
                r = (r << 1) | ((u(self.dut.uo_out) >> 7) & 1)
                self.host_ui |= 0x40
                await ClockCycles(clk, HALF)
            rx.append(r)
        self.host_ui = 0x00
        await ClockCycles(clk, HALF)
        self.host_ui = 0x80
        await ClockCycles(clk, 2 * HALF)
        return bytes(rx)

    async def write(self, addr, words, inc=True):
        await self.xfer(pwhost.frame_write(addr, words, inc))

    async def read(self, addr, n=1, inc=True):
        return pwhost.parse_read(await self.xfer(pwhost.frame_read(addr, n, inc)), n)

    async def load(self, prog, sm, start=True):
        """Same register sequence as pwhost.ProtoWeave.load."""
        A = pwhost.sm_addr
        await self.write(A(sm, "ctrl"), [0])
        await self.write(sm << 8, prog["words"])
        r = prog["regs"]
        await self.write(A(sm, "clkdiv"), [r["clkdiv"], r["pinctrl"], r["execctrl"], r["shiftctrl"]])
        await self.write(A(sm, "crcpoly"), [r["crcpoly"], r.get("crc", 0), r["crccfg"], r["crcchk"]])
        await self.write(A(sm, "ctrl"), [0x6])
        g = prog.get("globals", {})
        G = pwhost.g_addr
        if "od" in g:
            await self.write(G("odmask"), [(await self.read(G("odmask")))[0] | g["od"]])
        if "pin_mask" in g:
            v = (await self.read(G("pinout")))[0]
            await self.write(G("pinout"), [(v & ~g["pin_mask"]) | g["pin_val"]])
        if start:
            await self.write(A(sm, "ctrl"), [0x1])

    async def push(self, sm, words):
        await self.write(pwhost.sm_addr(sm, "txfifo"), list(words), inc=False)

    async def fstat(self, sm):
        v = (await self.read(pwhost.sm_addr(sm, "fstat")))[0]
        return v & 0xFF, (v >> 8) & 0xFF

    async def pop(self, sm, n):
        return await self.read(pwhost.sm_addr(sm, "rxfifo"), n, inc=False)

    async def stream(self, sm, words, nrx, max_rounds=1600, gap=100):
        q, got = list(words), []
        for _ in range(max_rounds):
            if not q and len(got) >= nrx:
                break
            tx, rx = await self.fstat(sm)
            k = min(4 - tx, len(q))
            if k:
                await self.push(sm, q[:k])
                del q[:k]
            if rx:
                got += await self.pop(sm, rx)
            await ClockCycles(self.dut.clk, gap)
        return got


# ------------------------------------------------------------------------------------------- protocol models
class UartMonitor:
    def __init__(self, bit, period):
        self.bit, self.period, self.bytes, self.errors = bit, period, [], []
        self.t0, self.busy, self.prev, self.samples = 0, False, 1, []

    def __call__(self, b, uo):
        lv = (uo >> self.bit) & 1
        if not self.busy:
            if self.prev and not lv:
                self.busy, self.t0, self.samples = True, b.cycle, []
        else:
            t = b.cycle - self.t0
            k = t // self.period
            if t == k * self.period + self.period // 2:
                self.samples.append(lv)
                if len(self.samples) == 10:
                    s = self.samples
                    if s[0] or not s[9]:
                        self.errors.append(b.cycle)
                    self.bytes.append(sum(s[1 + j] << j for j in range(8)))
                    self.busy = False
        self.prev = lv


def spi_loopback(b, uo):
    """MISO (ui1) follows MOSI (uo2)."""
    b.peer_ui = (b.peer_ui & ~0x02) | (((uo >> 2) & 1) << 1)


class I2cTarget:
    """7-bit address register-pointer target on SDA = uio0, SCL = uio1 (open drain)."""

    def __init__(self, addr):
        self.addr, self.mem, self.ptr = addr, [0] * 256, 0
        self.state, self.bit, self.cur, self.first, self.rw = "idle", 0, 0, True, False
        self.pscl, self.psda, self.sda_low, self.log = 1, 1, False, []

    def __call__(self, b, uo):
        sda, scl = b.line & 1, (b.line >> 1) & 1
        if scl and self.pscl and self.psda and not sda:
            self.state, self.bit, self.cur, self.sda_low = "addr", 0, 0, False
            self.log.append("S")
        elif scl and self.pscl and not self.psda and sda:
            self.state, self.sda_low = "idle", False
            self.log.append("P")
        elif scl and not self.pscl:
            if self.state in ("addr", "wdata"):
                self.cur, self.bit = ((self.cur << 1) | sda) & 0xFF, self.bit + 1
            elif self.state == "rack":
                self.rw = not sda
        elif not scl and self.pscl:
            st = self.state
            if st == "addr" and self.bit == 8:
                if self.cur >> 1 == self.addr:
                    self.rw, self.sda_low, self.state = bool(self.cur & 1), True, "ack_addr"
                else:
                    self.state = "idle"
            elif st == "ack_addr":
                self.bit, self.cur = 0, 0
                if self.rw:
                    self._load()
                else:
                    self.state, self.sda_low, self.first = "wdata", False, True
            elif st == "wdata" and self.bit == 8:
                if self.first:
                    self.ptr, self.first = self.cur, False
                else:
                    self.mem[self.ptr] = self.cur
                    self.ptr = (self.ptr + 1) & 0xFF
                self.sda_low, self.state = True, "ack_w"
            elif st == "ack_w":
                self.state, self.bit, self.cur, self.sda_low = "wdata", 0, 0, False
            elif st == "rdata":
                if self.bit == 8:
                    self.sda_low, self.state = False, "rack"
                    self.ptr = (self.ptr + 1) & 0xFF
                else:
                    self.sda_low = not ((self.cur >> (7 - self.bit)) & 1)
                    self.bit += 1
            elif st == "rack":
                if self.rw:
                    self._load()
                else:
                    self.state, self.sda_low = "idle", False
        b.peer_low = (b.peer_low & ~1) | (1 if self.sda_low else 0)
        self.pscl, self.psda = scl, sda

    def _load(self):
        self.state, self.cur = "rdata", self.mem[self.ptr]
        self.sda_low, self.bit = not (self.cur >> 7), 1


# ------------------------------------------------------------------------------------------- tests
@cocotb.test()
async def test_host_interface(dut):
    b = Board(dut)
    await b.start()
    assert (await b.read(pwhost.g_addr("id")))[0] == pwhost.PW_ID
    random.seed(3)
    words = [random.getrandbits(32) for _ in range(8)]
    await b.write(3 << 8, words)
    assert await b.read(3 << 8, 8) == words
    await b.write(pwhost.g_addr("pinout"), [0x00005A00])
    await ClockCycles(dut.clk, 4)
    assert u(dut.uo_out) & 0x7F == 0x5A


@cocotb.test()
async def test_uart_tx(dut):
    b = Board(dut)
    await b.start()
    mon = UartMonitor(0, 8 * TS)                  # uo0, clkdiv 1 -> 8 SM ticks per bit
    await b.load(program("uart_tx", clkdiv=1), 0)
    b.peers.append(mon)
    msg = list(b"TT\x00\xa5")
    await b.push(0, msg)
    await ClockCycles(dut.clk, 500 * TS)
    assert mon.bytes == msg, mon.bytes
    assert not mon.errors


@cocotb.test()
async def test_spi_loopback(dut):
    b = Board(dut)
    await b.start()
    await b.load(program("spi_ctrl", clkdiv=2), 1)
    b.peers.append(spi_loopback)
    data = [0x3C, 0xA5, 0x0F]
    got = await b.stream(1, [len(data) - 1] + data, len(data))
    assert [g & 0xFF for g in got] == data, got


@cocotb.test()
async def test_i2c(dut):
    b = Board(dut)
    await b.start()
    t = I2cTarget(0x50)
    b.peers.append(t)
    await b.load(program("i2c_ctrl", clkdiv=4), 2)
    S, P, R, N = 1, 2, 4, 8
    cmds = [(0xA0 << 8) | S, 0x20 << 8, (0x5A << 8) | P, (0xA0 << 8) | S, 0x20 << 8, (0xA1 << 8) | S, R | N | P]
    got = await b.stream(2, cmds, len(cmds))
    assert t.mem[0x20] == 0x5A, t.log
    assert got[:6] == [0] * 6, got
    assert got[6] & 0xFF == 0x5A, got


@cocotb.test()
async def test_uart_8e1(dut):
    b = Board(dut)
    await b.start()
    mon_bits = []
    await b.load(program("uart_tx_8e1", clkdiv=1), 0)

    class Frame:                                   # 11-bit frame sampler (start, 8 data, parity, stop)
        def __init__(self):
            self.busy, self.prev, self.t0, self.s = False, 1, 0, []

        def __call__(self, bd, uo):
            lv = uo & 1
            if not self.busy:
                if self.prev and not lv:
                    self.busy, self.t0, self.s = True, bd.cycle, []
            elif (bd.cycle - self.t0) % (8 * TS) == 4 * TS:
                self.s.append(lv)
                if len(self.s) == 11:
                    mon_bits.append(self.s)
                    self.busy = False
            self.prev = lv
    b.peers.append(Frame())
    msg = [0x00, 0x81, 0x7F, 0xA5]
    await b.push(0, msg)
    await ClockCycles(dut.clk, 600 * TS)
    assert len(mon_bits) == len(msg), mon_bits
    for s, v in zip(mon_bits, msg):
        assert s[0] == 0 and s[10] == 1
        assert sum(s[1 + j] << j for j in range(8)) == v
        assert s[9] == bin(v).count("1") % 2           # even parity


@cocotb.test()
async def test_crc32(dut):
    import zlib
    b = Board(dut)
    await b.start()
    await b.load(program("crc32"), 3)
    msg = list(b"ProtoWeave")
    await b.push(3, msg[:4])
    await ClockCycles(dut.clk, 60 * TS)
    await b.push(3, msg[4:8])
    await ClockCycles(dut.clk, 60 * TS)
    await b.push(3, msg[8:])
    await ClockCycles(dut.clk, 60 * TS)
    crc = (await b.read(pwhost.sm_addr(3, "crc")))[0] ^ 0xFFFFFFFF
    assert crc == zlib.crc32(bytes(msg)), hex(crc)
