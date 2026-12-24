# ProtoWeave

**Reprogrammable multi-protocol engine with four barrel state machines, full-rate serial lane, multiply-accumulate
coprocessor, learned protocol engine and built-in self-test and repair**

Tiny Tapeout IHP SG13CMOS5L, 8x4 tiles. Top module `tt_um_jxls_protoweave`. Datasheet revision 1.1, December 2026.

No silicon exists. Every figure in this document comes from simulation (the Julia golden model, the generated RTL,
the gate-level netlist), from the place-and-route flow's own checks, or from the cited platform sources. Nothing has
been measured on hardware.

**Contents**

- [1 Features](#sec-1) · [2 Applications](#sec-2) · [3 Description](#sec-3) · [Revision history](#sec-rev)
- [4 Pin configuration and functions](#sec-4)
- [5 Specifications](#sec-5)
- [6 Detailed description](#sec-6)
- [7 Programming](#sec-7)
- [8 Register map](#sec-8)
- [9 Instruction set](#sec-9)
- [10 Application and implementation](#sec-10)
- [11 Layout](#sec-11)
- [12 Verification and test](#sec-12)
- [13 Device and documentation support](#sec-13)

![ProtoWeave simplified block diagram](datasheet/block_diagram.svg)

*Figure 1. Functional block diagram.*

<a id="sec-1"></a>

## 1 Features

- **Four programmable state machines (SM0-SM3)** in a barrel: one shared execute datapath, each SM steps once every
  4 clocks with cycle-exact timing (f<sub>clk</sub>/4 steps/s per SM)
  - 256 32-bit instructions per SM; 12 instruction classes; 16 jump conditions
  - fractional clock divider per SM: 16-bit integer, 8-bit fraction
  - 5-bit delay field and optional side-set on every instruction
  - 16-bit X, Y, Z, ISR and OSR registers; ALU with Z and C flags (add, sub, and, or, xor, shl, shr, cmp, tst,
    parity, load)
  - 32-bit CRC unit per SM: programmable polynomial, bit order and check value
  - 4-entry x 16-bit TX and RX FIFOs per SM, autopush and autopull
- **Shared 4 KB program and data SRAM** (IHP `RM_IHPSG13_1P_1024x32`, 1024 x 32), divided into four 256-word
  quarters; one fixed-priority multiplexer serves six clients
- **32-entry pin space**: 8 bidirectional pins with per-pin open drain, 7 outputs, 5 inputs, the host port and 8
  virtual flag pins shared by all SMs and the host; any SM can use any pin; all inputs pass a 2-flop synchroniser
- **Fast serial lane** at the full clock rate: NRZ, NRZI or Manchester; unit period 1-256 clocks; bit stuffing;
  32-bit masked sync word; CRC of up to 32 bits generated and checked; programmable end-of-packet line states;
  input sampled on both clock edges. Carries 10BASE-T Ethernet frames at a 40 MHz clock
- **Vector multiply-accumulate coprocessor (mod 2<sup>32</sup>)**: `acc[j] += w * src[j]` over vectors of up to 512
  words in the SRAM. It can serve as the linear part of an LWE homomorphic scheme; no security level is claimed
- **Learned protocol engine**: learns slot timing (to 1/16 clock), the frame sync pattern and two response tables
  from a teacher device, then answers in its place. It needs a third pin that tells it when the teacher is driving.
  Tested in simulation against a simulated device model
- **Built-in self-test and repair**: March C- memory BIST with a bad-block map, SRAM quarter remapping (QMAP), a
  go/no-go logic-BIST signature (32-bit MISR), and FENCE to hold an SM stopped
- **Power management**: SRAM enable driven per access (0 % duty with all SMs stopped); integrated clock gates on
  every register group that has an enable (106 gates, 1,597 of 4,233 flip-flops in the 4.9 layout)
- **Host SPI port** (mode 0, SCK up to f<sub>clk</sub>/16): 16-bit word address, 32-bit data, read and write with
  or without address auto-increment; programs and configuration are loaded at run time
- **Protocol compiler and tools**: JSON or Markdown-table interface description to chip image; assembler; Python
  host driver

<a id="sec-2"></a>

## 2 Applications

- Multi-protocol bridges and I/O expanders: UART (8N1, 7E1, 8E1, 8O1, 9O2 and others), SPI controller modes 0-3,
  I2C controller, CAN node, running concurrently. CAN: the transmitter does arbitration and the ACK check, the
  receiver is listen-only, and bit stuffing and CRC-15 are done on the host
- USB 1.1 low-speed device, bit and link level only: no address or endpoint check and no enumeration are done on
  the chip. USB full-speed framing on the lane (NRZI, stuffing, CRC16, SYNC, EOP), shown in loopback
- 10BASE-T Ethernet: link pulses and auto-negotiation on the SMs; Manchester frames with FCS (ARP, ping) on the lane.
  Needs external magnetics and a comparator (Section 10.2)
- Network-on-chip link emulation: AXI4-Stream, 4-phase and 2-phase bundled data, credit-based flit links
- Device emulation by example (learned protocol engine): USB low-speed handshakes in the in-core test; an I2C target
  and the CAN ACK in the stand-alone model study (`docs/LEARNED_PROTOCOLS.md`)
- Sums and weighted sums of vectors mod 2<sup>32</sup>, for example of LWE ciphertexts in experiments
- Protocol test, logic-analyser style capture (free-running TIME counter), LED strings (WS2812)

<a id="sec-3"></a>

## 3 Description

ProtoWeave is a reprogrammable protocol engine. Four PIO-style state machines run independent programs from a
shared SRAM; one execute datapath serves them round-robin (a barrel), so every SM executes once every four clocks
with cycle-exact timing. A host loads programs and configuration over an SPI port, so new protocols need no new
silicon. A fast serial lane handles line rates the SMs cannot reach. A vector multiply-accumulate coprocessor
(mod 2<sup>32</sup>), a learned protocol engine and the built-in self-test logic all use the same SRAM, in the
quarters of stopped SMs.

The whole core is one pure Julia function, `pw_step(state, inputs) -> (state, outputs)` (`jx/pw_core.jl`), compiled
to Verilog by JuliaXLS. The same function is the cycle-accurate golden model used by every test.

### Device information

| Parameter | Value |
|---|---|
| Part / top module | ProtoWeave / `tt_um_jxls_protoweave` |
| Process | IHP SG13CMOS5L |
| Tiny Tapeout tiles | 8x4 |
| Die size (DIEAREA) | 1724.16 µm x 710.64 µm (1,225,260 µm²) |
| Core area | 1,208,170 µm² |
| Embedded memory | 1 x `RM_IHPSG13_1P_1024x32` single-port SRAM, 4 KB (1024 x 32) |
| Package | QFN-64, 9 x 9 mm, 0.5 mm pitch, 4.7 x 4.7 mm exposed pad (substrate / ground) [R1, R2]. Delivered on the TT IHP QFN breakout PCB, which plugs into the TT ETR demo board (RP2350) [R2] |
| Supplies | 1.2 V core, 3.3 V I/O [R3, R5]. The 8x4 competition tiles receive only the 1.2 V supply [R4] |
| Clock | 45.45 MHz (22 ns) guaranteed at the slowest corner; 50 MHz at typical conditions, see Section 5.6 |
| Register ID / version | `0x4A585057` ("JXPW") / `0x00040900` |

<a id="sec-rev"></a>

## Revision history

| Revision | Date | Changes |
|---|---|---|
| 1.0 | 2026-12 | Initial release. Covered core version `0x00040600` (4.6). |
| 1.1 | 2026-12 | Core version `0x00040700` (4.7). Against 4.6: the XCHG instruction (an OUT that also shifts the pins in, in the same step); the RX FIFO level in the RX read word; a reset synchroniser in `src/project.v` (`rst_n` is asserted asynchronously and released on a clock edge); the lane receiver's done and CRC-good flags are set one clock after the frame end; the FIX engine is removed and its registers `0x496`-`0x49F` are reserved. All programs and compiler images written for 4.6 run unchanged on 4.7 (the whole test set passes on it). |
| 1.2 | 2026-12 | Core version `0x00040800` (4.8): radio mode, an on/off-keyed carrier from an on-chip ring oscillator and a carrier detector (`docs/RADIO.md`), registers `0x4C0`-`0x4C5`. Build figures of the 4.8 layout |
| 1.3 | 2026-12 | Core version `0x00040900` (4.9): four defects of 4.8 fixed (RX FIFO read while empty, writes to unmapped addresses, lane overflow flag, ISR on restart; `docs/VERIFICATION.md` section 6). Build figures of the 4.9 layout |

---

<a id="sec-4"></a>

## 4 Pin configuration and functions

![ProtoWeave pin configuration](datasheet/pinout.svg)

*Figure 2. Pin configuration, top view, grouped by Tiny Tapeout user-project signal. P<i>n</i> is the index of the
pin in the ProtoWeave pin space (Section 6.3.5). QFN <i>n</i> is the QFN-64 package pin [R1], reached through the TT
multiplexer while ProtoWeave is the selected project.*

### 4.1 Pin functions

Type: I = input, O = output, I/O = bidirectional. All protocol inputs pass a 2-flop synchroniser before any SM sees
them; `ui_in` and `uio_in` are also sampled on the falling clock edge for the fast lane receiver.

| Pin | QFN-64 pin [R1] | Pad cell [R11] | Pin-space index | Type | Name | Description |
|---|---|---|---|---|---|---|
| `ui_in[0]` | 41 | IOPadIn | 16 | I | IN16 | Protocol input |
| `ui_in[1]` | 42 | IOPadIn | 17 | I | IN17 | Protocol input |
| `ui_in[2]` | 43 | IOPadIn | 18 | I | IN18 | Protocol input |
| `ui_in[3]` | 44 | IOPadIn | 19 | I | IN19 | Protocol input |
| `ui_in[4]` | 45 | IOPadIn | 20 | I | IN20 | Protocol input |
| `ui_in[5]` | 46 | IOPadIn | 21 | I | HOST_MOSI | Host SPI data in. SMs can observe it |
| `ui_in[6]` | 47 | IOPadIn | 22 | I | HOST_SCK | Host SPI clock (mode 0). SMs can observe it |
| `ui_in[7]` | 48 | IOPadIn | 23 | I | HOST_CS_N | Host SPI chip select, active low. SMs can observe it |
| `uo_out[0]` | 9 | IOPadOut30mA | 8 | O | OUT8 | Protocol output |
| `uo_out[1]` | 10 | IOPadOut30mA | 9 | O | OUT9 | Protocol output |
| `uo_out[2]` | 11 | IOPadOut30mA | 10 | O | OUT10 | Protocol output |
| `uo_out[3]` | 12 | IOPadOut30mA | 11 | O | OUT11 | Protocol output |
| `uo_out[4]` | 13 | IOPadOut30mA | 12 | O | OUT12 | Protocol output |
| `uo_out[5]` | 14 | IOPadOut30mA | 13 | O | OUT13 | Protocol output |
| `uo_out[6]` | 15 | IOPadOut30mA | 14 | O | OUT14 | Protocol output |
| `uo_out[7]` | 16 | IOPadOut30mA | 15 | O | HOST_MISO | Host SPI data out. Read-only for SMs |
| `uio[0]` | 33 | IOPadInOut30mA | 0 | I/O | IO0 | Bidirectional, per-pin open drain |
| `uio[1]` | 34 | IOPadInOut30mA | 1 | I/O | IO1 | Bidirectional, per-pin open drain |
| `uio[2]` | 35 | IOPadInOut30mA | 2 | I/O | IO2 | Bidirectional, per-pin open drain |
| `uio[3]` | 36 | IOPadInOut30mA | 3 | I/O | IO3 | Bidirectional, per-pin open drain |
| `uio[4]` | 37 | IOPadInOut30mA | 4 | I/O | IO4 | Bidirectional, per-pin open drain |
| `uio[5]` | 38 | IOPadInOut30mA | 5 | I/O | IO5 | Bidirectional, per-pin open drain |
| `uio[6]` | 39 | IOPadInOut30mA | 6 | I/O | IO6 | Bidirectional, per-pin open drain |
| `uio[7]` | 40 | IOPadInOut30mA | 7 | I/O | IO7 | Bidirectional, per-pin open drain |
| `clk` | 50 (u_clk) | IOPadIn | - | I | CLK | System clock |
| `rst_n` | 49 (u_rst_n) | IOPadIn | - | I | RST_N | Reset, active low. Asserted asynchronously, released on a clock edge through a two-flop synchroniser in `src/project.v` |
| `ena` | 1 (ctrl_ena, drives `ena` via the mux) | (TT control pad) | - | I | ENA | Tiny Tapeout design enable; always 1 when the design is powered; not used by the design |
| - | - | - | 24-31 | - | v0-v7 | Virtual pins: flags written and read by all SMs, readable by the host (no pad) |

**QFN pin mapping.** The project pins reach the QFN-64 pins through the Tiny Tapeout multiplexer: the pin numbers
above apply when ProtoWeave is the selected project (selected with `ctrl_sel_inc` / `ctrl_sel_rst_n`, QFN 2 and 3)
[R1]. Pad cells are the `sg13cmos5l_IOPad*` equivalents of the listed IHP cells on the CMOS5L shuttle [R11].

### 4.2 Bidirectional pin control

For each `uio[k]`, the output value and output enable come from the pin output register, the pin direction register
and the open-drain mask ODMASK (`0x483`):

| Signal | Equation |
|---|---|
| `uio_out[k]` | `out[k] & ~od[k]` |
| `uio_oe[k]` | `(dir[k] & ~od[k]) \| (~out[k] & od[k])` |

An open-drain pin is driven low when its output value is 0 and released otherwise. Pin outputs are registered.

### 4.3 QFN-64 package pin map

TTIHP26a package (all projects share it) [R1, R2]. EPAD = substrate / ground.

| QFN pins | Signal | QFN pins | Signal |
|---|---|---|---|
| 1 | ctrl_ena (drives the project's `ena` via the mux) | 33-40 | uio[0..7] |
| 2 | ctrl_sel_inc | 41-48 | ui[0..7] |
| 3 | ctrl_sel_rst_n | 49 | u_rst_n |
| 4-8 | reserved | 50 | u_clk |
| 9-16 | uo[0..7] | 51 | GND IO |
| 17 | VDD IO | 52 | VDD IO |
| 18 | GND IO | 53-56 | analog[8..11] |
| 19-22 | analog[0..3] | 57 | GND Analog |
| 23 | VDD Analog | 58 | VDD Analog |
| 24 | GND Analog | 59-62 | analog[12..15] |
| 25-28 | analog[4..7] | 63 | GND Core |
| 29 | GND Core | 64 | VDD Core |
| 30 | VDD Core | EPAD | substrate / ground |
| 31 | GND IO | | |
| 32 | VDD IO | | |

ProtoWeave uses no analog pins. The breakout PCB carries LDOs, including an AP2112K-1.2 for the 1.2 V core [R2].

---

<a id="sec-5"></a>

## 5 Specifications

### 5.1 Absolute maximum ratings

Not specified. Absolute maximum ratings, ESD ratings and 5 V tolerance of the IHP I/O pads are not published [R5, R6].

### 5.2 Recommended operating conditions

| Parameter | Min | Nom | Max | Unit | Notes |
|---|---|---|---|---|---|
| Core supply V<sub>DD,core</sub> | 1.08 | 1.20 | 1.32 | V | 1.2 V nominal [R3]; min / max are the sign-off corners (Section 5.4), not a platform rating. AP2112K-1.2 LDO on the breakout [R2] |
| I/O supply V<sub>DD,IO</sub> | | 3.3 | | V | Pad ring [R3, R5]. The 8x4 competition tiles receive only the 1.2 V supply; 3.3 V is for the pads [R4] |
| Sign-off temperature range | -40 | 25 | 125 | °C | Fast, typical and slow corners |
| f<sub>clk</sub>, system clock | | 50 | 45.45 at the slow corner | MHz | see Section 5.6. Clock source and tolerance: Section 10.6 |
| f<sub>clk</sub> for 10BASE-T on the lane | | 40 | | MHz | Half-bit = 2 clocks. Needs 40 MHz within ±100 ppm |
| f<sub>clk</sub> for USB full-speed framing on the lane | | 48 | | MHz | |
| f<sub>clk</sub> assumed by the example programs' default dividers | | 50 | | MHz | Protocol rates scale with the clock: compile for the actual clock (the protocol compiler takes `clock_hz`) |
| f<sub>SCK</sub>, host SPI clock | | | f<sub>clk</sub>/16 | | See Section 5.5 |
| I/O signalling | | 3.3 | | V | CMOS. V<sub>IH</sub>, V<sub>IL</sub>, V<sub>OH</sub>, V<sub>OL</sub>: not specified (not published) |

### 5.3 I/O pad characteristics

Simulated / PDK model values, not measured silicon. No IHP silicon of this shuttle had been measured when this was
written [R9, R10].

| Parameter | Conditions | Slow | Nom | Fast | Unit | Source |
|---|---|---|---|---|---|---|
| Output sink current, `IOPadOut30mA` / `IOPadInOut30mA` | | 17.4 | 30.0 | 46.0 | mA | [R6] |
| Output source current, same cells | | 17.3 | 30.0 | 47.8 | mA | [R6] |

| Parameter | Conditions | Rise | Fall | Unit | Source |
|---|---|---|---|---|---|
| Output transition | 2 pF, typ 1.2 V / 3.3 V / 25 °C | 0.66 | 1.00 | ns | [R6] |
| Output transition | 14 pF, same | 2.08 | 2.02 | ns | [R6] |
| Output transition | 30 pF, same | 3.92 | 3.64 | ns | [R6] |

| Parameter | Conditions | Value | Unit | Source |
|---|---|---|---|---|
| Output pad delay (c2p to pad, cell_rise) | Liberty typ, 2 pF | about 1.83 | ns | [R7] |
| Output pad delay (c2p to pad, cell_rise) | Liberty typ, 40 pF | about 4.3 | ns | [R7] |
| Input pad delay (pad to p2c) | Liberty typ | about 0.22-0.69 | ns | [R7] |
| Input pin capacitance, `IOPadIn` | Liberty typ, cell model | 0.234 | pF | [R7] |
| Input pin capacitance, `IOPadInOut30mA` | Liberty typ, cell model | 0.384 | pF | [R7] |
| Maximum output load | PDK documentation | 4.53 | pF | [R6] |
| Maximum output load | current Liberty file | 40 | pF | [R7] |
| Input pad bandwidth | simulated, SLOW_ROOM corner | "200 MHz operation is not a problem" | | [R8] |
| V<sub>IH</sub>, V<sub>IL</sub>, V<sub>OH</sub>, V<sub>OL</sub>, ESD, 5 V tolerance | | not specified (not published) | | |

Notes:
- The two maximum-output-load values conflict: the PDK documentation page gives 4.53 pF and the current Liberty file
  gives 40 pF.
- The input threshold is not centred, so the duty cycle of a received clock or signal depends on its edge rate
  [R8].

### 5.4 Sign-off corners and physical verification

| Corner | Supply | Temperature | Setup slack at 22 ns | Hold slack |
|---|---|---|---|---|
| Slow | 1.08 V | 125 °C | +0.19 ns | +0.61 ns |
| Typical | 1.20 V | 25 °C | +8.25 ns | +0.37 ns |
| Fast | 1.32 V | -40 °C | +9.59 ns | +0.23 ns |

| Check | Result |
|---|---|
| Detailed routing (OpenROAD) | 0 violations |
| Layout rules | Tiny Tapeout precheck (KLayout DRC deck, pins, boundary) passed. The flow's own Magic and KLayout DRC steps are off in Tiny Tapeout's configuration |
| LVS (Magic, Netgen) | 0 errors, with the SRAM macro and the cells as black boxes |
| Antenna | 0 violating nets |
| Supplies, shorts and SRAM ports, on the GDS | SRAM supplies on `VPWR` / `VGND`, no supply short, 190 of 190 SRAM ports connected (`tools/layout`) |
| Simulation of the netlist extracted from the GDS | cocotb gate-level suite, `docs/VERIFICATION.md` section 5.1 |
| IR drop | **not reported**: the flow's power-grid analysis does not handle the SRAM stripe recipe and gives 12,839 warnings |
| Static timing | setup and hold met at all three corners; the slow corner's setup closes with 0.19 ns, hold with 0.23 ns |

All figures are of the version 4.9 build that is submitted (the `gds` workflow on GitHub, commit `6cfad08`), [`signoff/metrics.json`](signoff/metrics.json). No silicon exists.

Flow: LibreLane (Tiny Tapeout `tt-gds-action` for ihp-sg13cmos5l). Constraints: `src/protoweave.sdc`, 0.25 ns setup
uncertainty, 0.05 ns hold uncertainty, 0.15 ns clock transition, ±5 % timing derate.

### 5.5 Timing requirements

| Parameter | Min | Max | Unit | Notes |
|---|---|---|---|---|
| Host SCK frequency | | f<sub>clk</sub>/16 | | Architectural rule. SCK = f<sub>clk</sub>/8 has been simulated for the USB low-speed RX drain but not measured on silicon |
| CS_n during a frame | | | | Low for the whole frame (Section 7.1) |
| `rst_n` low at power-up | | | | Required: the flip-flops do not start at a known value. Hold low while the clock starts, then release (`docs/info.md`). A minimum low time is not specified |
| SPI controller program clock divider (`spi_ctrl`) | 2 | | | Because inputs pass a 2-flop synchroniser |

### 5.6 Switching characteristics

Timing is met at 22 ns (45.45 MHz) in post-route static timing analysis at all three corners: setup slack +0.19 ns
(slow), hold slack +0.23 ns (fast), 0 routing violations (LibreLane 3.1.0rc1, version 4.9; Section 5.4). At 20 ns (50 MHz)
the typical corner has +6.25 ns and the fast corner +7.59 ns of setup slack; the slow corner of this
build misses 20 ns by about 1.8 ns, so at 1.08 V and 125 °C it is rated for 45.45 MHz (about 45.8 MHz is its limit).

| Parameter | Corner | Min | Typ | Max | Unit |
|---|---|---|---|---|---|
| **Clock frequency** f<sub>clk</sub> | Slow (1.08 V, 125 °C) | | | 45.45 | MHz |
| | Typical (1.20 V, 25 °C) | | | 50 | MHz |
| | Fast (1.32 V, -40 °C) | | | 50 | MHz |
| Clock period t<sub>clk</sub> | slow corner | 22 | | | ns |
| | typical and fast corners | 20 | | | ns |

The platform clock is generated by the demo board's RP2350; Tiny Tapeout has measured it at 60 MHz, +92 ppm on one
board [R9, R10]. So the limit on f<sub>clk</sub> is the core's f<sub>clk</sub> max of the timing analysis above, not the board.

**Platform I/O timing (TT estimate, not measured).** No IHP silicon has been measured yet.

| Parameter | Value | Source |
|---|---|---|
| Round trip through the pads and the TT multiplexer | about 10-11 ns | [R4, R9, R10] |
| Maximum I/O frequency | around 66 MHz | [R4, R9, R10] |
| Pin-to-pin variance | about 2 ns | [R4, R9, R10] |
| Demo board clock | confirmed OK at 60 MHz (RP2350 PWM) | [R9, R10] |

| Parameter | Value | Notes |
|---|---|---|
| SM step rate | f<sub>clk</sub>/4 per SM | 12.5 M steps/s at 50 MHz; 12 M at 48 MHz |
| SM tick | 4 x clkdiv clocks | clkdiv = integer + fraction/256 |
| Instruction duration | 1 tick + `delay` (0-31) ticks | A stalled instruction counts its delay only after it completes |
| Host access latency to an SM register, FIFO or IMEM | ≤ 4 clocks | Applied when the target SM comes round |
| Input synchroniser latency | 2 clocks | All `ui_in`, `uio_in` |
| Fast lane unit period | 1 to 256 clocks | A Manchester half-bit, otherwise a bit. Manchester reception: up to 127 |
| Fast lane receive sampling | 2 samples per clock | Rising and falling edge (80 M samples/s at 40 MHz) |
| SRAM access time | 7.7 ns | Slow corner; registered, not in the execute path |
| Multiply-accumulate throughput | 24 clocks per word | Measured in simulation; 512 words take about 12 k clocks |
| March C- MBIST, 1024 words | 47.5 k clocks | Measured in simulation (about 1 ms at 45 MHz) |
| Learned engine table clear (mode 5) | 512 clocks | |
| Learned engine minimum slot | 30 clocks | Each slot needs at most 24 clocks of SRAM accesses |

### 5.7 I/O timing budgets (SDC)

The constraints in `src/protoweave.sdc` describe the I/O path of the Tiny Tapeout multiplexer and pads.

| Ports | Constraint | Value |
|---|---|---|
| `ui_in[*]`, `uio_in[*]` (asynchronous; 2-flop synchronisers) | `set_max_delay` pad to first flop, clock latency ignored | 0.5 x t<sub>clk</sub> |
| `rst_n`, `ena` (synchronous) | `set_input_delay` | 0.25 x t<sub>clk</sub> |
| `uo_out[*]`, `uio_out[*]`, `uio_oe[*]` (registered) | `set_output_delay` | 0.30 x t<sub>clk</sub> |
| Inputs | driving cell | `sg13cmos5l_buf_4` |
| Outputs | load | 0.006 pF |

### 5.8 Power consumption

| Parameter | Conditions | Value |
|---|---|---|
| Total power | Typical corner (1.20 V, 25 °C), f<sub>clk</sub> = 45.45 MHz, default activity, as the flow reports it | 15.0 mW |
| Internal power | same | 12.5 mW |
| Switching power | same | 2.5 mW |
| Leakage power | same | 35 µW |
| Radio transmitting into a loop (`docs/RADIO.md`) | I/O supply 3.3 V, two 30 mA pads, 100 ohm in series, SPICE | 52 mW more, about 24 mW of it on the die |

**SRAM enable duty** (fraction of clocks with the SRAM enabled, golden model, `jx/men_duty.jl`):

| Workload | SRAM enabled |
|---|---|
| Reset, all SMs stopped | 0.0 % |
| `mixed.json`: UART TX 115200, UART RX 9600, SPI 1 MHz, I2C 100 kHz, waiting for data | 11.6 % |
| One UART TX at 115200 baud, sending continuously | 0.4 % |
| One SPI controller at 1.5 MHz (its maximum at 50 MHz), sending continuously | 12.0 % |

**Clock gating** (synthesis sweep of the 4.6 RTL, which had 4,809 flip-flops with the FIX engine; IHP typical
library. The 4.9 layout has 106 clock gates on 1,597 of 4,233 flip-flops):

| Minimum group width | Clock gates | Flip-flops gated | Cell area (µm²) |
|---|---|---|---|
| no gating | 0 | 0 of 4809 | 596,858 |
| **1 (used)** | **115** | **1894 (39.4 %)** | **570,615 (-4.4 %)** |
| 2 | 94 | 1873 | 573,269 |
| 4 | 85 | 1852 | 581,833 |
| 8 | 79 | 1824 | 578,937 |

Pre-CTS OpenSTA estimate at the typical corner, default activity, before SRAM enable gating: 13.8 mW without clock
gating, 9.7 mW with it (-30 %).

---

<a id="sec-6"></a>

## 6 Detailed description

### 6.1 Overview

| Block | Function | Host registers |
|---|---|---|
| Host SPI port | SPI mode-0 target; register and IMEM access | - |
| Barrel (SM0-SM3) | four state machines in a register ring | `0x400`-`0x43F` |
| Shared execute datapath | decode, ALU, CRC, shifters, FIFO and pin logic for the head SM | - |
| SRAM and multiplexer | 1024 x 32 SRAM; six clients, fixed priority | IMEM `0x000`-`0x3FF` |
| Global and pin logic | pin registers, open drain, synchronisers, TIME, ID, SMEN | `0x480`-`0x487` |
| Fast serial lane | full-rate SERDES | `0x488`-`0x492` |
| Multiply-accumulate coprocessor | vector multiply-accumulate mod 2<sup>32</sup> | `0x493`-`0x495` |
| Reserved (formerly the FIX engine) | reads 0, ignores writes | `0x496`-`0x49F` |
| Learned protocol engine | learns and replays responses | `0x4A0`-`0x4AB` |
| BIST and repair | MBIST, LBIST, QMAP, FENCE | `0x4B0`-`0x4B9` |

### 6.2 Functional block diagram

See Figure 1. The four SM states form a ring of registers. Each clock, the head of the ring (SM *s*) runs one step
of the shared execute datapath and its new state goes to the tail. The SRAM is read at the PC of the SM two places
behind the head (*s*+2) and its output is registered in `ir`, so the instruction is ready when that SM reaches the
head.

### 6.3 Feature description

#### 6.3.1 Barrel state machines

- Every SM steps exactly once every 4 clocks, in its own time base. The ring has no per-SM multiplexers; the only
  per-SM cost is the state registers.
- The fractional clock divider slows an SM down; nothing makes one faster. One SM tick = 4 x clkdiv clocks.
- The PC of a waiting SM does not change, so there are no fetch bubbles.
- Host writes to SM registers and FIFOs, RX FIFO pops, IMEM accesses and register read prefetches are held in one
  pending slot each and applied when the target SM comes round (at most 4 clocks).
- A register read waits for any pending RX pop, so streaming reads of the RX FIFO never see a word twice.
- SMEN updates every ring stage in the same clock, so SMs started together stay in step.
- The instruction register is duplicated: `irb` (stored inverted) feeds the operand fields of IN, OUT, MOV and ALU;
  `irc` (bits 0-4) feeds the JMP target, the SET immediate and the WAIT / PIN index.

**Per-SM resources**

| Resource | Size |
|---|---|
| Program | 256 x 32-bit instructions (one SRAM quarter) |
| General registers | X, Y, Z: 16 bit |
| Shift registers | ISR, OSR: 16 bit, with bit counters |
| Flags | Z (zero), C (carry / borrow / WAIT timeout) |
| FIFOs | TX (host to SM) and RX (SM to host): 4 x 16 bit each |
| CRC | 32-bit register, polynomial, check value, LSB- or MSB-first |
| Clock divider | 16-bit integer + 8-bit fraction |
| Wrap | wrap_bottom / wrap_top, free loop without an instruction |
| Shared | TIME (32-bit free-running counter), virtual pins v0-v7 |

#### 6.3.2 Shared execute datapath

Decode, ALU, CRC, shifters, FIFO logic and pin logic are instantiated once and used by the head SM each clock. The
datapath is 16 bits wide (X/Y/Z/ISR/OSR and FIFO words); CRC and TIME are 32 bits. Sharing one datapath gives four
full SMs for less area than two independent ones:

| Build | Std-cell area (Yosys) | Result |
|---|---|---|
| 4 SMs, 4 x 256x32 SRAM | 418k µm² | global routing overflow (Metal3 109 %) |
| 3 SMs, 3 x 256x32 SRAM | 320k µm² | detailed routing stalls |
| 2 SMs, 2 x 256x32 SRAM | 223k µm² | routes |
| **4 SMs barrel, 1 x 1024x32 SRAM** | **196k µm²** | routes, timing met (the first barrel build; this device has grown since, Section 11.2) |

#### 6.3.3 SRAM and SRAM multiplexer

One single-port 1024 x 32 SRAM holds all four programs (address = quarter << 8 | index). A quarter whose SM is
stopped is free for the other clients: each grant uses that quarter's fetch slot, one access every 4 clocks. Every
non-fetch request comes from its client's registers, so no client logic sits in front of the SRAM address in the
same clock.

| Priority | Client | Notes |
|---|---|---|
| 1 (highest) | Host program access | Only while the SM fetching from that quarter is stopped |
| 2 | Fast serial lane | Frame buffers |
| 3 | Learned protocol engine | Has a deadline (the next slot) |
| 4 | Multiply-accumulate coprocessor / MBIST | Two clients on one multiplexer input; they never run together |
| 5 | Instruction fetch | Running SMs; fetch of SM *s*+2 |

**Quarter map.** QMAP (`0x4B6`) gives the physical quarter of each SM (reset `0xE4`, identity). The physical quarter
of the SM in the fetch slot is a register (`q3`) loaded one clock ahead. The lane, the coprocessor, the learned
engine and the MBIST match their physical quarter against it. A quarter that no SM maps to has no fetch slot: it
cannot be accessed, and a host access to it blocks the pending slot (`formal/props/README.md`, finding 1).

**Enable gating.** The SRAM enable (`A_MEN`) is driven by the core and is off in every clock whose access nothing
would use. An instruction is fetched only if the SM will execute two clocks later: it is running, its instruction
is valid, no delay is pending and its divider ticks (or SMEN resets the divider phase in that clock). A stopped SM
is never fetched. Host, lane, coprocessor, learned-engine and MBIST accesses enable the SRAM. The macro holds its
output while disabled.

#### 6.3.4 Host SPI port

SPI mode 0 target on `ui_in[7]` (CS_n), `ui_in[6]` (SCK), `ui_in[5]` (MOSI) and `uo_out[7]` (MISO). The three inputs
pass the 2-flop synchroniser and SCK edges are detected in the `clk` domain.
Frames are described in Section 7.1.

Host bandwidth: 16 payload bits per 32-bit FIFO word; about 1.5 Mb/s of payload at 48 MHz with SCK = f<sub>clk</sub>/16,
before FSTAT polling.

#### 6.3.5 Pin space and pin merge

| Pin-space index | Signal | SM access |
|---|---|---|
| 0-7 | `uio[7:0]` | read / write / direction; per-pin open drain via ODMASK |
| 8-14 | `uo_out[6:0]` | write (read back) |
| 15 | `uo_out[7]` = host MISO | read only |
| 16-23 | `ui_in[7:0]` (`ui_in[7:5]` are the host port) | read |
| 24-31 | virtual pins v0-v7 | read / write; host reads them through PINS |

- When two SMs write the same pin in one clock, the higher-numbered SM wins.
- Host writes to PINOUT / PINOE are applied first, then the head SM's pin writes.
- The lane drives its TX pins while it transmits and then releases them to the SMs.
- The learned engine drives its pins A and B push-pull in run mode, or pulls pin A low on an open-drain pin.
- `src/project.v` samples `{ui_in, uio_in}` on the falling edge of `clk` for the lane receiver; the core synchronises
  that sample with two rising-edge stages.

#### 6.3.6 Fast serial lane

```
 TX: buffer word -> bits (LSB first) -> CRC, stuffing -> NRZ / NRZI / Manchester -> end-of-packet line states
 RX: half-clock edge detector -> clock recovery -> NRZ / NRZI / Manchester decode -> unstuff -> sync match
     -> CRC check -> 32-bit words -> buffer
```

| Feature | Description |
|---|---|
| Buffers | Any quarter whose SM is stopped is a 256-word (1 KB) buffer; a frame may run into the next stopped quarter. Host accesses buffers through the IMEM addresses |
| Line codes | NRZ; NRZI (a 0 toggles the line); Manchester (802.3: a 1 is low then high). Optional inversion |
| Unit period | 1-256 clocks (Manchester reception: up to 127) |
| Bit stuffing | after six 1s (USB) |
| CRC | reflected, any polynomial up to 32 bits; generated on TX, residue-checked on RX; leading bytes can be excluded. Reset: Ethernet CRC-32 |
| Receive clocking | Manchester: first-order clock recovery, each accepted mid-bit edge moves the prediction by half its error. NRZ / NRZI: bit phase restarts at each edge, programmable sample point |
| Frame start / end | 32-bit sync word under a mask; ends after a programmable time without edges, or on SE0 (two pins low) |
| Transmit end | two programmable line states with durations (TP_IDL for 10BASE-T; SE0 then J for USB), then the pins return to the SMs |
| Control | host registers, or an SM: `mov lcmd, x`, `mov x, lstat`, `mov x, llen` |
| 10BASE-T at 40 MHz | half-bit = 2 clocks, exact 50 ns transmit edges; receiver tested with ±10 ns random edge jitter and ±100 ppm |

#### 6.3.7 Vector multiply-accumulate coprocessor (mod 2<sup>32</sup>)

Computes `acc[j] = acc[j] + w * src[j]` (or `acc[j] = w * src[j]` for the first vector), j = 0 .. n-1, modulo
2<sup>32</sup>, on words of the SRAM. It can serve as the linear part of an LWE homomorphic scheme: on LWE
ciphertexts with q = 2<sup>32</sup>, this adds encrypted values and multiplies them by plain weights without the
key. It does not multiply two ciphertexts, and it checks nothing: it is arithmetic, not authentication.

| Parameter | Value |
|---|---|
| Multiplier | shift-add, 2 bits per clock: 16 clocks per word, overlapped with SRAM reads |
| SRAM accesses per word | 3 (read src, read acc, write acc) |
| Throughput | 24 clocks per word (measured in simulation) |
| Maximum vector | 512 words (n = 511) with src and acc in two quarters each (all four SMs stopped) |

No security level is claimed. The LWE parameters used in the tests and in `tools/pwcop.py` are for experiments; see
`docs/COPROCESSORS.md`. A weight written by the host is visible on the SPI bus.

#### 6.3.8 Learned protocol engine

Watches a teacher device answer a master on one or two pins (A, B), learns, and then answers in its place. A third
pin must tell the engine when the teacher is driving. The engine has been tested only in simulation, against a
simulated device model: the in-core test covers USB low speed (12 transactions); I2C and CAN were learned in the
stand-alone model study (`docs/LEARNED_PROTOCOLS.md`, "Limits").

| Mode (MODE register) | Name | Action |
|---|---|---|
| 0 | idle | |
| 1 | timing | Learns the slot period to 1/16 clock from bus edges |
| 2 | sync | Learns the first 8 symbols of each frame, kept only if every frame agrees |
| 3 | train | The teacher's drive is the target for each slot; fills tables T0 and T1 |
| 4 | run | Drives the predicted levels at each slot boundary |
| 5 | clear | Clears both tables (512 clocks) |

| Resource | Description |
|---|---|
| T0 | direct-mapped, indexed by (field, destuffed position); 2048 four-bit entries |
| T1 | exception table: 2-way set-associative hash table, 16-bit entries (12-bit tag of a 20-bit hash) |
| SRAM | two quarters of stopped SMs, selected by CFG[12:11] (T1 in the first, T0 in the next) |
| Pins | A, B and the teacher-drives pin: any pins of the pin space |

Hyper-parameters (history length K, `pos` in the key, field start, stuff rule, table order) are chosen by a host
search; see `docs/LEARNED_PROTOCOLS.md`.

#### 6.3.9 Built-in self-test and repair

Tiny Tapeout inserts no scan chains; all test is built in and the host reads the results over SPI.

| Engine | Covers | Method |
|---|---|---|
| MBIST | SRAM stuck-at, transition and address-decoder faults; bit coupling with four backgrounds | March C- (10N): `{w0} up(r0,w1) up(r1,w0) down(r0,w1) down(r1,w0) {r0}` over BRANGE; bad 32-word block map, failure count, first failing word and syndrome |
| QMAP repair | bad SRAM quarter | SM k fetches from physical quarter QMAP[2k+1:2k] |
| FENCE | holding an SM stopped | a fenced SM is held stopped; SMEN and CTRL cannot start it; it never drives a pin. It does not repair a logic fault (below) |
| LBIST | go/no-go check of the SM state registers and the shared datapath | 32-bit MISR, `misr = (misr >> 1) ^ (lsb ? 0xEDB88320 : 0) ^ sig`, once per barrel turn, while `programs/selftest.pws` runs; expected signature from the golden model |
| Software repair | bad words inside a good quarter | host places programs and buffers around bad blocks from BMAP |

Limits:
- The four SMs are not four separate sets of flip-flops. Their state rotates through four shared ring stages, one
  stage per clock, and all use one execute datapath. A stuck flip-flop in a ring stage or in the datapath affects
  all four SMs. The LBIST signature detects such a fault but cannot attribute it to one SM, and FENCE cannot work
  around it.
- A quarter that QMAP maps out cannot be accessed, and a host access to it blocks the pending slot (Section 6.3.3).
- QMAP and FENCE are registers (no fuses), so the test is repeated at every power-up.
- The SRAM macro has no spare rows or columns.
- There is no ATPG coverage figure.

#### 6.3.10 Clock gating and power

- Synthesis inserts an IHP integrated clock gate (`sg13cmos5l_lgcp_1`, latch based) on every group of flip-flops
  that shares an enable, down to a single flip-flop (`SYNTH_CLOCKGATE_MIN_WIDTH = 1`): host port and pending
  accesses, lane, coprocessor, learned engine, BIST and repair registers, pin registers.
- Not gated: the SM ring registers (they rotate every clock), the 16 falling-edge input samples, the 2-flop input
  synchronisers and the pad output registers.
- The SRAM enable is gated per access (Section 6.3.3).

### 6.4 Device functional modes

| Mode | Entry | Description |
|---|---|---|
| Reset | `rst_n` low | All SMs stopped, pins released (PINOE = 0), registers at reset values |
| SM stopped | CTRL[0] = 0, SMEN bit = 0, HALT, or FENCE | IMEM of its quarter writable by the host; quarter available to lane, coprocessor, learned engine and MBIST |
| SM running | CTRL[0] = 1 or SMEN | Executes its program; host IMEM access to its quarter waits |
| Lane transmit / receive | LTX / LRX write or `mov lcmd` | Uses a stopped quarter as buffer |
| Learned engine | MODE = 1-5 | Uses two stopped quarters |
| MBIST | BCTL[0] write | Run with all SMs stopped and QMAP at identity |

---

<a id="sec-7"></a>

## 7 Programming

### 7.1 Host SPI protocol

SPI mode 0 (CPOL = 0, CPHA = 0), MSB first, SCK ≤ f<sub>clk</sub>/16, CS_n low for the whole frame. Addresses are
16-bit word addresses; data words are 32 bits, MSB first.

| Command | Operation | Frame (bytes on MOSI) |
|---|---|---|
| `0x02` | Write, address auto-increment | `02 AH AL D0[31:24] D0[23:16] D0[15:8] D0[7:0] D1 ...` |
| `0x12` | Write, no increment (FIFO streaming) | `12 AH AL D0 D1 ...` |
| `0x0B` | Read, address auto-increment | `0B AH AL 00` then 4 bytes per word clocked out on MISO |
| `0x1B` | Read, no increment (FIFO streaming) | `1B AH AL 00` then 4 bytes per word |

- A read has one dummy byte after the address. The first data bit (bit 31) is on MISO after the falling SCK edge
  that ends the dummy byte.
- Any other command byte is ignored until CS_n returns high.
- A read of RXFIFO pops the word only once it is clocked out. A push to a full TX FIFO is dropped.
- Example: the frame `0B 04 85 00` followed by 4 dummy bytes returns `4A 58 50 57` (ID, "JXPW").

![Host SPI frames](datasheet/spi_timing.svg)

*Figure 3. Host SPI write and read frames.*

### 7.2 Memory map

![Host address map](datasheet/memory_map.svg)

*Figure 4. Host address map.*

| Address range | Region | Notes |
|---|---|---|
| `0x000`-`0x3FF` | IMEM | physical quarter << 8 \| index; quarter k belongs to SM k at reset. Accessible only while the SM fetching from that quarter is stopped |
| `0x400 + 16*sm + r` | SM registers | sm = 0-3, r = 0-15 |
| `0x480`-`0x487` | Global registers | r = 0-7 |
| `0x488`-`0x492` | Fast serial lane | r = 8-18 |
| `0x493`-`0x495` | Multiply-accumulate coprocessor | r = 19-21 |
| `0x496`-`0x49F` | Reserved (formerly the FIX engine) | r = 22-31; read 0, ignore writes |
| `0x4A0`-`0x4AB` | Learned protocol engine | 16-bit registers |
| `0x4B0`-`0x4B9` | Self-test and repair | |
| others | Reserved | |

---

<a id="sec-8"></a>

## 8 Register map

Access types: R/W = read and write; RO = read only; WO = write only; W/R = write and read have different meanings
(both given). "-" in the reset column: not given in the sources. Reset values are from the golden model
(`jx/pw_core.jl`, `jx/pw_bist.jl`, `jx/learn/lpe.jl`) unless stated.

### 8.1 State-machine registers (`0x400 + 16*sm + r`)

| r | Name | Access | Reset | Description |
|---|---|---|---|---|
| 0 | CTRL | W/R | `0x00000000` | Enable, restart, clear FIFOs; status |
| 1 | CLKDIV | R/W | `0x00010000` | Clock divider |
| 2 | PINCTRL | R/W | `0x00000000` | Pin group bases and counts |
| 3 | EXECCTRL | R/W | `0x0000FF00` | Wrap range, jump pin, side-set mode |
| 4 | SHIFTCTRL | R/W | `0x00000003` | Shift direction, autopush / autopull, thresholds |
| 5 | TXFIFO | W/R | `0x00000000` | Write pushes; read returns the TX level |
| 6 | RXFIFO | RO | `0x00000000` | Read pops (0 when empty) |
| 7 | FSTAT | RO | `0x00000000` | FIFO levels and flags |
| 8 | CRCPOLY | R/W | `0xEDB88320` | CRC polynomial |
| 9 | CRC | R/W | `0x00000000` | CRC register |
| 10 | CRCCFG | R/W | `0x00000000` | CRC bit order |
| 11 | CRCCHK | R/W | `0xDEBB20E3` | Value tested by `jmp crcok` |
| 12 | X | R/W | `0x00000000` | X register |
| 13 | Y | R/W | `0x00000000` | Y register |
| 14 | Z | R/W | `0x00000000` | Z register |
| 15 | ISROSR | R/W | `0x00000000` | ISR and OSR |

**CTRL (r = 0)**

| Bits | Field | Access | Description |
|---|---|---|---|
| 0 | EN | R/W | 1 = SM running. HALT clears it |
| 1 | RESTART | WO | 1 = restart at PC = [15:8]: clears delay, stall, shift counters and divider phase |
| 2 | CLRFIFO | WO | 1 = clear TX and RX FIFOs |
| 2 | STALLED | RO | Last attempted instruction stalled |
| 15:8 | PC | W/R | Write: restart PC (with RESTART). Read: current PC |
| 20:16 | DLY | RO | Remaining delay ticks |

**CLKDIV (r = 1)**

| Bits | Field | Description |
|---|---|---|
| 31:16 | INT | Integer part (0 = 1) |
| 15:8 | FRAC | Fraction / 256 |

**PINCTRL (r = 2)**

| Bits | Field | Description |
|---|---|---|
| 4:0 | OUT_BASE | First pin of `out pins` / `mov pins` |
| 10:5 | OUT_COUNT | Number of out pins |
| 15:11 | SET_BASE | First pin of `set pins` |
| 18:16 | SET_COUNT | Number of set pins |
| 23:19 | SIDE_BASE | First side-set pin |
| 26:24 | SIDE_COUNT | Number of side-set pins |
| 31:27 | IN_BASE | First pin of `in pins` |

**EXECCTRL (r = 3)**

| Bits | Field | Description |
|---|---|---|
| 7:0 | WRAP_BOTTOM | `.wrap_target` address (reset 0) |
| 15:8 | WRAP_TOP | `.wrap` address (reset 255) |
| 20:16 | JMP_PIN | Pin tested by `jmp pin` / `jmp !pin` |
| 21 | SIDE_PINDIR | 1 = side-set drives pin directions |

**SHIFTCTRL (r = 4)**

| Bits | Field | Description |
|---|---|---|
| 0 | IN_RIGHT | ISR shifts right (reset 1) |
| 1 | OUT_RIGHT | OSR shifts right (reset 1) |
| 2 | AUTOPUSH | Push ISR at the threshold |
| 3 | AUTOPULL | Pull OSR at the threshold |
| 8:4 | PUSH_TH | Autopush threshold in bits (0 = 16) |
| 13:9 | PULL_TH | Autopull threshold in bits (0 = 16) |

**TXFIFO (r = 5), RXFIFO (r = 6)**

| Register | Bits | Access | Description |
|---|---|---|---|
| TXFIFO | 15:0 | WO | Push one 16-bit word (dropped if the FIFO is full) |
| TXFIFO | 2:0 | RO | TX FIFO level |
| RXFIFO | 15:0 | RO | Pop one 16-bit word; 0 when empty |

**FSTAT (r = 7)**

| Bits | Field | Description |
|---|---|---|
| 7:0 | TXLEVEL | Words in the TX FIFO (0-4) |
| 15:8 | RXLEVEL | Words in the RX FIFO (0-4) |
| 16 | Z | ALU zero flag |
| 17 | C | ALU carry / WAIT timeout flag |

**CRCCFG (r = 10)**

| Bits | Field | Description |
|---|---|---|
| 5 | MSB | 1 = MSB-first CRC form |

**ISROSR (r = 15)**

| Bits | Field | Description |
|---|---|---|
| 31:16 | ISR | Input shift register |
| 15:0 | OSR | Output shift register |

### 8.2 Global registers (`0x480`-`0x487`)

| Address | Name | Access | Reset | Bits | Description |
|---|---|---|---|---|---|
| `0x480` | PINOUT | R/W | `0x00000000` | 31:0 | Host-written pin values (pin-space order; pins 0-14 and 24-31 are writable) |
| `0x481` | PINOE | R/W | `0x00` | 7:0 | Host-written directions of `uio[7:0]` (1 = output) |
| `0x482` | PINS | RO | - | 31:0 | Current pin levels (synchronised), pin-space order |
| `0x483` | ODMASK | R/W | `0x00` | 7:0 | Open-drain pins among `uio[7:0]` |
| `0x484` | TIME | RO | `0x00000000` | 31:0 | Free-running clock counter |
| `0x485` | ID | RO | `0x4A585057` | 31:0 | "JXPW" |
| `0x486` | SMEN | W/R | `0x0` | 3:0 | Write: enable mask (start SMs together). Read: current enables |
| | | WO | | 11:8 | Divider phase reset for the selected SMs |
| `0x487` | VERSION | RO | `0x00040900` | 31:0 | Core version 4.9 (4.8: `0x00040800`, 4.7: `0x00040700`, 4.6: `0x00040600`) |

### 8.3 Fast serial lane registers (`0x488`-`0x492`)

| Address | Name | Access | Reset | Description |
|---|---|---|---|---|
| `0x488` | LMODE | R/W | `0x00000000` | Line code, CRC and timing |
| `0x489` | LPINS | R/W | `0x00000000` | Pin selection |
| `0x48A` | LTX | W/R | `0x00000000` | Transmit command / status |
| `0x48B` | LRX | W/R | `0x00000000` | Receive command / status |
| `0x48C` | LSYNC | R/W | `0x00000000` | Sync word (newest decoded bit is bit 31) |
| `0x48D` | LSMASK | R/W | `0x00000000` | Sync mask |
| `0x48E` | LEOP | R/W | `0x00000000` | End-of-packet states and RX idle end |
| `0x48F` | LSTAT | W/R | `0x00000000` | Status; abort / disarm |
| `0x490` | LCRCPOLY | R/W | `0xEDB88320` | CRC polynomial (reflected) |
| `0x491` | LCRCINIT | R/W | `0xFFFFFFFF` | CRC initial value |
| `0x492` | LCRCCHK | R/W | `0xDEBB20E3` | CRC residue of a good frame |

**LMODE (`0x488`)**

| Bits | Field | Description |
|---|---|---|
| 1:0 | CODE | 0 NRZ, 1 NRZI, 2 Manchester |
| 2 | INV | Invert the line |
| 3 | STUFF | Bit stuffing after six 1s |
| 4 | TXCRC | TX appends the CRC |
| 7:5 | CRCBYTES | CRC bytes (0 = 4) |
| 11:8 | TXSKIP | TX bytes before the CRC starts |
| 15:12 | RXSKIP | RX bytes after sync before the CRC starts |
| 23:16 | UNIT | Unit period - 1, in clocks (Manchester half-bit, otherwise a bit) |
| 31:24 | RXTIM | In half-clocks. Manchester: earliest next mid-bit edge after the predicted one. NRZ / NRZI: sample point after an edge |

**LPINS (`0x489`)**

| Bits | Field | Description |
|---|---|---|
| 4:0 | TXP | TX P pin |
| 9:5 | TXN | TX N pin |
| 10 | NINV | Drive N = !P |
| 11 | OE | Drive the output enables |
| 20:16 | RXP | RX pin |
| 28:24 | RXN | Second RX pin |
| 29 | SE0 | End of packet on SE0 (both RX pins low) |

**LTX (`0x48A`)**

| Bits | Access | Description |
|---|---|---|
| 11:0 | WO | Bytes to send |
| 25:16 | W/R | Start word (kept for `lcmd`) |
| 31 | WO | Start |
| 9:0 | RO | Next word |

**LRX (`0x48B`)**

| Bits | Access | Description |
|---|---|---|
| 9:0 | W/R | Write: start word. Read: next word |
| 26:16 | W/R | End word (exclusive) |
| 31 | WO | Arm |

**LEOP (`0x48E`)**

| Bits | Field | Description |
|---|---|---|
| 1:0 | TXEND1 | TX end state 1 (bit 0 P, bit 1 N) |
| 7:2 | TXEND1_UNITS | Duration of state 1, units |
| 9:8 | TXEND2 | TX end state 2 |
| 15:10 | TXEND2_UNITS | Duration of state 2, units |
| 31:16 | RXIDLE | RX frame ends after this many clocks without an edge |

**LSTAT (`0x48F`)**

| Bits | Access | Description |
|---|---|---|
| 0 | RO | TX busy |
| 1 | RO | RX armed |
| 2 | RO | In a frame |
| 3 | RO | Frame done |
| 4 | RO | CRC good |
| 5 | RO | Overflow |
| 6 | RO | Stuffing error |
| 31:16 | RO | Frame bits after the sync word |
| 30 | WO | Disarm RX |
| 31 | WO | Abort TX |

### 8.4 Multiply-accumulate coprocessor registers (`0x493`-`0x495`)

| Address | Name | Access | Reset | Bits | Description |
|---|---|---|---|---|---|
| `0x493` | HEA | R/W | - | 9:0 | Accumulator start word |
| | | | | 25:16 | Source start word |
| `0x494` | HEW | R/W | - | 31:0 | Weight (two's complement, mod 2<sup>32</sup>) |
| `0x495` | HEC | W/R | - | 10:0 | Write: words (n + 1 for an LWE ciphertext). Read: words left |
| | | WO | | 30 | First vector (acc = w·src, no add) |
| | | WO | | 31 | Start |
| | | RO | | 16 | Busy |
| | | RO | | 17 | Done |

### 8.5 Reserved registers (`0x496`-`0x49F`)

| Address | Name | Access | Reset | Bits | Description |
|---|---|---|---|---|---|
| `0x496`-`0x49F` | - | RO | `0x00000000` | 31:0 | Reserved, formerly the FIX engine (removed in core version 4.7). Read 0, ignore writes |

### 8.6 Learned protocol engine registers (`0x4A0`-`0x4AB`, 16 bit)

A write takes effect one clock later.

| Address | Name | Access | Reset | Bits | Description |
|---|---|---|---|---|---|
| `0x4A0` | MODE | W/R | `0x0000` | 2:0 | Write: 0 idle, 1 timing, 2 sync, 3 train, 4 run, 5 clear. Read: mode |
| | | RO | | 4 | In a frame |
| | | RO | | 5 | Responding |
| `0x4A1` | CFG | R/W | `0x0000` | 4:0 | K, history length |
| | | | | 5 | `pos` in the T1 key |
| | | | | 6 | T0 before T1 |
| | | | | 7 | Pin B used |
| | | | | 8 | Slots from pin B edges only (clock pin) |
| | | | | 9 | Open drain |
| | | | | 10 | Field on |
| | | | | 12:11 | First SRAM quarter |
| `0x4A2` | STUFF | R/W | `0x0000` | 7:0 | Stuff run (0 = none) |
| | | | | 15:8 | Field start `foff` |
| `0x4A3` | IDLE | R/W | `0x0008` | 7:0 | Equal symbols that end a frame |
| `0x4A4` | PER | R/W | `0x0000` | 15:0 | Slot period in 1/16 clock (learned in mode 1, or written) |
| `0x4A5` | SYNCW | R/W | `0x0000` | 15:0 | Sync pattern (8 symbols x 2 bits) |
| `0x4A6` | SYNCM | R/W | `0x0000` | 15:0 | Sync mask |
| `0x4A7` | ENTRIES | R/W | `0x0000` | 15:0 | Table entries written; a write clears this, CONFLICTS and LATE |
| `0x4A8` | CONFLICTS | RO (cleared by a write to ENTRIES) | `0x0000` | 15:0 | Entries that became conflicts |
| `0x4A9` | LATE | RO (cleared by a write to ENTRIES) | `0x0000` | 15:0 | Slots whose table work was late |
| `0x4AA` | NFR | R/W | `0x0000` | 15:0 | Frames seen in mode 2 (a written sync pattern needs 2 or more) |
| `0x4AB` | PINS | R/W | - | 4:0 | Pin A (pin-space index) |
| | | | | 9:5 | Pin B |
| | | | | 14:10 | Teacher-drives pin |

### 8.7 Self-test and repair registers (`0x4B0`-`0x4B9`)

| Address | Name | Access | Reset | Bits | Description |
|---|---|---|---|---|---|
| `0x4B0` | BCTL | W/R | `0x00000000` | 0 | Write: start March C- (clears the results). Read: busy |
| | | RO | | 1 | Done |
| | | RO | | 2 | Fail |
| | | RO | | 6:4 | March element |
| | | RO | | 25:16 | Current word |
| `0x4B1` | BBG | R/W | `0x00000000` | 31:0 | Data background |
| `0x4B2` | BRANGE | R/W | `0x03FF0000` | 9:0 | First word |
| | | | | 25:16 | Last word |
| `0x4B3` | BMAP | R/W | `0x00000000` | 31:0 | Bad 32-word blocks (bit b = words 32b .. 32b + 31) |
| `0x4B4` | BFAIL | RO | `0x00000000` | 15:0 | Failing reads (saturating) |
| | | | | 25:16 | First failing word |
| `0x4B5` | BSYN | RO | `0x00000000` | 31:0 | First syndrome (read XOR expected) |
| `0x4B6` | QMAP | R/W | `0xE4` | 7:0 | [2k+1:2k] physical quarter of SM k |
| `0x4B7` | FENCE | R/W | `0x0` | 3:0 | SMs held stopped |
| `0x4B8` | BMISR | R/W | `0x00000000` | 31:0 | Signature (write: seed) |
| `0x4B9` | BMMASK | R/W | `0x0` | 3:0 | SMs compacted into the MISR |

---

<a id="sec-9"></a>

## 9 Instruction set

### 9.1 Instruction format

```
 31     27 26  25     21 20    16 15                               0
+---------+--+----------+--------+----------------------------------+
|   op    |SE| side val | delay  |            operands              |
+---------+--+----------+--------+----------------------------------+
```

| Field | Bits | Description |
|---|---|---|
| op | 31:27 | Opcode |
| SE | 26 | Side-set enable: side-set pins take the side value in the same tick (side-set wins over the instruction's own pin write) |
| side val | 25:21 | Side-set value (pin values, or directions with `.sideset ... pindirs`) |
| delay | 20:16 | Idle ticks after the instruction (0-31) |
| operands | 15:0 | Per opcode |

### 9.2 Opcode summary

| op | Mnemonic | Operand fields |
|---|---|---|
| 0 | `jmp [cond,] label` | cond [15:12], target [7:0] |
| 1 | `wait pol pin\|gpio idx [timeout]` | pol [15], relative to in_base [13], timeout [12] (counts down Y, sets C on timeout), index [4:0] |
| 2 | `in src, n [crc]` | src [15:13], also feed CRC [12], count [3:0] (0 = 16) |
| 3 | `out dst, n [crc]` | dst [15:13], CRC [12], count [3:0] |
| 4 | `push [iffull] [block\|noblock]` | iffull [6], block [5] |
| 5 | `pull [ifempty] [block\|noblock]` | ifempty [6], block [5] |
| 6 | `mov dst, [!\|~\|::\|bswap] src` | dst [15:12], op [11:10] (none, invert, bit-reverse, byte-swap), src [3:0] |
| 7 | `set dst, imm` | dst [15:13], 13-bit immediate |
| 8 | `setp/dirp/togp pin, v` | kind [15:14] (value, direction, toggle), value [8], absolute pin [4:0] |
| 9 | `add/sub/and/or/xor/shl/shr/cmp/tst/par/ld dst, src\|imm` | aop [15:12], dst [11:10], imm flag [9], imm8 or src [7:0]; sets Z, C |
| 10 | `crc src` | feeds bit 0 of src into the CRC: src [15:13] (x, y, z, isr, osr, pins, null) |
| 11 | `halt` | stops the SM (host sees it in CTRL) |

`nop` is `mov y, y`.

### 9.3 Jump conditions

| Code | Condition | Code | Condition |
|---|---|---|---|
| 0 | always | 8 | `!pin` (jmp_pin low) |
| 1 | `!x` (X == 0) | 9 | `z` (Z flag) |
| 2 | `x--` (X != 0, post-decrement) | 10 | `nz` |
| 3 | `!y` | 11 | `c` (carry / wait timeout) |
| 4 | `y--` | 12 | `nc` |
| 5 | `x!=y` | 13 | `txne` (TX FIFO not empty) |
| 6 | `pin` (EXECCTRL jmp_pin high) | 14 | `z--` (Z register != 0, post-decrement) |
| 7 | `!osre` (OSR not empty) | 15 | `crcok` (CRC == CRCCHK) |

### 9.4 Sources and destinations

| Instruction | Operands |
|---|---|
| `in` source | pins (from in_base), x, y, null, z, time, isr, osr |
| `out` destination | pins (out_base / out_count), x, y, null, pindirs, pc, isr, z |
| `mov` destination | pins, x, y, z, isr, osr, pc, pindirs, crc, crchi, lcmd (lane command: bit 15 = transmit [11:0] bytes from the LTX start word; bit 14 = arm the receiver at buffer word [9:0]) |
| `mov` source | pins, x, y, z, pinshi, isr, osr, null, status, crc, time, rawpins (unsynchronised), pc, crchi, lstat (LSTAT[15:0]), llen (LSTAT[31:16]) |
| `set` destination | pins (set_base / set_count), x, y, z, pindirs |

### 9.5 Assembler directives (`tools/pwasm.py`)

| Directive | Sets |
|---|---|
| `.program name` | program name |
| `.define NAME expr` | constant (overridden by `-D`) |
| `.clkdiv f` | CLKDIV (fractional) |
| `.out base count`, `.set base count`, `.in base` | PINCTRL |
| `.sideset base count [pindirs]` | PINCTRL side-set, EXECCTRL SIDE_PINDIR |
| `.jmp_pin pin` | EXECCTRL JMP_PIN |
| `.shift in=left\|right out=left\|right autopush=n autopull=n` | SHIFTCTRL |
| `.crc poly= width= msb check= init=` | CRCPOLY, CRCCFG, CRCCHK, CRC |
| `.od mask` | ODMASK |
| `.init_pins mask value`, `.init_dirs mask value` | PINOUT, PINOE before start |
| `.wrap_target`, `.wrap` | EXECCTRL wrap range |

Expressions accept pin names (`uio0`, `uo3`, `ui1`, `v0`), labels and `+ - * // % << >> | & ^ ~`. The assembler
refuses programs over 256 instructions. Output is JSON (words, SM registers, globals) and optionally a hex image.

---

<a id="sec-10"></a>

## 10 Application and implementation

### 10.1 Typical application: four protocols at once

The protocol compiler example `examples/protocols/mixed.md` maps four interfaces to the four SMs at a 50 MHz clock:

| SM | Channel | Protocol | Pins | Parameters | Achieved rate (error) |
|---|---|---|---|---|---|
| 0 | console | `uart_tx` | tx = uo0 | 115200 baud | 115207 (0.006 %) |
| 1 | gps | `uart_rx` | rx = ui0 | 9600 baud, 7 data bits, even parity | 9600.15 (0.002 %) |
| 2 | flash | `spi_ctrl` | sck = uo1, mosi = uo2, miso = ui1, cs = uo3 | 1 MHz, mode 0, 8 bits | 1.0 MHz (0.0 %) |
| 3 | sensor | `i2c_ctrl` | sda = uio0, scl = uio1 (open drain) | 100 kHz | 100009 (0.009 %) |

The compiler takes `clock_hz` from the specification and computes every divider for it, so the same specification
can be compiled for any clock up to f<sub>clk</sub> max.

### 10.2 Typical application: 10BASE-T Ethernet

f<sub>clk</sub> = 40 MHz. Configuration from `docs/ETHERNET_TUTORIAL.md` (`pweth10.lane_setup_eth10`):

| Resource | Use |
|---|---|
| SM0 | `eth10_flp_tx`: NLPs / FLP bursts on TD+/TD-; the lane overrides the pins while it sends a frame |
| SM1 | `eth10_flp_rx` (link status) or `eth10_rxq` (frame queue) |
| SM2 quarter | transmit buffer (SM2 stopped) |
| SM3 quarter | receive buffer (SM3 stopped) |
| LMODE | `0x0601_0892`: Manchester, TX appends 4-byte FCS after 8 preamble bytes, half-bit 2 clocks, RX edge window 6 half-clocks |
| LPINS | `0x0010_0528`: TD+ = uo0, TD- = uo1 = !TD+, RD = ui0 |
| LSYNC / LSMASK | `0xD555_0000` / `0xFFFF_0000` |
| LEOP | `0x0007_0019`: TP_IDL 300 ns; RX frame ends after 7 clocks without an edge |

External circuit: about 50 Ω in series from `uo_out[0]` and `uo_out[1]` to the transmit pair of an RJ45 jack with
integrated magnetics (about 25 Ω for full 802.3 amplitude), and a fast comparator (±300 mV hysteresis, under 10 ns
rise/fall skew) from the receive pair, with 100 Ω termination, to `ui_in[0]`. With the 50 Ω series resistors the
transmit level is about 1.6 V differential, below the 2.2 V minimum of 802.3 (`docs/ETHERNET_TUTORIAL.md`). The
clock must be 40 MHz within ±100 ppm: a dedicated oscillator on the clock pin is advised (Section 10.6).

### 10.3 Typical application: USB 1.1 low-speed device

| Item | Value |
|---|---|
| Program | `programs/usb_ls_dev.pws`, 1 SM, 251 instructions |
| Pins | D+ = uio0, D- = uio1; external 1.5 kΩ pull-up on D- to 3.3 V, series resistors |
| Clock | 48 MHz (`clkdiv 1`, 8 ticks per bit). Within f<sub>clk</sub> max at the typical and fast corners, not at the slow one (45.45 MHz) |
| On the SM | SYNC, NRZI, bit (un)stuffing, EOP, CRC16 check and generation, ACK for good DATA, DATA / NAK reply to IN |
| Not on the chip | address and endpoint check, enumeration (bit and link level only; `docs/USER_GUIDE.md`) |
| Turnaround | about 2.9 bit times for an IN reply (USB: 2 to 7.5) |
| Host | SCK = f<sub>clk</sub>/8 needed for SETUP + DATA0 (simulated, not measured on silicon) |

The TT pads are faster than the USB low-speed edge rates: use series resistors and small capacitors on D+/D-, or an
external USB transceiver.

### 10.4 Getting started

1. Select the project on the demo board, hold `rst_n` low, start the clock, then release reset. Reset is required
   after every power-up or reselection (Section 10.6).
2. Read the ID register: SPI frame `0B 04 85 00` followed by 4 dummy bytes returns `4A 58 50 57` ("JXPW").
3. Assemble a program: `python3 tools/pwasm.py programs/uart_tx.pws -o uart.json`.
4. Load it with `tools/pwhost.py`: `ProtoWeave(xfer).load(prog, sm=0)`. `xfer` is any SPI transfer function, for
   example MicroPython `machine.SPI` on the demo board RP2350.
5. Push bytes with `push(0, b"hello")`. They appear as 8N1 serial on `uo_out[0]`.

`ProtoWeave.load()` performs this register sequence:

| Step | Access | Value |
|---|---|---|
| 1 | CTRL of the SM | 0 (stop) |
| 2 | IMEM `sm << 8` | program words |
| 3 | CLKDIV, PINCTRL, EXECCTRL, SHIFTCTRL | from the assembler |
| 4 | CRCPOLY, CRC, CRCCFG, CRCCHK | from the assembler |
| 5 | CTRL | `(pc << 8) \| 0x6` (restart, clear FIFOs, stopped) |
| 6 | ODMASK, PINOUT, PINOE | read-modify-write with the program's `.od`, `.init_pins`, `.init_dirs` |
| 7 | CTRL | `(pc << 8) \| 0x1` (start) |

To start several SMs in step, write SMEN with the enable mask in [3:0] and the same mask in [11:8].

With the protocol compiler:

```
julia --project=<env with JSON.jl> jx/pwc/pwc.jl examples/protocols/mixed.md -o out/
```

```python
pw = ProtoWeave(xfer)                       # your SPI transfer function
img = pw.load_image("out/image.json")       # stop, load, configure, start all SMs together
sm = pw.channel_sm(img, "console", "tx")
pw.push(sm, b"hello")
```

### 10.5 Example program: UART transmitter (`programs/uart_tx.pws`)

```
; UART transmitter, 8N1, LSB first. 8 state-machine ticks per bit:
;   an SM tick is 4 * clkdiv clocks (barrel): clkdiv = f_clk / (32 * baud)   e.g. 50 MHz, 115200 baud -> 13.5625
; Host pushes one byte per FIFO word. TX idles high.
.program uart_tx
.define TX uo0
.clkdiv 13.5625
.sideset TX 1
.out TX 1
.init_pins 1<<8 1<<8          ; TX high before the SM starts
.wrap_target
    pull block        side 1 [7]   ; stop bit / idle (stalls with TX high)
    set x, 7          side 0 [7]   ; start bit
bitloop:
    out pins, 1
    jmp x--, bitloop  [6]
.wrap
```

### 10.6 Design considerations

| Item | Guideline |
|---|---|
| Step rate | Work out the ticks per bit: f<sub>clk</sub>/(4 x clkdiv) per SM. UART 115200: 108 ticks per bit at 50 MHz; SPI controller at 3 MHz: 4 ticks per SCK period; USB low speed: 8 ticks per bit at 48 MHz. 10BASE-T frames and USB full speed need the lane |
| Deadlines | Anything due faster than an SPI frame (tens of µs) must be done on the SM |
| FIFO depth | 4 x 16 bit per direction. A full RX FIFO stalls an autopush and breaks bit timing |
| Host bandwidth | 16 payload bits per 32-bit SPI word; about 1.5 Mb/s at 48 MHz and SCK = f<sub>clk</sub>/16 |
| Timing discipline | Below about 20 ticks per bit, make every path through a bit body the same number of ticks |
| Open drain (I2C) | Set ODMASK; add pull-ups on `uio[0]` (SDA) and `uio[1]` (SCL), or use the RP2350 pull-ups |
| Program size | 256 instructions per SM |
| Repair state | QMAP and FENCE are lost at power-down: repeat self-test or restore them at every power-up |
| Clock source | On the Tiny Tapeout demo board the project clock is generated by the RP2350 from its 12 MHz crystal through a PLL (Section 5.6). The chip is timed for a 22 ns period (45.45 MHz) at the slow corner; 50 MHz holds at typical conditions. Protocol rates scale with the clock, so the host must give the tools the actual clock (`clock_hz` in a compiler specification) |
| Clock tolerance | Protocols with tight tolerance need the stated clock within tolerance: USB full-speed framing needs 48 MHz, 10BASE-T needs 40 MHz within ±100 ppm. A dedicated oscillator on the clock pin is advised for these |
| Reset | Flip-flops do not start at a known value: assert `rst_n` after power-up |
| Deselection | When the project is deselected on the demo board it is powered down and loses all state. Reload programs and registers after reselection |

### 10.7 External hardware

Nothing is needed for loopback tests. Useful targets: a USB-UART adapter, an SPI flash, an I2C EEPROM. For
10BASE-T see Section 10.2.

The board supplies the 1.2 V core only; the I/O is 3.3 V. Pull-ups, transceivers, magnetics and comparators go on a
Pmod.

---

<a id="sec-11"></a>

## 11 Layout

### 11.1 Die outline

![Die outline and dimensions](datasheet/die.svg)

*Figure 5. Die outline. The SRAM macro (416.64 × 336.46 µm) is fixed at (3.36, 3.78) µm, from the final DEF.*

![Layout render](datasheet/chip.png)

*Figure 6. Layout render of the final GDS.*

### 11.2 Physical data

| Parameter | Value |
|---|---|
| Die size (DIEAREA, final DEF) | 1724.16 x 710.64 µm = 1,225,260 µm² |
| Core area | 1,208,170 µm² |
| Tiles | 8x4 Tiny Tapeout tiles |
| Process | IHP SG13CMOS5L |
| Routing layers | Metal1-Metal4 (signal); power on Metal4 / TopMetal1 |
| Instances | 91,392: 36,630 standard cells (4,233 flip-flops, 289 cells of the ring oscillator), 54,761 fill and decap cells, 1 macro |
| SRAM macros | 1 (`RM_IHPSG13_1P_1024x32`, 140,183 µm², 4 KB = 1024 x 32), lower-left of the die |
| Standard-cell area, utilisation | 592,683 µm², 55.5 % |
| Routed wire length | 2.42 m |
| Vias | 263,315 |
| I/Os | 45 |
| Clock gates | 105 integrated clock gates, on 1,596 of the 4,233 flip-flops |

---

<a id="sec-12"></a>

## 12 Verification and test

| Layer | Method | Result |
|---|---|---|
| Golden model | twelve suites in `jx/`: the cycle-accurate Julia model against peer models of each protocol (written from the specifications, by the same AI assistant as the design), all host accesses through the bit-level SPI pins | 3,044 checks pass (`docs/VERIFICATION.md`) |
| SRAM enable check | golden model returns garbage from a disabled SRAM (`PW_MEN_X=1`) | all 176 checks of `jx/test_protocols.jl` pass |
| Generated Verilog against the model | every golden-model trace replayed on the generated Verilog, all outputs every clock. It checks the compiler, not the intent | 767 traces, 109.2 M clocks, 0 mismatches |
| cocotb, RTL | `test/test.py`: host interface, UART TX, SPI loopback, I2C, UART 8E1, CRC-32, USB LS, 10BASE-T link pulses, lane Ethernet loopback, radio | 10 / 10 pass (see `docs/VERIFICATION.md`) |
| cocotb, gate level | same benches on the place-and-route netlist, and on the netlist extracted from the GDS, with the sg13cmos5l cell models and the SRAM model | 9 / 9 pass on both |
| Formal | temporal properties of six control blocks (`formal/props`, JuliaXLS `@properties`); Lean 4 proofs of UART, SPI and I2C program properties on the ISA semantics; SymbiYosys proofs of RTL invariants P1-P6 | 248 properties hold, 26 refuted as expected; Lean proofs complete; SymbiYosys not repeated on 4.7; RTL-to-gate equivalence is not closed (`docs/FORMAL.md`) |
| Physical | routing, LVS, antenna, precheck, setup and hold at three corners, supplies and SRAM ports on the GDS | 0 violations / met; no IR-drop figure (Section 5.4) |

**Production self-test.** The procedure in `docs/DFT.md`:

1. Stop all SMs (SMEN = 0), QMAP at identity.
2. MBIST with backgrounds `0x00000000`, `0x55555555`, `0x33333333`, `0x0F0F0F0F`: write BBG and BRANGE, write
   BCTL = 1, poll for done, read BMAP / BFAIL / BSYN; OR the maps.
3. For a quarter with bad blocks: place code around them, or fence one SM and remap the owner of the bad quarter.
   After a remap the host must never address the abandoned quarter (Section 6.3.3).
4. LBIST: load `selftest`, seed BMISR, select one SM in BMMASK, start it with SMEN, wait for HALT, read BMISR and
   compare with the golden signature. This is a go/no-go check: any mismatch is a logic fault in the shared ring or
   datapath (or a bad SRAM word under the test program) and cannot be attributed to one SM or fenced off.
5. Write QMAP and FENCE; the protocol compiler and the host loader then place programs on the logical SMs.

---

<a id="sec-13"></a>

## 13 Device and documentation support

### 13.1 Documentation

| Document | Content |
|---|---|
| [ARCHITECTURE.md](ARCHITECTURE.md) | Architecture, host protocol, register map |
| [ISA.md](ISA.md) | Instruction set and assembler directives |
| [USER_GUIDE.md](USER_GUIDE.md) | Adding a protocol, with the USB low-speed device as worked example |
| [PROTOCOL_COMPILER.md](PROTOCOL_COMPILER.md) | Protocol compiler: specification format and protocol list |
| [ETHERNET_TUTORIAL.md](ETHERNET_TUTORIAL.md) | 10BASE-T link pulses, auto-negotiation and frames |
| [COPROCESSORS.md](COPROCESSORS.md) | Vector multiply-accumulate coprocessor: fields, host procedure, LWE experiments |
| [LEARNED_PROTOCOLS.md](LEARNED_PROTOCOLS.md) | Learned protocol engine: study and in-core use |
| [DFT.md](DFT.md) | Built-in self-test and repair |
| [POWER.md](POWER.md) | SRAM enable gating and clock gating |
| [FORMAL.md](FORMAL.md) | Property checking from the ISA to the gates |
| [VERIFICATION.md](VERIFICATION.md) | Verification plan and results |
| [info.md](info.md) | Tiny Tapeout project page |

### 13.2 Development tools

| Tool | Path | Purpose |
|---|---|---|
| Assembler | `tools/pwasm.py` | `.pws` to JSON / hex |
| Host driver | `tools/pwhost.py` | register access, program load, FIFO push / pop, image load (any SPI transport) |
| Demo-board script | `tools/pw_mpy_demo.py` | RP2350 (MicroPython). Not run on a board; pin numbers are placeholders |
| Protocol compiler | `jx/pwc/pwc.jl` | specification to `image.json`, report and programs |
| Protocol host helpers | `tools/pwusb.py`, `tools/pwcan.py`, `tools/pweth10.py`, `tools/pwcop.py` | USB, CAN, Ethernet, LWE client for the multiply-accumulate coprocessor |
| Golden model | `jx/pw_core.jl`, `jx/pw_sim.jl` | design source and cycle-accurate model |

The golden-model tests and the protocol compiler need only Julia with JSON.jl, and Python 3. Building the RTL, the
trace replay and `formal/props` need JuliaXLS, the author's Julia high-level-synthesis framework
(<https://juliaxls.ai>); it is not public. `jx/xls/regen.sh` rebuilds `src/pw_core.v` from the XLS IR with public tools.

### 13.3 Example programs (`programs/`)

`uart_tx`, `uart_rx`, `uart_tx_8e1`, `spi_ctrl` (modes 0-3), `i2c_ctrl`, `crc32`, `usb_ls_dev`, `eth10_flp_tx`,
`eth10_flp_rx`, `eth10_rxq`, `selftest`.

### 13.4 References

Package, pad and platform data in Sections 3, 4 and 5 come from these external sources. All other values come from
this repository.

| Ref | Source |
|---|---|
| [R1] | Tiny Tapeout IHP 26a datasheet, pp. 497-502 (package, QFN-64 pin map): <https://tinytapeout.github.io/tinytapeout-ihp-26a/datasheet.pdf> |
| [R2] | Tiny Tapeout breakout PCB, `breakout-ihp-qfn` (package, EPAD, LDOs, demo board): <https://github.com/TinyTapeout/breakout-pcb> |
| [R3] | Tiny Tapeout IHP 26a foundry submission, `doc/Datasheet.md` (supplies): <https://github.com/TinyTapeout/tinytapeout-ihp-26a-foundry-submission/blob/main/doc/Datasheet.md> |
| [R4] | Jane Street, "Protocol emulator ASIC competition" (supplies of the 8x4 tiles, I/O timing): <https://blog.janestreet.com/protocol-emulator-asic-competition/> |
| [R5] | IHP Open PDK documentation, I/O library: <https://ihp-open-pdk-docs.readthedocs.io/en/latest/contents/io_library/io_library.html> |
| [R6] | IHP Open PDK documentation, I/O drive strength (drive current, transition, max load): <https://ihp-open-pdk-docs.readthedocs.io/en/latest/contents/io_library/02_drive_strength.html> |
| [R7] | IHP Open PDK Liberty, `sg13g2_io_typ_1p2V_3p3V_25C.lib` (pad delays, pin capacitance, max load): <https://github.com/IHP-GmbH/IHP-Open-PDK/blob/main/ihp-sg13g2/libs.ref/sg13g2_io/lib/sg13g2_io_typ_1p2V_3p3V_25C.lib> |
| [R8] | IHP Open PDK, `sg13g2_io/doc/InputPerformance.html` (input bandwidth, threshold): <https://github.com/IHP-GmbH/IHP-Open-PDK/blob/main/ihp-sg13g2/libs.ref/sg13g2_io/doc/InputPerformance.html> |
| [R9] | Tiny Tapeout, Jane Street protocol emulator competition page (I/O timing, clock): <https://www.tinytapeout.com/competitions/jane-street-tt-protocol-emulator/> |
| [R10] | Tiny Tapeout `tt-support-tools`, `docs/product/facts.yaml` (I/O timing, clock; hand-maintained estimates): https://github.com/TinyTapeout/tt-support-tools/blob/main/docs/product/facts.yaml |
| [R11] | Tiny Tapeout foundry netlists: tinytapeout-ihp-26a-foundry-submission and the 0p4 `tt_ihp_wrapper.v` (pad cells) |

### 13.5 License

Apache License 2.0.
