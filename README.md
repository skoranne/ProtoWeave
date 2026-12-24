<p align="center">
  <img src="docs/datasheet/chip.png" alt="ProtoWeave layout: IHP SG13CMOS5L, 8x4 Tiny Tapeout tiles, 1724 x 711 µm. The 4 KB SRAM macro is at the lower left." width="100%">
</p>

<h1 align="center">ProtoWeave</h1>

<p align="center"><b>A protocol engine whose protocols are software.</b><br>
Tiny Tapeout · IHP SG13CMOS5L · 8x4 tiles · entry for the Jane Street Protocol Emulator ASIC competition<br>
  <img src="../../workflows/gds/badge.svg" alt="gds"> <img src="../../workflows/test/badge.svg" alt="test"> <img src="../../workflows/model/badge.svg" alt="model"> <img src="../../workflows/docs/badge.svg" alt="docs">
</p>

**What it is.** Four small state machines, each running its own 256-instruction program, bit-bang protocols on 20
pins. They share one execute datapath in turn (a *barrel*: each machine steps once every four clocks), one 4 KB SRAM
and one host SPI port. A full-rate serial *lane* beside them handles line rates the state machines cannot reach.

![Block diagram: host SPI port, four state machines sharing one datapath, SRAM, serial lane, pins](docs/datasheet/block_diagram.svg)

**Why it is flexible.** A protocol is a program loaded over SPI at run time, or a row of a table that the protocol
compiler turns into programs. Twelve protocols were written for the frozen 4.6 silicon without touching it,
and this page says what that work then asked the silicon for, and what the architecture cannot do.

**How it was built.** The whole core is one pure Julia function, `pw_step(state, inputs) -> (state, outputs)`
([`jx/pw_core.jl`](jx/pw_core.jl)). [JuliaXLS](https://juliaxls.ai) compiles it to Verilog; the same function, run
in Julia, is the model every test uses. Most of the code and text was written by an AI assistant under the author's
direction ([AI use](#ai-use)).

> **Status: simulation only.** No silicon exists, and nothing here has run on hardware. Every result below comes
> from the Julia model, the generated RTL, the gate-level netlist, or the place-and-route flow's own checks. The
> protocol peers are simulation models written from the specifications.

## For the judges: where each deliverable is

| requested | where |
|---|---|
| RTL, tests, passing GDS and precheck | RTL: [`src/pw_core.v`](src/pw_core.v) (generated), [`src/project.v`](src/project.v) (hand-written top). Tests: `jx/test_*.jl`, [`test/`](test/). CI: the `gds` workflow (GDS, precheck, gate-level test), `test` (cocotb) and `model` (the Julia suites) |
| architecture and instruction set | [ARCHITECTURE.md](docs/ARCHITECTURE.md), [ISA.md](docs/ISA.md), [datasheet](docs/DATASHEET.md) |
| toolchain and example programs | assembler [`tools/pwasm.py`](tools/pwasm.py), [`programs/`](programs/), protocol compiler [`jx/pwc/`](jx/pwc/) with a spec for every family in [`examples/protocols/`](examples/protocols/), host driver [`tools/pwhost.py`](tools/pwhost.py), [user guide](docs/USER_GUIDE.md) |
| protocols demonstrated | [PROTOCOLS.md](docs/PROTOCOLS.md): every family, the brief point by point |
| verification write-up | [VERIFICATION.md](docs/VERIFICATION.md), [FORMAL.md](docs/FORMAL.md), [`formal/props/`](formal/props/README.md) |
| AI use | [below](#ai-use) |

## Flexibility: protocols it was not designed for

The 4.6 core was frozen at commit `106c914`. The first four rows, twelve protocols, were added after it as compiler
generators, host code and tests: `git ls-tree <commit> src/pw_core.v` gives the same blob `1fee39b` from `106c914` to
`75d7caf`, the last of them. The rows marked † came later, on 4.7, and did not change the Verilog of 4.7 either.

| protocols | code | checks |
|---|---|---|
| LIN 2.x, DMX512, MIDI 1.0, 1-Wire | `jx/pwc/protocols_serial2.jl` | 787 |
| SPI target, I2C target | `jx/pwc/protocols_targets.jl` | 290 |
| JTAG, ARM SWD, SWO trace, PS/2 host and device | `jx/pwc/protocols_debug.jl` | 442 |
| NASDAQ ITCH 5.0 / MoldUDP64 feed filter, OUCH 4.2 / SoupBinTCP order gate | `jx/pwc/protocols_finance.jl` | 186 |
| FIX tag=value: receive gate (551 kB/s, about 4,500 messages/s) and transmit stamper; the session on the host † | `jx/pwc/protocols_fix.jl` | 94 |
| SoupBinTCP framing, server heartbeats absorbed, silence watchdog, client heartbeat † | `jx/pwc/protocols_soup.jl` | 34 |
| IRIG-B time code (generator, receiver), heartbeat and watchdog † | `jx/pwc/protocols_time.jl` | 565 |

† Added in commit `a7c3b6b` ([FIX.md](docs/FIX.md), [TIMECODE.md](docs/TIMECODE.md)). The tests run on this core,
which has no FIX engine. They are replayed on the generated Verilog but not
run against a real FIX counterparty or IRIG-B source, and the long intervals (1 s, 15 s) are tested time-scaled.

The project is weeks old, so "after the freeze" is a commit boundary, not a long time: the evidence is that the
programs are in the repository and that the generated Verilog did not change between those commits (the hash above).

**What that work asked the silicon for.** Writing those protocols showed two places where software was not enough
for the speed wanted, and version 4.7 changes the core for them:

- `XCHG`, an `OUT` that also shifts the pins in during the same step. Without it a full-duplex bit costs four steps;
  with it, two: the SPI controller tops out at 1.5625 MHz on 4.6 and reaches 6.25 MHz on 4.7 (50 MHz clock).
- The RX FIFO level in the RX read word, so a host can stream a FIFO without a status read per word.

4.7 also adds a reset synchroniser, registers one lane flag for timing, and removes the FIX engine (below). Every
program and compiler image written for 4.6 runs unchanged on 4.7: the full test set passes on it.

**What it cannot do.**

| limit | consequence |
|---|---|
| A state machine steps once every 4 clocks | edges land on an 80 ns grid at 50 MHz; nothing above clock/8 on a state machine; UART receive stops at clock/64 (781 kbaud) |
| 4 state machines, one protocol each | at most four protocols at once, plus one on the lane |
| 256 instructions per machine | the USB low-speed device uses 251 |
| 16-bit datapath, 4-word FIFOs, host SPI at clock/16 or slower | about 46 kB/s through a FIFO; wider fields need the host. **USB low speed cannot be received at clock/16**: the host must drain the FIFO at clock/8, which works in the model and at gate level and is outside the specified rate |
| State machines cannot read the SRAM as data | tables and buffers belong to the lane, the learned engine and the coprocessor |
| 5 inputs, 7 outputs, 8 bidirectional pins, all digital | no analogue: USB needs its pull-up, 10BASE-T needs magnetics and a comparator, both on a Pmod |
| The lane is one channel with fixed framing options | NRZ, NRZI or Manchester, one sync word, one CRC; no QSPI, SD, RMII or I2S |
| Some protocol work stays on the host | CAN bit stuffing and CRC-15, USB CRC5 and enumeration, Ethernet above the frame |

**Compared with RP2040 PIO.** The instruction set follows PIO on purpose (`jmp`, `wait`, `in`, `out`, `push`,
`pull`, `mov`, `set`, side-set, delays, autopush / autopull, wrap), so PIO programs port with small changes.

| | RP2040 PIO | ProtoWeave |
|---|---|---|
| execution | every clock | one step every 4 clocks (four machines share one datapath) |
| program | 32 instructions shared by 4 machines | 256 per machine, in SRAM, reloadable while others run |
| arithmetic | X, Y, decrement | X, Y, Z, an ALU with Z / C flags (add, sub, and, or, xor, shifts, compare, parity) |
| CRC | none | a 32-bit CRC unit with programmable polynomial, fed by `in` / `out` |
| waiting | `wait` forever | `wait` with a timeout that sets a flag |
| beside the machines | - | the full-rate lane, the learned protocol engine, a multiply-accumulate coprocessor, memory BIST |

## Protocols

Each row runs from software on the same silicon and is tested against a peer model written from the protocol's
specification. Roles, rates, the chip / host split and the test behind each row: [PROTOCOLS.md](docs/PROTOCOLS.md).

| protocol | shown working in simulation | done on the chip |
|---|---|---|
| UART | TX 1200 baud to 1.5625 Mbaud, RX to 460800 baud; 1 to 16 data bits, parity, 1 or 2 stop bits | framing, parity, centre sampling |
| SPI | controller (to clock/8 on 4.7) and target (to clock/24), modes 0-3, 2 to 16 bits | clock, chip select, full duplex |
| I2C | controller at 100 kHz, 400 kHz and 1 MHz, target at 100 and 400 kHz, clock stretching, repeated START | the byte protocol |
| USB 1.1 low speed | a device at bit and link level: SYNC, NRZI, bit stuffing, CRC16, handshakes inside the turnaround. Receiving needs the host SPI at clock/8 (limits, above) | not: address check, enumeration |
| USB 1.1 full speed | framing at 12 Mb/s on the lane, in loopback | NRZI, stuffing, CRC16, SYNC, EOP |
| 10BASE-T | link pulses, auto-negotiation, frames with FCS (ARP, ping) at a 40 MHz clock | Manchester, clock recovery, preamble / SFD, CRC-32; external magnetics and comparator needed |
| CAN 2.0 | 125 and 500 kb/s, arbitration, ACK check; receiver is listen-only | bit timing, arbitration; stuffing and CRC-15 on the host |
| JTAG, SWD, SWO, PS/2 | scan chains, RTCK, SVF; ADIv5 memory access, multi-drop; ITM trace; PS/2 host and device | pin timing, turnarounds, parities, framing |
| LIN, DMX512, MIDI, 1-Wire, WS2812 | commander and responder, 512 slots, standard and overdrive | bit timing, breaks, slots |
| AXI4-Stream, 4-phase, 2-phase, credit links | source and sink with back-pressure | handshakes, credits |
| ITCH / MoldUDP64, OUCH / SoupBinTCP | feed filter; order gate with risk checks. Bytes arrive over a pin handshake, not over UDP | parsing, filtering, gating |
| FIX tag=value, SoupBinTCP ([FIX.md](docs/FIX.md)) | FIX 4.x receive gate and transmit stamper on the state machines (551 kB/s received); SoupBinTCP client in both directions with both heartbeats and a 15 s silence watchdog. Session layer and TCP on the host | BodyLength, CheckSum, MsgType, MsgSeqNum, trailer; SoupBinTCP framing, type filter, heartbeats |
| IRIG-B time code, heartbeat and watchdog ([TIMECODE.md](docs/TIMECODE.md)) | IRIG-B00x generator and receiver (BCD time, year, control bits, binary seconds) at 100 elements/s; heartbeat sender and supervisor from microseconds to minutes | pulse timing and measurement, frame start; the beat, the timeout and an `alive` pin |
| learned: I2C target, CAN, USB low speed ([LEARNED_PROTOCOLS.md](docs/LEARNED_PROTOCOLS.md)) | the learned protocol engine watches a simulated device model answer a master, then answers in its place: 100 of 100 unseen transactions per protocol in the model study; inside the core, tested on USB low speed (12 transactions). Needs a pin that says when the device drives; replays fixed responses, checks no CRC | bit time, frame sync and response tables learned on the chip; a few hyper-parameters chosen on the host |
| radio link, air gap ([RADIO.md](docs/RADIO.md)) | UART at 115200 baud between two chips with no wire, on a 13.56 MHz on/off-keyed carrier through two coupled loops: the message `BANSHEE` decoded in mixed-signal, transistor-level and post-layout simulation, at all three corners on the submitted layout. Any protocol with one line per direction rides on it. External loop antennas needed | carrier from the on-chip ring oscillator (tuned per chip), keying, carrier detection |
| several at once | UART + SPI + I2C + CAN on the four machines; USB full speed or 10BASE-T on the lane beside them | |

## The protocol compiler

```text
clock_hz = 50M
| name    | protocol | sm | pins                             | params                            |
|---------|----------|----|----------------------------------|-----------------------------------|
| console | uart_tx  |    | tx=uo0                           | baud=115200                       |
| gps     | uart_rx  |    | rx=ui0                           | baud=9600 data_bits=7 parity=even |
| flash   | spi_ctrl |    | sck=uo1 mosi=uo2 miso=ui1 cs=uo3 | sck_hz=1M mode=0 bits=8           |
| sensor  | i2c_ctrl |    | sda=uio0 scl=uio1                | scl_hz=100k                       |
```

`julia --project=. jx/pwc/pwc.jl examples/protocols/mixed.md -o out/` allocates state machines and pins, computes
the clock dividers (here 115,207 baud, 0.006 % error), assembles the programs and writes the ordered host register
writes. A new family is one generator function ([`examples/protocols/ws2812.jl`](examples/protocols/ws2812.jl) is a
complete one). Details: [PROTOCOL_COMPILER.md](docs/PROTOCOL_COMPILER.md).

## Beside the state machines

- **The lane**: a serial channel at the full clock rate with NRZ, NRZI or Manchester coding, bit stuffing, a sync
  word, a CRC and both-edge input sampling. Frames live in the SRAM quarters of stopped state machines.
- **The learned protocol engine** ([LEARNED_PROTOCOLS.md](docs/LEARNED_PROTOCOLS.md)): shown a simulated device
  answering a master, it learns the bit time, the frame sync and response tables, then answers in the device's place.
  It needs a pin that says when the device is driving, replays fixed responses and checks no CRC. In the model study
  it answered 100 of 100 unseen I2C, CAN and USB low-speed transactions; inside the core it is tested on USB low speed.
- **A multiply-accumulate coprocessor** ([COPROCESSORS.md](docs/COPROCESSORS.md)): `acc += w * src` mod 2^32 over
  vectors in the SRAM, the linear part of an LWE homomorphic scheme. No security level is claimed.
- **Self-test** ([DFT.md](docs/DFT.md)): a March C- memory BIST with a bad-block map, remapping of a program to
  another SRAM quarter, and a go / no-go signature of the logic. Tiny Tapeout inserts no scan chains.

**Removed in 4.7: the FIX engine.** Version 4.6 carried a fixed-function parser for FIX tag=value messages. It was
15 % of the flip-flops and 18 % of the cell area, and it was the one block that was a protocol in hardware. It is
gone, and FIX came back as software: `fix_rx` checks BodyLength and CheckSum of every message and reports MsgType,
MsgSeqNum and chosen tags, `fix_tx` appends the trailer, and the session (Logon, Heartbeat, TestRequest,
ResendRequest, Logout) runs on the host. Two state-machine programs replaced 15 % of the chip's flip-flops; what is
lost is the rate (the engine took a byte per clock, a state machine takes a byte per handshake).

**The air-gapped link (a stretch goal, new in 4.8).** Two chips exchange data with no wire between them: one keys the carrier of an
on-chip ring oscillator onto a pad, the other detects it on an input pin, and any protocol with one line per
direction rides on it. The idea is the author's. It has been simulated in three stages, each replacing models by
something closer to silicon ([RADIO.md](docs/RADIO.md)). Stages 1 and 2 were run on 4.8 (4.9 does not change the radio's
logic), stage 3 on the submitted 4.9 layout:

| stage | what is real in it | result |
|---|---|---|
| 1. mixed signal | the RTL of two whole chips, programmed over SPI; Verilog-A pads, coupled coils and noise | chip B's host reads "BANSHEE" |
| 2. before layout | the PDK's transistors for the pads, driven by chip A's own pad edges | "BANSHEE" at 0.28 V and at 94 mV of signal; nothing at 9 mV, as expected |
| 3. after layout | the ring and every gate to the pads as transistors with the routed wires of the submitted layout; the message sent with the edges they give | "BANSHEE" at the typical, slow and fast corners (120, 67 and 145 mV) |

![One byte over the air, from the UART line of chip A to the detector of chip B](docs/radio/link_byte.svg)

94 mV corresponds to about 9 cm between two 25 mm loops by a textbook formula, with an input biased 20 mV below its
threshold on the board. The carrier moves -0.14 % per K and +1.39 % per 10 mV of core supply, so each chip tunes its
ring against its clock. Self-heating is small: driving a loop dissipates about 24 mW in the pad drivers, which warms
the die by 0.9 K and moves the carrier by 0.12 %, a ninth of one tuning step (an estimate: the PDK's models have no
thermal node). No antenna, package or board has been built.

## How it was built

1. **One Julia function.** `pw_step` is ordinary Julia over immutable structs of fixed-width integers. Run in Julia
   it is the cycle-accurate model; nothing else describes the core.
2. **JuliaXLS** turns that function into an XLS IR proc, and XLS (`opt_main`, `codegen_main`) into Verilog. JuliaXLS
   is the author's own high-level-synthesis framework and **is not public**. The XLS IR it wrote is in the repository
   ([`jx/xls/`](jx/xls/README.md)), and [`jx/xls/regen.sh`](jx/xls/regen.sh) turns it into `src/pw_core.v`, byte for
   byte, with Google's public XLS release alone (the `thirdparty` workflow does it on every push). So a reader can run every test
   and the compiler and rebuild the Verilog; only the first step, from Julia to IR, needs JuliaXLS.
3. **Hand-written**: [`src/project.v`](src/project.v) (pins, the SRAM macro, a reset synchroniser, one falling-edge
   sample register), the SDC and the LibreLane configuration.
4. **Pipelining is in the source.** XLS emits one stage for a function that reads and writes its state in the same
   clock, so registered SRAM requests, look-ahead registers and duplicated instruction registers are written in Julia.
5. **Properties in the same language.** JuliaXLS has native temporal properties (`@system`, `@properties`, `check`
   in `JuliaXLS.Formal`, in the style of SMV and SystemVerilog assertions) with an explicit-state engine and Lean 4
   certificates. Writing the control blocks' properties next to the Julia model, and checking them in seconds, is what
   made block-level formal work practical here ([`formal/props/`](formal/props/README.md)); the findings (hazards
   of the design and two properties that were themselves wrong) are listed there.

## Verification

| | what | result |
|---|---|---|
| **Proved** | temporal properties of six control blocks (FIFO, state-machine execution, host SPI, pending host accesses, SRAM port, memory BIST) on models tied to the Julia code | 248 hold and 26 are refuted, all as the run expects (the 26 must fail: an assumption dropped, or a wrong property kept as a finding); Lean checked 141 of the verdicts (on 4.7) |
| | Lean 4 proofs about three programs on a mirrored instruction-set semantics | no `sorry`, no axioms |
| | SymbiYosys invariants of the RTL | proved on RTL from before the 4.6 freeze; not repeated since |
| **Simulated** | Julia model against peer models, through the host SPI pins | 3,044 checks in twelve suites, all pass (`model` CI job) |
| | generated RTL against the Julia model, every output on every clock | 767 traces of all twelve suites, 109.2 M clocks, 0 mismatches |
| | top level with the SRAM model, cocotb | 10 of 10 at RTL, 9 of 9 on the place-and-route netlist (the ring cannot run there) |
| | the netlist extracted from the final GDS, cocotb | 9 of 9 |
| | the radio link between two chips: RTL with Verilog-A pads and coils, then transistor-level pads, then the extracted layout's timing | "BANSHEE" received at 94 mV of signal, with the input's bias trimmed to 20 mV ([RADIO.md](docs/RADIO.md)) |
| **Layout** | supplies, shorts and SRAM ports on the GDS, the inside of the macro included; net cross-check of the DEF | SRAM supplies on `VPWR` / `VGND`, 0 shorts, 190 of 190 SRAM ports and 91,731 of 91,731 cells connected; 0 opens in 36,338 nets ([`tools/layout`](tools/layout/README.md)) |
| | UART, SPI (modes 0-3) and I2C in both roles against protocol models by others (cocotbext, from PyPI) | 12 of 12 |
| **Not checked** | RTL against gates by proof | not closed: 1,033 of 3,631 signals unproven on an earlier netlist ([FORMAL.md](docs/FORMAL.md)) |
| | IR drop | no figure: the flow's power-grid analysis fails on the SRAM stripes |
| | the coprocessor, learned engine and BIST at the top level or at gate level | model and RTL replay only |
| | faults nobody thought of: of 38 deliberate faults in the core 36 are caught, and the other two have no visible effect | [`jx/mutate.jl`](jx/mutate.jl) |
| | anything on hardware | no silicon |

**Found and fixed in 4.9.** The third-party models and a last review found four defects in 4.8, the main one that reading an
empty RX FIFO could lose a word. [VERIFICATION.md, section 6](docs/VERIFICATION.md#6-defects-of-version-48-fixed-in-49)
lists them, each with the test that now guards it.

What the trace replay does and does not show: the model is the design source, so "0 mismatches" proves the compiler
was faithful on those stimuli. It does not test design intent; the peer models do that. The peers were written from
the specifications by the same assistant that wrote the design, in separate files. The CAN peer shares the product's
frame codec, and USB full speed is a loopback. [VERIFICATION.md](docs/VERIFICATION.md) has the detail.

## Physical result

Tiny Tapeout flow (LibreLane 3.1.0rc1, IHP SG13CMOS5L), timed for 22 ns (45.45 MHz) at the slowest corner, version 4.9.
The figures are those of the GDS that is submitted, built by this repository's `gds` workflow on GitHub:

| | |
|---|---|
| die, SRAM | 1724.16 x 710.64 µm (8x4 tiles); one 1024 x 32 macro |
| cells | 36,630 standard cells (4,233 flip-flops, 105 clock gates), 55.5 % utilisation, 2.42 m of wire |
| setup, slow corner (1.08 V, 125 C) | +0.19 ns at 22 ns: the smallest margin of this build |
| setup, typical corner (1.20 V, 25 C) | +8.25 ns at 22 ns |
| hold, fast corner (1.32 V, -40 C) | +0.23 ns, after 5,472 hold buffers |
| routing, LVS, antenna, precheck | 0 routing violations, LVS 0 errors, 0 antenna nets, Tiny Tapeout precheck passed |

**Clock.** The layout is constrained to 22 ns (45.45 MHz) at the slowest corner (1.08 V, 125 C), and this build meets
that with +0.19 ns, which makes about 45.8 MHz its limit there. The examples and the default clock are 50 MHz. Taking the
2 ns off the slacks above, 50 MHz is met at the typical corner (by 6.3 ns) and at the fast one, not at the slowest: there
it misses 20 ns by about 1.8 ns. A local build with the same sources and settings had +3.08 ns at the slow corner; the placement differs
from run to run ([VERIFICATION.md, section 5](docs/VERIFICATION.md#5-physical-sign-off)).
Protocol rates scale with the clock, and every tool takes the actual one.

Checks that are off or downgraded, and why, with the counts the flow printed: [VERIFICATION.md, section 5](docs/VERIFICATION.md#5-physical-sign-off).
The demo board's RP2350 makes the project clock from its 12 MHz crystal through a PLL (Tiny Tapeout measured +92 ppm);
rates scale with the clock. USB full speed needs 48 MHz, and 10BASE-T 40 MHz within 100 ppm, for which Tiny Tapeout
advises a dedicated oscillator.

## AI use

The competition asks for AI use to be described.

- **Tools.** Anthropic's Claude, through Claude Code (mostly Claude Opus 5.5 and Claude Fable 5.2; Claude Haiku
  5.5 and Claude Opus 5.6 for the last commits). The commits carry its co-author line, one merge commit excepted.
- **What it wrote.** Most of the Julia source of the core, the assembler, the protocol programs and compiler
  generators, the peer models and tests, the flow scripts and the first drafts of the documents. It also ran the
  tools (simulation, synthesis, place and route) and worked through their failures.
- **What the author did.** Set the goal and the architecture, chose and rejected features (the removal of the FIX
  engine and the ring-oscillator radio link are the author's decisions and idea), wrote JuliaXLS, and decided what
  this repository claims.
- **How its output was checked.** Every claim here is tied to a command that reproduces it. The formal properties
  found defects the tests had not (`formal/props`). Before submission, three independent AI reviewers with no access
  to the development history were asked to find reasons this entry would lose; this README, the limits table and
  the removal of several claims are the result, and so is version 4.9, which fixes the four defects they and the
  third-party models found.
- **What that does not give.** The peer models and the design have the same author, so a shared misreading of a
  specification would pass. No human has reviewed the generated Verilog line by line.

## Quick start (no JuliaXLS needed; the cocotb run takes several minutes)

```sh
julia --project=. -e 'using Pkg; Pkg.instantiate()'      # JSON.jl only
julia --project=. jx/test_protocols.jl                   # core, USB, 10BASE-T, lane, coprocessor, learned engine, BIST
python3 tools/pwasm.py programs/uart_tx.pws              # assemble a program
julia --project=. jx/pwc/pwc.jl examples/protocols/mixed.md -o out/    # a table -> a chip image
pip install -r test/requirements.txt                      # cocotb; Icarus Verilog must be installed
cd test && make -B                                       # top level in Icarus Verilog (cocotb)
```

`jx/build_rtl.jl`, `jx/trace_equiv.jl` and `formal/props/` need JuliaXLS. The GDS is built by the Tiny Tapeout
GitHub action.

## Documents

[PROTOCOLS.md](docs/PROTOCOLS.md) (coverage) · [ARCHITECTURE.md](docs/ARCHITECTURE.md) · [ISA.md](docs/ISA.md) ·
[DATASHEET.md](docs/DATASHEET.md) · [USER_GUIDE.md](docs/USER_GUIDE.md) (adding a protocol, five worked cases) ·
[PROTOCOL_COMPILER.md](docs/PROTOCOL_COMPILER.md) · [VERIFICATION.md](docs/VERIFICATION.md) ·
[FORMAL.md](docs/FORMAL.md) · [LEARNED_PROTOCOLS.md](docs/LEARNED_PROTOCOLS.md) ·
[COPROCESSORS.md](docs/COPROCESSORS.md) · [DFT.md](docs/DFT.md) · [POWER.md](docs/POWER.md) ·
[FINANCE.md](docs/FINANCE.md) · [FIX.md](docs/FIX.md) · [TIMECODE.md](docs/TIMECODE.md) · [ETHERNET_TUTORIAL.md](docs/ETHERNET_TUTORIAL.md) ·
[RADIO.md](docs/RADIO.md) · [OPERATOR_SHARING.md](docs/OPERATOR_SHARING.md) · [info.md](docs/info.md) (Tiny Tapeout page)

Side studies that are not the submission: `sky130/` (the same core through the JuliaXLS physical flow on SKY130),
`lsyn/` (frozen RTL snapshots as a synthesis benchmark), `tools/timing/` (predicting post-route timing from the RTL).
