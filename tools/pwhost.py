"""ProtoWeave host driver: SPI frames for the register map, independent of the transport.

A transport is any callable `xfer(tx: bytes) -> bytes` doing one full-duplex SPI mode-0 transaction with CS_n low for
the whole frame (MicroPython machine.SPI on the RP2350, the cocotb test bench, the Julia model test bench).

No silicon exists: this driver has been run on the simulation benches only. On the demo board, select the project,
set its clock and pulse rst_n before the first access; a deselected project loses all state, so programs and
registers must be reloaded after reselection.

Register map (32-bit words, word addresses):
  0x000-0x3FF  program memory, address = quarter << 8 | index (quarter k belongs to SM k at reset; writable /
               readable only while the SM fetching from that quarter is stopped)
  0x400 + 16*sm + r  state-machine registers (r: see SM_REGS)
  0x480 + r          global registers (see GLOBAL_REGS)
Frames: 0x02 A A data...          write, address auto-increment
        0x12 A A data...          write, no increment (FIFO streaming)
        0x0B A A dummy data...    read, auto-increment
        0x1B A A dummy data...    read, no increment
"""

SM_REGS = {"ctrl": 0, "clkdiv": 1, "pinctrl": 2, "execctrl": 3, "shiftctrl": 4, "txfifo": 5, "rxfifo": 6,
           "fstat": 7, "crcpoly": 8, "crc": 9, "crccfg": 10, "crcchk": 11, "x": 12, "y": 13, "z": 14, "w": 15}
GLOBAL_REGS = {"pinout": 0, "pinoe": 1, "pins": 2, "odmask": 3, "time": 4, "id": 5, "smen": 6, "version": 7}
PW_ID = 0x4A585057


def sm_addr(sm, reg):
    return 0x400 + 16 * sm + (SM_REGS[reg] if isinstance(reg, str) else reg)


def g_addr(reg):
    return 0x480 + (GLOBAL_REGS[reg] if isinstance(reg, str) else reg)


def frame_write(addr, words, inc=True):
    b = bytearray([0x02 if inc else 0x12, (addr >> 8) & 0xFF, addr & 0xFF])
    for w in words:
        b += (w & 0xFFFFFFFF).to_bytes(4, "big")
    return bytes(b)


def frame_read(addr, n, inc=True):
    return bytes([0x0B if inc else 0x1B, (addr >> 8) & 0xFF, addr & 0xFF, 0]) + bytes(4 * n)


def parse_read(rx, n):
    d = rx[4:]
    return [int.from_bytes(d[4 * k:4 * k + 4], "big") for k in range(n)]


class ProtoWeave:
    def __init__(self, xfer):
        self.xfer = xfer

    def write(self, addr, words, inc=True):
        self.xfer(frame_write(addr, list(words), inc))

    def read(self, addr, n=1, inc=True):
        return parse_read(self.xfer(frame_read(addr, n, inc)), n)

    def wsm(self, sm, reg, v):
        self.write(sm_addr(sm, reg), [v])

    def rsm(self, sm, reg):
        return self.read(sm_addr(sm, reg))[0]

    def wg(self, reg, v):
        self.write(g_addr(reg), [v])

    def rg(self, reg):
        return self.read(g_addr(reg))[0]

    def load(self, prog, sm, start=True, pc=0):
        """Stop `sm`, write its program and configuration, restart it at `pc` (enable if `start`)."""
        self.wsm(sm, "ctrl", 0)
        self.write(sm << 8, prog["words"])
        r = prog["regs"]
        self.write(sm_addr(sm, "clkdiv"), [r["clkdiv"], r["pinctrl"], r["execctrl"], r["shiftctrl"]])
        self.write(sm_addr(sm, "crcpoly"), [r["crcpoly"], r.get("crc", 0), r["crccfg"], r["crcchk"]])
        self.wsm(sm, "ctrl", (pc << 8) | 0x6)            # restart + clear FIFOs, stopped
        g = prog.get("globals", {})
        if "od" in g:
            self.wg("odmask", self.rg("odmask") | g["od"])
        if "pin_mask" in g:
            self.wg("pinout", (self.rg("pinout") & ~g["pin_mask"]) | g["pin_val"])
        if "dir_mask" in g:
            self.wg("pinoe", (self.rg("pinoe") & ~g["dir_mask"]) | g["dir_val"])
        if start:
            self.wsm(sm, "ctrl", (pc << 8) | 0x1)

    def load_image(self, image):
        """Program the chip with a protocol compiler image (jx/pwc: image.json, or its dict): every register write in
        order (stop all SMs, programs, configuration, pins, fast lane, start together). Returns the image."""
        if isinstance(image, str):
            import json
            with open(image) as fh:
                image = json.load(fh)
        for w in image["writes"]:
            self.write(w["addr"], w["words"])
        return image

    def channel_sm(self, image, channel, role):
        """The SM that runs `role` of `channel` in a compiled image."""
        return next(p["sm"] for p in image["programs"] if p["channel"] == channel and p["role"] == role)

    def read_program(self, sm, n):
        return self.read(sm << 8, n)

    def enable_mask(self, mask, sync_dividers=True):
        self.wg("smen", (mask & 0xF) | ((mask & 0xF) << 8 if sync_dividers else 0))

    def push(self, sm, words):
        self.write(sm_addr(sm, "txfifo"), list(words), inc=False)

    def tx_level(self, sm):
        return self.rsm(sm, "fstat") & 0xFF

    def rx_level(self, sm):
        return (self.rsm(sm, "fstat") >> 8) & 0xFF

    def pop(self, sm, n):
        """n words from the RX FIFO (the data, bits [15:0] of each read word)."""
        return [w & 0xFFFF for w in self.read(sm_addr(sm, "rxfifo"), n, inc=False)]

    def drain(self, sm, n=5):
        """Core version 4.7: read the RX FIFO in one streaming transfer of n words, without asking for the level first.
        Each read word carries the FIFO level before its pop in bits [18:16]; words with level 0 are not valid."""
        return [w & 0xFFFF for w in self.read(sm_addr(sm, "rxfifo"), n, inc=False) if (w >> 16) & 7]
