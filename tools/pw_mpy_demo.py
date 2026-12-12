"""MicroPython demo for the Tiny Tapeout demo board (RP2350): drive ProtoWeave through its host SPI port.

Copy pwhost.py and the assembled program JSON files (pwasm.py prog.pws -o prog.json) to the board, then run this.
Pin numbers are the RP2350 GPIOs wired to the project's ui[5] (MOSI), ui[6] (SCK), ui[7] (CS_n) and uo[7] (MISO);
check them against your demo board revision (tt.pins / the board schematic).
"""
import json
import machine
import time

import pwhost

PIN_MOSI, PIN_SCK, PIN_CS, PIN_MISO = 14, 15, 16, 28      # <-- adjust to the demo board mapping

cs = machine.Pin(PIN_CS, machine.Pin.OUT, value=1)
spi = machine.SoftSPI(baudrate=1_000_000, polarity=0, phase=0,
                      sck=machine.Pin(PIN_SCK), mosi=machine.Pin(PIN_MOSI), miso=machine.Pin(PIN_MISO))


def xfer(tx):
    rx = bytearray(len(tx))
    cs.value(0)
    spi.write_readinto(tx, rx)
    cs.value(1)
    return bytes(rx)


pw = pwhost.ProtoWeave(xfer)
assert pw.rg("id") == pwhost.PW_ID, hex(pw.rg("id"))
print("ProtoWeave version", hex(pw.rg("version")))

# UART TX on uo[0] at 115200 baud from a 50 MHz clock (clkdiv in the JSON: 54.25)
with open("uart_tx.json") as f:
    pw.load(json.load(f), sm=0)
for b in b"Hello from ProtoWeave\r\n":
    while pw.tx_level(0) >= 4:
        pass
    pw.push(0, [b])

# CRC-32 of a message on SM3
with open("crc32.json") as f:
    pw.load(json.load(f), sm=3)
pw.push(3, list(b"123456789"))
time.sleep_ms(1)
print("CRC-32 = %08x (expect cbf43926)" % (~pw.rsm(3, "crc") & 0xFFFFFFFF))
