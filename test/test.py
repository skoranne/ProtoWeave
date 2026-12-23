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
import pwusb  # noqa: E402
import pweth10  # noqa: E402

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
        self.peer_high = 0x00        # peers driving uio lines high (push-pull)
        self.pull = 0xFF             # level of an undriven uio line (pull-ups; a 0 bit is a pull-down)
        self.half = HALF             # host SCK half period in clocks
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
            self.line = (self.pull | (oe & out) | self.peer_high) & ~((oe & ~out) | self.peer_low) & 0xFF
            dut.uio_in.value = self.line
            dut.ui_in.value = (self.host_ui & 0xE0) | (self.peer_ui & 0x1F)

    # ---- host SPI (mode 0, MSB first) ----
    async def xfer(self, tx):
        clk = self.dut.clk
        rx = bytearray()
        half = self.half
        self.host_ui = 0x80
        await ClockCycles(clk, half)
        self.host_ui = 0x00
        await ClockCycles(clk, half)
        for b in tx:
            r = 0
            for k in range(7, -1, -1):
                self.host_ui = ((b >> k) & 1) << 5
                await ClockCycles(clk, half)
                r = (r << 1) | ((u(self.dut.uo_out) >> 7) & 1)
                self.host_ui |= 0x40
                await ClockCycles(clk, half)
            rx.append(r)
        self.host_ui = 0x00
        await ClockCycles(clk, half)
        self.host_ui = 0x80
        await ClockCycles(clk, 2 * half)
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
        if "dir_mask" in g:
            v = (await self.read(G("pinoe")))[0]
            await self.write(G("pinoe"), [(v & ~g["dir_mask"]) | g["dir_val"]])
        if start:
            await self.write(A(sm, "ctrl"), [0x1])

    async def push(self, sm, words):
        await self.write(pwhost.sm_addr(sm, "txfifo"), list(words), inc=False)

    async def fstat(self, sm):
        v = (await self.read(pwhost.sm_addr(sm, "fstat")))[0]
        return v & 0xFF, (v >> 8) & 0xFF

    async def pop(self, sm, n):
        return [w & 0xFFFF for w in await self.read(pwhost.sm_addr(sm, "rxfifo"), n, inc=False)]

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


class UsbHost:
    """Host end of a USB low-speed port on D+ = uio0, D- = uio1, written from the USB 1.1 specification: SYNC, NRZI,
    bit stuffing, CRC5 / CRC16, EOP. Drives the bus push-pull only while it transmits (otherwise the device's pull-up
    on D- and the host's pull-down on D+ hold J). Device packets are decoded with an edge-resynchronised receiver;
    the turnaround (bit times from the end of our EOP to the device's first SYNC edge) is recorded."""
    J, K, SE0 = 0, 1, 2

    def __init__(self, period):
        self.period = period
        self.queue, self.sym, self.busy, self.t0 = [], [], False, 0
        self.eop_end, self.free_at = -10 ** 9, 0
        self.rx, self.rbusy, self.ref, self.nextk, self.rsyms, self.prev, self.start = [], False, 0, 0, [], 0, 0

    @staticmethod
    def crc16(data):
        crc = 0xFFFF
        for b in data:
            for k in range(8):
                crc = (crc >> 1) ^ (0xA001 if (crc ^ (b >> k)) & 1 else 0)
        return ~crc & 0xFFFF

    @staticmethod
    def crc5(v):
        crc = 0x1F
        for k in range(11):
            crc = (crc >> 1) ^ (0x14 if (crc ^ (v >> k)) & 1 else 0)
        return ~crc & 0x1F

    def token(self, pid, addr, endp):
        v = addr | (endp << 7)
        f = v | (self.crc5(v) << 11)
        return bytes([pid, f & 0xFF, f >> 8])

    def data(self, pid, payload):
        c = self.crc16(payload)
        return bytes([pid]) + bytes(payload) + bytes([c & 0xFF, c >> 8])

    def send(self, packet, gap=4):
        self.queue.append((gap, bytes(packet)))

    def symbols(self, packet):
        bits = [0] * 7 + [1] + [(b >> k) & 1 for b in packet for k in range(8)]
        out, ones, lv = [], 0, self.J
        for b in bits:
            for bb in ([b, 0] if b and ones == 5 else [b]):
                if not bb:
                    lv = self.K if lv == self.J else self.J
                out.append(lv)
            ones = 0 if (not b or ones == 5) else ones + 1
        return out + [self.SE0, self.SE0, self.J]

    def decode(self, syms):
        lv, ones, bits = self.J, 0, []
        for s in syms:
            if s == self.SE0:
                break
            b = int(s == lv)
            lv = s
            if ones == 6:
                if b:
                    return None
                ones = 0
                continue
            bits.append(b)
            ones = ones + 1 if b else 0
        if bits[:8] != [0] * 7 + [1] or (len(bits) - 8) % 8:
            return None
        d = bits[8:]
        return bytes(sum(d[8 * i + j] << j for j in range(8)) for i in range(len(d) // 8))

    def _drive(self, b, s):
        b.peer_low &= ~0x03
        b.peer_high &= ~0x03
        if s is not None:
            dp, dm = int(s == self.K), int(s == self.J)
            b.peer_high |= dp | (dm << 1)
            b.peer_low |= (1 - dp) | ((1 - dm) << 1)

    def __call__(self, b, uo):
        c = b.cycle
        if self.busy:
            k = int((c - self.t0) / self.period)
            if k < len(self.sym):
                self._drive(b, self.sym[k])
            else:
                self._drive(b, None)
                self.busy, self.free_at = False, c
                self.eop_end = self.t0 + round((len(self.sym) - 1) * self.period)
            return
        dp, dm = b.line & 1, (b.line >> 1) & 1
        lv = self.K if dp and not dm else self.J if dm and not dp else self.SE0 if not dp and not dm else 3
        if not self.rbusy:
            if lv == self.K:
                self.rbusy, self.ref, self.nextk, self.rsyms, self.prev, self.start = True, c, 0, [], lv, c
            elif self.queue and c - self.free_at >= self.queue[0][0] * self.period:
                _, pkt = self.queue.pop(0)
                self.sym, self.t0, self.busy = self.symbols(pkt), c, True
                self._drive(b, self.sym[0])
            return
        if lv != self.prev:
            self.ref, self.nextk, self.prev = c, 0, lv
        if c == self.ref + round(self.period / 2 + self.nextk * self.period):
            self.rsyms.append(lv)
            self.nextk += 1
            if len(self.rsyms) >= 2 and self.rsyms[-2] == self.SE0 and lv == self.J:
                self.rx.append((self.decode(self.rsyms), (self.start - self.eop_end) / self.period))
                self.rbusy, self.free_at = False, c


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


@cocotb.test()
async def test_usb_ls(dut):
    """USB low-speed device (programs/usb_ls_dev.pws): SETUP + DATA0 -> ACK, then IN -> staged DATA1 -> host ACK.
    8 ticks per bit (32 clocks); the host SPI runs at clk/8 to drain the RX FIFO in real time."""
    b = Board(dut)
    b.half = 4
    b.pull = 0xFE                                  # D+ pull-down at the host, D- pull-up at the device
    await b.start()
    await b.load(program("usb_ls_dev"), 0)
    h = UsbHost(8 * TS)
    b.peers.append(h)
    parser, pkts = pwusb.RxParser(), []

    async def drain(ndev, max_rounds=300):
        for _ in range(max_rounds):
            _, rx = await b.fstat(0)
            if rx:
                pkts.extend(parser.feed(await b.pop(0, rx)))
            elif not h.busy and not h.rbusy and not h.queue and len(h.rx) >= ndev and b.cycle - h.free_at > 40 * 8 * TS:
                return
            await ClockCycles(dut.clk, 40)

    req = bytes([0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00])
    h.send(h.token(pwusb.PID_SETUP, 0, 0))
    h.send(h.data(pwusb.PID_DATA0, req), gap=3)
    await drain(1)
    assert h.rx[0][0] == bytes([pwusb.PID_ACK]), h.rx
    assert 2 <= h.rx[0][1] <= 7.5, h.rx
    assert [p["bytes"] for p in pkts] == [h.token(pwusb.PID_SETUP, 0, 0), h.data(pwusb.PID_DATA0, req)], pkts
    assert pkts[1]["crc_ok"]

    payload = bytes([0x12, 0x01, 0x10, 0x01, 0xFF, 0xFF, 0xFF, 0x08])   # with bit stuffing
    header, words = pwusb.in_reply_words(pwusb.PID_DATA1, payload)
    await b.push(0, [header])
    for _ in range(50):
        if (await b.fstat(0))[0] == 0:
            break
    await b.push(0, words)
    h.send(h.token(pwusb.PID_IN, 0, 0))
    await drain(2)
    assert h.rx[1][0] == h.data(pwusb.PID_DATA1, payload), h.rx
    assert 2 <= h.rx[1][1] <= 7.5, h.rx
    h.send(bytes([pwusb.PID_ACK]))
    await drain(2)
    assert [p["bytes"] for p in pkts[2:]] == [h.token(pwusb.PID_IN, 0, 0), bytes([pwusb.PID_ACK])], pkts


@cocotb.test()
async def test_eth10_link_pulses(dut):
    """10BASE-T link pulses: eth10_flp_tx on SM0 (uo0) looped back into eth10_flp_rx on SM1 (ui0), with every
    interval scaled down 16x (the nominal 16 ms burst interval is 800k clocks, too long for RTL simulation; the
    golden model runs nominal timing). NLPs while the TX FIFO is empty, then a link code word."""
    b = Board(dut)
    await b.start()
    pulses = []

    def loop(bd, uo):                                  # uo0 -> ui0, and record pulse start cycles
        v = uo & 1
        if v and not bd.peer_ui & 1:
            pulses.append(bd.cycle)
        bd.peer_ui = (bd.peer_ui & ~0x01) | v

    b.peer_ui &= ~0x01
    b.peers.append(loop)
    await b.load(program("eth10_flp_rx", DWIN=73, CWIN=49, DCWIN=73), 1)
    await b.load(program("eth10_flp_tx", HALF1=45, HALF2=44, GAP=0, GAPN=400), 0)
    got = []
    word = pweth10.code_word(pweth10.T10 | pweth10.T10FD)
    pushed = False
    for _ in range(60):
        await ClockCycles(dut.clk, 1000)
        _, rx = await b.fstat(1)
        if rx:
            got += await b.pop(1, rx)
        if not pushed and len(got) >= 2:
            await b.push(0, [word])
            pushed = True
        if got.count(word) >= 2:
            break
    assert got[:2] == [0, 0], got
    k = got.index(word)
    assert all(w == 0 for w in got[:k]) and got[k:k + 2] == [word, word], got
    period = [t1 - t0 for t0, t1 in zip(pulses, pulses[1:]) if t1 - t0 < 1000]
    assert period and set(period) <= {49 * TS, 98 * TS}, sorted(set(period))   # clock -> data, clock -> clock


@cocotb.test()
async def test_lane_eth10_loopback(dut):
    """Fast serial lane, 10BASE-T settings (Manchester, 2 clocks per half-bit: 10 Mb/s at a 40 MHz clock): a frame
    from SM2's program quarter goes out on TD+/TD- (uo0/uo1) with the FCS appended, is looped back into RD (ui0),
    and the receiver writes it into SM3's quarter with the FCS checked. Also checks the waveform on uo0/uo1."""
    import random
    import zlib
    b = Board(dut)
    await b.start()
    trace = []

    def loop(bd, uo):
        bd.peer_ui = (bd.peer_ui & ~0x01) | (uo & 1)
        trace.append(uo & 3)

    b.peer_ui &= ~0x01
    b.peers.append(loop)
    mode = 0x2 | (1 << 4) | (4 << 5) | (8 << 8) | (1 << 16) | (6 << 24)
    await b.write(0x488, [mode, 8 | (9 << 5) | (1 << 10) | (16 << 16)])
    await b.write(0x48C, [0xD5550000, 0xFFFF0000, 0x1 | (6 << 2) | (7 << 16)])
    rnd = random.Random(3)
    frame = bytes(rnd.randrange(256) for _ in range(60))
    pk = bytes([0x55] * 7 + [0xD5]) + frame
    pk4 = pk + bytes(-len(pk) % 4)
    await b.write(0x200, [int.from_bytes(pk4[i:i + 4], "little") for i in range(0, len(pk4), 4)])
    await b.write(0x48B, [(1 << 31) | (0x400 << 16) | 0x300])
    await b.write(0x48A, [(1 << 31) | (0x200 << 16) | len(pk)])
    for _ in range(40):
        await ClockCycles(dut.clk, 500)
        st = (await b.read(0x48F))[0]
        if st & 0x08:
            break
    nbits = st >> 16
    fcs = zlib.crc32(frame).to_bytes(4, "little")
    assert st & 0x3D == 0x18, hex(st)                  # done, CRC good, no overflow; TX idle
    assert nbits == 8 * (len(frame) + 4), nbits
    words = await b.read(0x300, (nbits + 31) // 32)
    got = b"".join(w.to_bytes(4, "little") for w in words)[:nbits // 8]
    assert got == frame + fcs, got.hex()
    act = [v for v in trace if v]                      # TD- = !TD+ throughout the frame, then TP_IDL (TD+ high)
    assert set(act) <= {1, 2}, set(act)


# Radio mode (docs/RADIO.md). RTL only: the ring oscillator has a behavioural model there (src/pw_ro.v under SIM);
# in the gate-level netlist it is a loop of cells whose functional models have no delay, and switching it on would
# hold the simulator at one time step. The gate-level run still checks that the loop is quiet while it is off:
# every other test passes with it in the netlist.
@cocotb.test(skip=os.environ.get("GATES") == "yes")
async def test_radio(dut):
    from cocotb.triggers import Timer, ValueChange
    from cocotb.utils import get_sim_time
    import pwradio as R
    b = Board(dut)
    await b.start()
    assert (await b.read(pwhost.g_addr("version")))[0] == 0x00040900
    # tune to 13.56 MHz: the detector counts the oscillator against the clock
    wexp, w = 5, 16 << 5
    await b.write(R.RF_WIN, [wexp])
    await b.write(R.RF_CTRL, [R.OSC | R.SRC_RO])
    t = R.Tuner(13.56e6)
    while t.tune is not None:
        await b.write(R.RF_TUNE, [t.tune])
        await ClockCycles(dut.clk, 2 * w + 64)
        t.feed(R.stat((await b.read(R.RF_STAT))[0])["cnt"] * 50e6 / (2 * w))
    tune, hz = t.best
    dut._log.info(f"radio: TUNE {tune}, measured {hz / 1e6:.3f} MHz")
    assert abs(hz / 13.56e6 - 1) < 0.02
    await b.write(R.RF_TUNE, [tune])
    # the carrier on pads uio2 / uio3, continuous: the pad is the oscillator (not a sample of it at 50 MHz)
    await b.write(R.RF_PINS, [2 | (3 << 4)])
    await b.write(R.RF_CTRL, [R.OSC | R.TX | R.CW | R.N_EN])
    await ClockCycles(dut.clk, 40)
    assert u(dut.uio_oe) & 0x0C == 0x0C
    edges, bad = [], 0

    async def watch():
        nonlocal bad
        prev = u(dut.uio_out) >> 2 & 1
        while True:
            await ValueChange(dut.uio_out)
            v = u(dut.uio_out)
            bad += (v >> 2 & 1) == (v >> 3 & 1)             # N is the complement of P
            if (v >> 2 & 1) != prev:
                prev = v >> 2 & 1
                edges.append(get_sim_time("ps"))
    wt = cocotb.start_soon(watch())
    await Timer(20, unit="us")
    wt.cancel()
    periods = [edges[k + 2] - edges[k] for k in range(len(edges) - 2)]
    f_pad = 1e12 / (sum(periods) / len(periods))
    dut._log.info(f"radio: carrier on the pad {f_pad / 1e6:.3f} MHz, {len(edges)} edges in 20 us")
    assert abs(f_pad / hz - 1) < 0.01 and max(periods) - min(periods) <= 2 and bad == 0
    await b.write(R.RF_CTRL, [R.OSC | R.TX | R.N_EN])           # keyed by pin 0, which is low: both pads low
    await ClockCycles(dut.clk, 40)
    assert u(dut.uio_out) & 0x0C == 0x00
    # a wire from pad uio2 to input ui0, as an antenna would be (not clocked), and a UART through it: SM0's line
    # (pin 8) keys the carrier, the detector's result on virtual pin 25 is SM1's input; MUTE off, so the chip
    # receives itself
    async def wire():
        while True:
            await ValueChange(dut.uio_out)
            lv = u(dut.uio_out) >> 2 & 1
            b.peer_ui = (b.peer_ui & ~1) | lv
            dut.ui_in.value = (b.host_ui & 0xE0) | (b.peer_ui & 0x1F)
    cocotb.start_soon(wire())
    with open(os.path.join(PROG_DIR, "uart_rx.pws")) as fh:
        rxp = pwasm.assemble(fh.read().replace(".define RX ui0", ".define RX v1"), {}, "uart_rx_radio")
    await b.load(program("uart_tx"), 0)
    await b.load(rxp, 1, start=False)
    for addr, words in R.link(13.56e6, p=2, n=3, key=8, rx=8, v=1, mute=False):
        await b.write(addr, words)
    await ClockCycles(dut.clk, 200)
    await b.write(pwhost.sm_addr(1, "ctrl"), [0x1])
    msg = list(b"RO\x00\xa5")
    await b.push(0, msg)
    got = []
    for _ in range(40):
        await ClockCycles(dut.clk, 1000)
        _, n = await b.fstat(1)
        if n:
            got += [w >> 8 for w in await b.pop(1, n)]
        if len(got) >= len(msg):
            break
    assert got == msg, got
    st = R.stat((await b.read(R.RF_STAT))[0])
    assert st["seen"] and not st["key"]
