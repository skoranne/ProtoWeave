# SPDX-License-Identifier: Apache-2.0
"""UART, SPI and I2C on the chip's pins against protocol models that this project did not write: cocotbext-uart and
cocotbext-i2c (Alex Forencich) and cocotbext-spi (Spencer Chang), unmodified, from PyPI. The chip runs images of the
protocol compiler (make_images.jl), in both roles: transmitter / controller against their sinks and devices, receiver /
target against their sources and masters. The models are timed by themselves, not by the chip's clock.
"""
import json
import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, Timer
from cocotbext.i2c import I2cMaster, I2cMemory
from cocotbext.spi import SpiBus, SpiConfig, SpiMaster
from cocotbext.spi.devices.generic import SpiSlaveLoopback
from cocotbext.uart import UartSink, UartSource

HERE = os.path.dirname(os.path.abspath(__file__))
TXF, RXF, FST = 5, 6, 7


class Host:
    """The host SPI port (mode 0, SCK = clock / 16) with the frames of tools/pwhost.py."""

    def __init__(self, dut):
        self.d = dut

    async def start(self, image):
        d = self.d
        cocotb.start_soon(Clock(d.clk, 20, unit="ns").start())
        for s, v in ((d.ena, 1), (d.cs_n, 1), (d.sck, 0), (d.mosi, 0), (d.uart_txd, 1), (d.spi_miso, 1), (d.m_sclk, 0),
                     (d.m_mosi, 1), (d.m_cs, 1), (d.sda_o, 1), (d.scl_o, 1), (d.rst_n, 0),
                     (d.target, int(image.startswith("target")))):
            s.value = v
        await ClockCycles(d.clk, 10)
        d.rst_n.value = 1
        await ClockCycles(d.clk, 10)
        with open(os.path.join(HERE, "images", image + ".json")) as fh:
            for addr, words in json.load(fh)["writes"]:
                await self.write(addr, words)

    async def xfer(self, tx):
        d, rx = self.d, bytearray()
        d.cs_n.value = 0
        await ClockCycles(d.clk, 8)
        for b in tx:
            r = 0
            for k in range(7, -1, -1):
                d.mosi.value = (b >> k) & 1
                await ClockCycles(d.clk, 8)
                r = (r << 1) | int(d.miso.value)
                d.sck.value = 1
                await ClockCycles(d.clk, 8)
                d.sck.value = 0
            rx.append(r)
        await ClockCycles(d.clk, 8)
        d.cs_n.value = 1
        await ClockCycles(d.clk, 16)
        return bytes(rx)

    async def write(self, addr, words, inc=True):
        await self.xfer(bytes([0x02 if inc else 0x12, addr >> 8, addr & 255]) + b"".join(int(w).to_bytes(4, "big") for w in words))

    async def read(self, addr, inc=True):
        return int.from_bytes((await self.xfer(bytes([0x0B if inc else 0x1B, addr >> 8, addr & 255, 0, 0, 0, 0, 0])))[4:8], "big")

    async def push(self, sm, w):
        while (await self.read(0x400 + 16 * sm + FST)) & 0xFF >= 4:
            pass
        await self.write(0x400 + 16 * sm + TXF, [w], inc=False)

    async def pop(self, sm, n, rounds=400):
        """n words, polling the FIFO itself: a read word with level 0 (bits [18:16]) is none. Version 4.8 lost words here."""
        got = []
        for _ in range(rounds):
            w = await self.read(0x400 + 16 * sm + RXF, inc=False)
            if (w >> 16) & 7:
                got.append(w & 0xFFFF)
            if len(got) == n:
                return got
        raise AssertionError(f"SM{sm}: {len(got)} of {n} words: {got}")


@cocotb.test()
async def uart_tx_to_uartsink(dut):
    h = Host(dut)
    await h.start("ctrl0")
    sink = UartSink(dut.uart_rxd, baud=115200, bits=8)
    msg = bytes([0x00, 0xFF, 0x55, 0xAA]) + random.Random(1).randbytes(12)
    for b in msg:
        await h.push(0, b)
    await Timer(500, "us")
    assert bytes(sink.read_nowait()) == msg


@cocotb.test()
async def uart_rx_from_uartsource(dut):
    h = Host(dut)
    await h.start("ctrl0")
    msg = bytes([0x00, 0xFF, 0x55, 0xAA]) + random.Random(2).randbytes(12)
    for baud in (115200, 117500, 112900):                          # nominal, +2 %, -2 %
        src = UartSource(dut.uart_txd, baud=baud, bits=8)
        src.write_nowait(msg)
        assert bytes(w & 0xFF for w in await h.pop(1, len(msg))) == msg, baud
        await src.wait()


@cocotb.test()
@cocotb.parametrize(mode=[0, 1, 2, 3])
async def spi_controller_to_loopback(dut, mode):
    """SpiSlaveLoopback returns, in each word, the word it received before."""
    h = Host(dut)
    await h.start(f"ctrl{mode}")
    cfg = SpiConfig(word_width=8, cpol=bool(mode >> 1), cpha=bool(mode & 1), msb_first=True, cs_active_low=True)
    dev = SpiSlaveLoopback(SpiBus.from_entity(dut, sclk_name="spi_sclk", mosi_name="spi_mosi", miso_name="spi_miso", cs_name="spi_cs"), cfg)
    data, got = [0x3C, 0xA5, 0x0F, 0xF0, 0x81], []
    for b in data:                                                 # one word per chip select: header 0, then the byte
        await h.push(2, 0)
        await h.push(2, b)
        got += [w & 0xFF for w in await h.pop(2, 1)]
        await Timer(5, "us")
        assert await dev.get_contents() == b
    assert got[1:] == data[:-1], got


@cocotb.test()
@cocotb.parametrize(mode=[0, 1, 2, 3])
async def spi_target_from_master(dut, mode):
    h = Host(dut)
    await h.start(f"target{mode}")
    dut.m_sclk.value = mode >> 1
    cfg = SpiConfig(word_width=8, sclk_freq=1e6, cpol=bool(mode >> 1), cpha=bool(mode & 1), msb_first=True, frame_spacing_ns=5000,
                    cs_active_low=True)
    m = SpiMaster(SpiBus.from_entity(dut, sclk_name="m_sclk", mosi_name="m_mosi", miso_name="m_miso", cs_name="m_cs"), cfg)
    await Timer(5, "us")
    mosi, miso = [0x3C, 0xA5, 0x0F, 0xF0], [0x96, 0x01, 0x80, 0x7E]
    for w in miso:
        await h.push(0, w)
    await m.write(mosi, burst=True)
    assert [w & 0xFF for w in await h.pop(0, 4)] == mosi
    assert list(await m.read()) == miso


@cocotb.test()
async def i2c_controller_to_memory(dut):
    h = Host(dut)
    await h.start("ctrl0")
    mem = I2cMemory(sda=dut.sda, sda_o=dut.sda_o, scl=dut.scl, scl_o=dut.scl_o, addr=0x50, size=256)
    START, STOP, READ, NACK = 1, 2, 4, 8

    async def cmd(words):
        out = []
        for w in words:
            await h.push(3, w)
            out += await h.pop(3, 1)
        return out
    data = [0x5A, 0x00, 0xFF, 0xC3]
    acks = await cmd([(0xA0 << 8) | START, 0x20 << 8] + [(b << 8) | (STOP if k == 3 else 0) for k, b in enumerate(data)])
    assert [a & 0xFF for a in acks] == [0] * 6, acks
    assert list(mem.read_mem(0x20, 4)) == data
    mem.write_mem(0x80, bytes([0x12, 0x34, 0xFE]))
    r = await cmd([(0xA0 << 8) | START, 0x80 << 8, (0xA1 << 8) | START, READ, READ, READ | NACK | STOP])
    assert [x & 0xFF for x in r[3:]] == [0x12, 0x34, 0xFE], r
    assert (await cmd([(0x90 << 8) | START | STOP]))[0] & 1 == 1             # nobody at address 0x48: NACK


@cocotb.test()
async def i2c_target_from_master(dut):
    h = Host(dut)
    await h.start("target0")
    m = I2cMaster(sda=dut.sda, sda_o=dut.sda_o, scl=dut.scl, scl_o=dut.scl_o, speed=400e3)
    await Timer(5, "us")
    rx = cocotb.start_soon(h.pop(1, 5))
    await m.write(0x50, bytes([0x20, 0x5A, 0x00, 0xFF]))
    await m.send_stop()
    got = await rx
    assert got == [0x1A0, 0x20, 0x5A, 0x00, 0xFF], got
    for w in (0x12, 0x34, 0xFE):
        await h.push(1, w)
    assert list(await m.read(0x50, 3)) == [0x12, 0x34, 0xFE]
    await m.send_stop()
    assert await h.pop(1, 1) == [0x1A1]
    await m.write(0x48, b"\x00")                                     # another address: the target stays silent
    await m.send_stop()
    assert (await h.read(0x400 + 16 + FST)) >> 8 & 0xFF == 0
