<p align="center">
  <img src="docs/datasheet/chip.png" alt="ProtoWeave layout: IHP SG13CMOS5L, 8x4 Tiny Tapeout tiles, 1724 x 711 µm. The 4 KB SRAM macro is at the lower left; the rest is about 96,000 standard cells." width="100%">
</p>

<h1 align="center">ProtoWeave</h1>

<p align="center"><b>One chip, any protocol.<br>
Program it, compile it from a table, or let it learn by watching. Then let it compute on encrypted data and trade FIX on the wire.</b></p>

<p align="center">
  Tiny Tapeout · IHP SG13CMOS5L · 8x4 tiles · entry for the Jane Street Protocol Emulator ASIC competition<br>
  <img src="../../workflows/gds/badge.svg" alt="gds"> <img src="../../workflows/docs/badge.svg" alt="docs"> <img src="../../workflows/test/badge.svg" alt="test">
</p>

<p align="center">
  <a href="docs/DATASHEET.md"><b>Datasheet</b></a> ·
  <a href="docs/PROTOCOL_COMPILER.md">Protocol compiler</a> ·
  <a href="docs/LEARNED_PROTOCOLS.md">Learned protocols</a> ·
  <a href="docs/COPROCESSORS.md">Encrypted compute and FIX</a> ·
  <a href="docs/DFT.md">Self-test and repair</a> ·
  <a href="docs/ARCHITECTURE.md">Architecture</a> ·
  <a href="docs/VERIFICATION.md">Verification</a>
</p>

## At a glance

| **4** | **1** | **~96 k** | **50 MHz** |
|:---:|:---:|:---:|:---:|
| protocol state machines running at once | shared 4 KB SRAM for programs, frames, tables, ciphertexts | cells on 1.23 mm² (8x4 tiles) | signed off at all corners, DRC/LVS clean |
| **12+** | **100 / 100** | **n = 511** | **0** |
| protocol families with checked examples, UART to USB 1.1 and 10BASE-T | unseen transactions answered after learning I2C, CAN and USB | LWE ciphertext length of the on-chip homomorphic MAC (128-bit security size) | mismatches in 8.8 M clocks of trace replay, RTL against the golden model |

## What makes it different

> **1. Protocols are software.** Four PIO-style state machines share one execute datapath as a barrel, and a
> full-rate SERDES lane runs beside them. Load a new protocol over SPI at run time: UART, SPI, I2C, CAN, a USB 1.1
> low-speed device, 10BASE-T auto-negotiation and Ethernet frames, LIN, DMX512, MIDI, 1-Wire, AXI4-Stream, NoC links,
> WS2812. No new silicon.

> **2. A protocol compiler, from a table to a chip image.** Write one row per interface; the compiler allocates
> state machines and pins, computes the clock dividers (error typically under 0.01 %), generates and assembles the
> programs, and emits the host's chip image. A new protocol family is a few lines of Julia.

> **3. It learns protocols it was never programmed for.** Show it a real device answering a master. The learned
> protocol engine recovers the bit time to 1/16 clock, the frame sync and the response tables, then answers in the
> device's place: 100/100 unseen I2C, CAN and USB low-speed transactions in the study, and USB low speed learned
> through the chip's own pins in the core test. No protocol-specific logic in the hardware.

> **4. Confidential compute on the wire.** A linear homomorphic-encryption MAC adds LWE ciphertexts (mod 2^32, n up
> to 511) and multiplies them by plain weights without the key: encrypted sums, VWAP numerators and linear scores.

> **5. Trading protocols on the chip: FIX, ITCH, OUCH.** A NASDAQ ITCH 5.0 / MoldUDP64 feed filter and an OUCH 4.2 / SoupBinTCP
> order gate with a pre-trade risk check (max shares, throttle, kill switch) run on the state machines
> ([FINANCE.md](docs/FINANCE.md)). A FIX tag=value engine parses one byte a clock, checks BodyLength, CheckSum and
> MsgSeqNum, extracts a chosen tag, finalizes outbound messages, and answers a TestRequest with a valid Heartbeat on
> the lane by itself, with no host in the loop.

> **6. It tests and repairs itself.** Tiny Tapeout inserts no scan chains, so the chip brings its own: March C-
> memory BIST, logic-BIST signatures per state machine, SRAM quarter remapping and state-machine fencing. A
> manufactured part finds its bad blocks and keeps working around them.

> **7. Written in Julia, verified down to the gates.** The whole chip is one pure Julia function,
> `pw_step(state, inputs) -> (state, outputs)` ([`jx/pw_core.jl`](jx/pw_core.jl)), compiled to Verilog by
> **[JuliaXLS](https://juliaxls.ai)**. The same function is the golden model for 285 tests against independent
> protocol peers, Lean proofs and SymbiYosys properties, and every trace is replayed on the generated RTL.

## The protocol compiler in 30 seconds

```text
clock_hz = 50M
| name    | protocol | sm | pins                             | params                            |
|---------|----------|----|----------------------------------|-----------------------------------|
| console | uart_tx  |    | tx=uo0                           | baud=115200                       |
| gps     | uart_rx  |    | rx=ui0                           | baud=9600 data_bits=7 parity=even |
| flash   | spi_ctrl |    | sck=uo1 mosi=uo2 miso=ui1 cs=uo3 | sck_hz=1M mode=0 bits=8           |
| sensor  | i2c_ctrl |    | sda=uio0 scl=uio1                | scl_hz=100k                       |
```

```sh
julia --project=<env> jx/pwc/pwc.jl examples/protocols/mixed.md -o out/   # -> out/image.json, report, .pws programs
```

```python
pw = ProtoWeave(xfer)                        # tools/pwhost.py, any SPI transport
img = pw.load_image("out/image.json")        # stop, load, configure, start all four state machines together
pw.push(pw.channel_sm(img, "console", "tx"), b"hello")
```

Four protocols on four state machines, pins checked for conflicts, `console` at 115,207 baud (0.006 % error),
90 golden-model compiler tests against independent peers. Details: [docs/PROTOCOL_COMPILER.md](docs/PROTOCOL_COMPILER.md).

## Inside the chip

<p align="center"><img src="docs/datasheet/block_diagram.svg" alt="ProtoWeave functional block diagram" width="100%"></p>

| | |
|---|---|
| **Silicon** | IHP SG13CMOS5L, 8x4 Tiny Tapeout tiles, die 1724.16 x 710.64 µm, one 1024 x 32 SRAM macro, ~96 k cells at 67.6 % utilisation |
| **Clock** | 50 MHz (20 ns) signed off at the slow, typical and fast corners, 0 DRC, LVS and antenna clean (full Tiny Tapeout CI), thanks to an exact restructuring of the two critical logic cones in the Julia source (lane receiver end-of-frame, learned-engine period accumulator); USB full speed's 48 MHz clock is inside the spec |
| **Power** | about 13 mW typical at 40 MHz (default activity); SRAM enabled only for used accesses; clock gates on 39 % of the flip-flops |
| **Pins** | 8 bidirectional (per-pin open drain), 7 outputs, 5 inputs, 8 virtual flag pins; host SPI on ui[7:5] / uo[7]; QFN-64 on the Tiny Tapeout IHP breakout ([pinout](docs/datasheet/pinout.svg)) |

Everything above is specified in the **[datasheet](docs/DATASHEET.md)**: pin functions, electrical and timing
characteristics, the host SPI protocol, the full register map with bit fields and reset values, and the instruction set.

## Why ProtoWeave

### 1. Versatile: protocols are software

**The state machines.** Four PIO-style state machines share one execute datapath round-robin (a barrel). Each has:
- 256 instructions;
- a fractional clock divider;
- 4-word FIFOs;
- X/Y/Z and shift registers;
- an ALU with flags;
- a CRC-32 unit;
- side-set.

The host loads programs over SPI at run time, so new protocols need no new silicon.

**Protocols with checked examples:**
- UART: 8N1, 8E1, and a receiver with parity;
- SPI modes 0-3 and an I2C controller;
- CRC-checked framing;
- a USB 1.1 low-speed device, at bit and link level;
- 10BASE-T link pulses and auto-negotiation, and Ethernet frames (ARP, ping) on the fast lane;
- a CAN node;
- AXI4-Stream, and 4-phase / 2-phase / credit NoC links;
- WS2812.

**Several protocols at once.** Each state machine runs its own program at its own rate, so one chip can be a UART
console, a 7E1 GPS receiver, an SPI flash controller and an I2C sensor master at the same time, while the fast lane
receives and sends Ethernet frames. The complex protocols are full implementations, not demos:
- **USB 1.1 low speed:** SYNC detection, NRZI, bit stuffing, EOP and CRC16 on a state machine, with the ACK / NAK /
  IN replies sent inside the bus turnaround deadline;
- **10BASE-T:** normal link pulses and fast-link-pulse auto-negotiation (code words, acknowledge, resolution) on the
  state machines, and Manchester frames with CRC-32 (ARP and ping replies) on the fast lane;
- **CAN:** a transmitter with bitwise arbitration and an ACK check, and a listen-only receiver that resynchronises on
  every edge (CRC-15 and bit stuffing in `tools/pwcan.py`);
- **NoC links:** 4-phase and 2-phase handshakes and credit-based flow control, and AXI4-Stream.

### 2. The protocol compiler: from a table to a chip image

**The input** ([PROTOCOL_COMPILER.md](docs/PROTOCOL_COMPILER.md)) is a JSON file or a Markdown table, one row per
interface:

```
clock_hz = 50M
| name    | protocol | sm | pins                             | params                            |
|---------|----------|----|----------------------------------|-----------------------------------|
| console | uart_tx  |    | tx=uo0                           | baud=115200                       |
| gps     | uart_rx  |    | rx=ui0                           | baud=9600 data_bits=7 parity=even |
| flash   | spi_ctrl |    | sck=uo1 mosi=uo2 miso=ui1 cs=uo3 | sck_hz=1M mode=0 bits=8           |
| sensor  | i2c_ctrl |    | sda=uio0 scl=uio1                | scl_hz=100k                       |
```

**What the compiler does** (`jx/pwc/`):
1. runs one generator per channel (UART family, SPI, I2C, USB, CAN, 10BASE-T, AXI4-Stream, NoC links, or your own);
2. allocates state machines and pins and checks for conflicts;
3. computes the fractional clock dividers and reports the achieved rate and error (here: 115207 baud, 0.006 %);
4. assembles the programs;
5. writes `image.json` (the ordered host register writes), a report, and the readable `.pws` programs.

`tools/pwhost.py` loads the image and starts all state machines together. A new protocol family is a few lines of
Julia (`examples/protocols/ws2812.jl`). The compiler has 90 golden-model tests, each against an independent peer
model or its partner protocol.

Added after the silicon was frozen, in software only (the chip is unchanged): **LIN 2.x, DMX512, MIDI 1.0 and 1-Wire** (`jx/pwc/protocols_serial2.jl`,
tests in `jx/test_serial2.jl`, worked example in [user guide, Part II](docs/USER_GUIDE.md#part-ii-with-the-protocol-compiler-lin-dmx512-midi-1-wire)).
Also software only: **SPI and I2C target roles** (`spi_target` modes 0-3 up to 2.08 MHz SCK, `i2c_target` 100/400 kHz with clock stretching), so one chip runs both controller and target roles at once ([user guide, Part IV](docs/USER_GUIDE.md#part-iv-with-the-protocol-compiler-spi-and-i2c-targets), tests in `jx/test_targets.jl`).

**A fast serial lane runs beside the barrel.** It is a SERDES at the full clock rate:
- NRZ, NRZI and Manchester line coding;
- bit stuffing, sync words, CRC;
- both-edge sampling.

### 3. It learns protocols

**The learned protocol engine** ([LEARNED_PROTOCOLS.md](docs/LEARNED_PROTOCOLS.md)) watches a real device (the
teacher) answer a master on the bus. It learns:
- the bit time, to 1/16 clock;
- the frame sync pattern;
- two response tables, kept in the program SRAM.

Then it answers in the teacher's place.

**How the learning is split.** The engine learns in three on-chip modes:
1. **timing:** the slot period from the bus edges;
2. **sync:** the pattern that starts every frame (USB's KJKJKJKK);
3. **train:** the teacher's drive in each slot is the target. A direct-mapped table (T0) keyed by the frame field and
   position, and an exception table (T1), learn what to drive next.

The host searches the few settings the chip cannot see (the bit-stuffing rule, the history length, which field
keys the tables) by coordinate descent. Each candidate is a full on-chip training run, scored by the validation
transactions it gets wrong; the search takes 42–264 candidates and 10–60 s per protocol. No protocol-specific logic is in the hardware: the same engine learned I2C, CAN and USB.

**Results:**
- In the study: 100/100 unseen transactions correct for I2C, CAN and USB low speed, over four random seeds.
- Inside the chip, in the golden-model test: a USB low-speed function learned through the chip's own pins answers
  every unseen transaction with no bus contention. Without training it answers none.

### 4. Confidential compute and finance on the wire

**Encrypted arithmetic** ([COPROCESSORS.md](docs/COPROCESSORS.md)). A linear homomorphic-encryption MAC works on
LWE ciphertexts mod 2^32. It adds encrypted values and multiplies them by plain weights without the key:
- encrypted sums, positions, VWAP numerators and linear scores;
- at the 128-bit-security parameter size, n = 511, which uses the whole SRAM.

This is additively homomorphic (linear) encryption: the chip does not multiply two ciphertexts.

**FIX on the wire.** A FIX tag=value engine handles messages one byte a clock:
- **Parse:** checks BodyLength, CheckSum and MsgSeqNum (in order, gap or duplicate), reads MsgType, and extracts a
  chosen tag.
- **Finalize:** fills in the outbound trailer and sequence number.
- **Answer by itself:** replies to a TestRequest with a valid Heartbeat on the lane, with no host involvement.

**Market data and order entry on the state machines** ([FINANCE.md](docs/FINANCE.md)). These two protocol-compiler
families are software only:
- **`itch_moldudp64_rx`** parses NASDAQ ITCH 5.0 over MoldUDP64 as the bytes arrive (1.98 MB/s, 55.9 k messages/s
  at 50 MHz). It forwards only the messages whose type and Stock Locate pass the filter, and reports sequence gaps.
- **`ouch_soupbin_tx`** sends OUCH 4.2 Enter Orders over SoupBinTCP behind a pre-trade risk gate: max shares, an
  orders-per-window throttle and a kill switch. A rejected order never reaches the wire.
- **The two are linked.** A gap on the feed can stop order entry.

### 5. It tests and repairs itself

**Self-test and repair** ([DFT.md](docs/DFT.md)):
- A March C- **memory BIST** maps bad SRAM blocks.
- A **logic BIST** signature (a MISR over each state machine's state while a self-test program runs) locates a bad
  state machine. The expected signatures come from the golden model.
- **Repair** maps a state machine to another SRAM quarter (QMAP) and fences a bad one (FENCE).

**Why it is built in.** Tiny Tapeout inserts no scan chains, so a manufactured ProtoWeave could not otherwise be
tested beyond its functions. The chip runs every test itself and the host reads the results over SPI:

| Engine | Finds | Repairs |
|---|---|---|
| Memory BIST (March C-, 10N, four data backgrounds) | stuck-at, transition, address-decoder and bit-coupling faults in the 1024 x 32 SRAM; a map of bad 32-word blocks, the failure count, the first failing word and its syndrome | QMAP moves a state machine's program to a good SRAM quarter; the host places programs, buffers and tables around bad blocks |
| Logic BIST (MISR signature) | a fault in one state machine's registers, FIFOs or flags, against a per-state-machine golden signature while `programs/selftest.pws` runs | FENCE holds that state machine stopped so it never drives a pin; the other three keep working |

**Procedure.** Stop the state machines, run the memory BIST with each background, remap or fence, run the logic BIST
per state machine, then load the protocols for the state machines that are left
([DFT.md](docs/DFT.md#test-and-repair-procedure-host)).

**No cost on the critical path.** The memory BIST shares the HE engine's SRAM multiplexer input and issues its
requests from registers; its read compare is pipelined one clock; the QMAP lookup is a register loaded one clock
ahead and replaces an adder on the fetch path; the MISR reads registered state.

In the tests (`jx/test_bist.jl`, with faults injected into the SRAM model and a state machine):
- stuck-at bits are located to their word and block, with the right syndrome;
- a dead SRAM quarter is found and mapped out, and the program then gives its exact golden signature from the new
  quarter;
- a stuck-at bit in one state machine is located to that state machine.

### 6. Low power: SRAM enable gating and clock gating

**SRAM enable gating** ([POWER.md](docs/POWER.md)). The program SRAM's enable was tied high, so the macro made an
access every clock. Now the core enables it only when the result will be used:
- An instruction is fetched only for a state machine that will execute two clocks later: running, no delay
  pending, divider ticking. A stopped state machine is never fetched.
- The host, the lane, the coprocessors, the learned engine and the MBIST enable it when they access it.

Measured in the golden model:
- all state machines stopped: 0 % of clocks;
- four protocols idle (`mixed.json`): 11.6 %;
- a UART sending at 115200 baud: 0.4 %;
- SPI at its maximum rate: 12 %.

All 285 tests still pass when the model returns garbage from a disabled SRAM.

**Clock gating everywhere it applies.** Synthesis puts an IHP integrated clock gate on every group of flip-flops
that shares an enable, down to a single flip-flop (`SYNTH_CLOCKGATE_MIN_WIDTH = 1`). That covers 1894 of 4809
flip-flops (the host port, lane, coprocessors, learned engine, BIST and pin registers) in 115 groups:
- the enable multiplexers go away, so the cell area drops 4.4 %;
- the estimated power at default activity drops 30 % (OpenSTA, pre-CTS).

The state machines' ring rotates every clock, so it has no enable to gate.

### 7. The area goes to work

**From the protocol engine to the full chip.** On its own, the protocol engine filled 45% of the 8x4 tile's core in
std cells (run J, signed off at 22 ns). The added blocks take the core to about 72% std-cell utilisation before
buffering, plus the SRAM macro (12.5% of the core). They are the coprocessors, the learned protocol engine and the
BIST.

**Every block reuses the one SRAM** instead of bringing its own memory:
- the lane's frame buffers;
- the learned engine's tables;
- the HE vectors and FIX buffers;
- the MBIST.

### 8. How the area and the timing were won

- **Reusing the datapath (the barrel).** Four state machines share one execute datapath and one SRAM read port, in
  turn. This is the largest saving in the design: one ALU, shifter and CRC unit instead of four.
- **Reusing the SRAM port.** Seven clients share one SRAM through a single fixed-priority multiplexer:
  - instruction fetch;
  - host program access;
  - the fast lane;
  - the learned protocol engine;
  - the FIX engine;
  - the HE MAC, whose input the MBIST also uses.
- **No new mux input for the MBIST.** The HE engine and the MBIST never run together, so they share the HE input of
  the multiplexer.
- **XLS operator reuse.** JuliaXLS runs XLS `opt_main` (CSE, select merging, bit-slice and arithmetic
  simplification) with **resource sharing** on: XLS's area pass that lets mutually exclusive arithmetic share one
  operator. Measured on this design (Yosys + ABC, IHP typical library, 22 ns): 462,019 µm² without it and
  458,696 µm² with it, a saving of 3,323 µm² (0.7%). Most of the sharing in this design is architectural (the
  barrel, one SRAM), which leaves little for the pass to find.
- **Scheduling.** The XLS **SDC scheduler** places every operation. It is a linear program whose constraint matrix
  is totally unimodular, so its optimum is the integer (ILP) schedule. JuliaXLS's own untimed HLS has an ILP
  scheduler (JuMP + HiGHS) for designs with a choice of stages.
- **Pipelining.** `pw_step` is a Mealy machine: every state element is read and written in the same clock
  (`jx/xls_pareto.sh` shows that XLS cannot add stages without breaking that). So the pipelining is written in the
  Julia source:
  - every SRAM request comes from registers (lane, coprocessors, learned engine, MBIST);
  - the learned engine computes its table keys one clock after sampling;
  - the MBIST compares a read one clock after issuing it;
  - the QMAP quarter is loaded one clock ahead;
  - the signature MISR reads the ring stage after the commit;
  - the instruction register is duplicated (and partly triplicated) to split its fan-out.
- **JuliaXLS + physical: predicting timing from the RTL** ([tools/timing/README.md](tools/timing/README.md)). A
  hardening run takes over an hour, so the flow predicts the post-route slack in minutes: LibreLane's own synthesis,
  then OpenSTA at the slow corner with a fan-out wire-load model fitted to a routed run's SPEF. A Pareto of the
  violating paths by start register shows the few registers worth fixing in the Julia source (the duplicated
  instruction register and the registered SRAM requests came from this). `lsyn/` keeps the RTL versions with their
  routed results as a synthesis benchmark.
- **Timing closure in LibreLane:**
  - fan-out trees instead of buffer chains;
  - repair after global routing;
  - balanced clock-tree levels;
  - heuristic antenna diodes;
  - placement that leaves room for hold repair: hold uncertainty 0.05 ns and small hold margins (so the resizer adds
    only the delay cells it needs), no detailed-placement padding, and no IO pad cells in synthesis.

### 9. Verified from proofs to gates

- **Lean 4** proofs of program-level protocol properties on the ISA semantics ([FORMAL.md](docs/FORMAL.md)).
- **SymbiYosys** unbounded proofs of RTL invariants.
- **Tests against independent models.** The golden-model suites run the chip against independent protocol peers:
  - core 64 tests, USB 19, 10BASE-T 16, fast lane 23;
  - coprocessors 48, learned engine 8, BIST 17;
  - compiler 90; finance (ITCH, OUCH) 186; LIN, DMX512, MIDI, 1-Wire 787.
- **Trace replay.** Every golden-model trace is replayed on the generated Verilog, comparing every output on every
  clock ([VERIFICATION.md](docs/VERIFICATION.md)): 55 traces, 8.83 M clocks, 0 mismatches on the current RTL.

### Summary

| | |
|---|---|
| Tiles | 8x4 (1724 x 711 um), IHP SG13CMOS5L, 1 x RM_IHPSG13_1P_1024x32 SRAM |
| Clock | full chip signed off at 20 ns (50 MHz) at all corners (Tiny Tapeout CI: gds, precheck, gate-level test). Constraints in [`src/protoweave.sdc`](src/protoweave.sdc) |
| State machines | 4 (barrel, 12.5 M steps/s each at 50 MHz), each with 256 instructions, 4-word TX/RX FIFOs, X/Y/Z, ISR/OSR, ALU with Z/C flags, CRC-32 |
| Fast serial lane | full-clock-rate SERDES: NRZ / NRZI / Manchester, bit stuffing, sync word, CRC, end-of-packet states, both-edge input sampling; frame buffers in stopped SMs' program memory. 10BASE-T Ethernet frames at a 40 MHz clock |
| Coprocessors | linear-HE MAC (LWE mod 2^32: encrypted sums and weighted sums, n up to 511) and a FIX tag=value engine (parse and check, finalize, auto-reply on the lane); see [docs/COPROCESSORS.md](docs/COPROCESSORS.md) |
| Learned protocols | learns timing, sync and response tables from a teacher device, then answers in its place; see [docs/LEARNED_PROTOCOLS.md](docs/LEARNED_PROTOCOLS.md) |
| Power | SRAM enabled only for used accesses; clock gates on 39 % of the flip-flops; see [docs/POWER.md](docs/POWER.md) |
| Self-test and repair | March C- MBIST, logic-BIST signatures, quarter remap and fencing; see [docs/DFT.md](docs/DFT.md) |
| Pins | 8 bidirectional (per-pin open drain), 7 outputs, 5 inputs, 8 virtual flag pins; host SPI on ui[7:5]/uo[7] |

## Documents

- [docs/info.md](docs/info.md): Tiny Tapeout datasheet page (how it works, how to test).
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): block diagram, host protocol and register map.
- [docs/ISA.md](docs/ISA.md): instruction set and assembler directives.
- [docs/USER_GUIDE.md](docs/USER_GUIDE.md): adding a protocol, step by step, with USB low-speed as the worked example.
- [docs/ETHERNET_TUTORIAL.md](docs/ETHERNET_TUTORIAL.md): tutorial: 10BASE-T Ethernet, from link pulses and auto-negotiation on the state machines to frames (ARP, ping) on the fast serial lane.
- [docs/PROTOCOL_COMPILER.md](docs/PROTOCOL_COMPILER.md): the protocol compiler: describe the interfaces in JSON or a
  table (UART family, SPI, I2C, USB, CAN, 10BASE-T, AXI4-Stream, 4-phase / 2-phase / credit NoC links, or your own
  protocol in a few lines of Julia) and get the chip image.
- [docs/COPROCESSORS.md](docs/COPROCESSORS.md): encrypted arithmetic (linear homomorphic encryption over LWE,
  mod 2^32) and the FIX engine: parse and check, finalize, auto-reply to TestRequest on the lane.
- [docs/LEARNED_PROTOCOLS.md](docs/LEARNED_PROTOCOLS.md): the learned protocol engine: show the chip a device
  answering a master, and it learns to answer in its place (I2C, CAN, USB low speed in the model; USB low speed on
  the chip's pins in the core test).
- [docs/DFT.md](docs/DFT.md): built-in self-test and repair: March C- memory BIST, logic-BIST signatures, SRAM
  quarter remap and state-machine fencing.
- [docs/POWER.md](docs/POWER.md): power: SRAM enable gating (measured SRAM duty per workload) and synthesis clock
  gating (sweep, area, power estimate).
- [docs/FORMAL.md](docs/FORMAL.md): property checking from the ISA semantics (Lean proofs) through the Julia model
  to the RTL and the gate-level netlist.
- [docs/VERIFICATION.md](docs/VERIFICATION.md): verification plan and results, plus tool and AI use.

## Repository map

| path | |
|---|---|
| `jx/pw_core.jl` | the design (JuliaXLS source and golden model) |
| `jx/build_rtl.jl` | JuliaXLS -> `src/pw_core.v` |
| `jx/pw_sim.jl`, `jx/peers.jl`, `jx/test_protocols.jl` | golden-model simulator, independent protocol peers, tests |
| `jx/pwc/` | protocol compiler (`pwc.jl` CLI, `ProtoWeaveCompiler.jl` module `PWC`, one file per protocol family) |
| `jx/peers_generic.jl`, `jx/test_compiler.jl` | parameterised peers (UART, SPI, CAN node, pin monitor) and the compiler tests |
| `examples/protocols/` | compiler specs (JSON and Markdown tables) and a user-defined protocol (`ws2812.jl`) |
| `jx/pw_cop.jl`, `jx/test_cop.jl`, `jx/test_lpe_core.jl` | coprocessors (HE MAC, FIX engine), their tests, and the learned protocol engine's in-core test |
| `jx/pw_bist.jl`, `jx/test_bist.jl`, `programs/selftest.pws` | built-in self-test and repair, its tests (fault injection in the SRAM model and in a state machine), the logic self-test program |
| `jx/men_duty.jl` | SRAM enable duty per workload (power; docs/POWER.md) |
| `tools/pwcop.py` | host side of the coprocessors: LWE client (keys, encrypt, decrypt), FIX build / check / templates |
| `jx/learn/` | learned protocol engine (`lpe.jl` is in the core) and its study: `lpe.jl` (JuliaXLS), `lpe_sim.jl` (bus, teachers, host search), `test_lpe.jl`, `build_lpe.jl`, `rtl/lpe_core.v` |
| `formal/` | Lean proofs, Julia-to-Lean conformance, SymbiYosys properties, RTL-vs-gate equivalence |
| `jx/trace_equiv.jl` | replays all golden-model traces on the generated Verilog, every output on every clock |
| `src/project.v` | TT top level: core + SRAM macros |
| `tools/pwasm.py` | assembler (`.pws` -> JSON / hex) |
| `tools/pwhost.py` | host driver (any SPI transport); `tools/pw_mpy_demo.py` for the RP2350 demo board |
| `tools/pwusb.py` | host side of the USB low-speed device (FIFO formats, RX stream decoder) |
| `tools/pwcan.py` | host side of CAN (CRC-15, bit stuffing, frame parsing) |
| `tools/pweth10.py` | host side of 10BASE-T: auto-negotiation (code words, arbitration, resolution), frames on the fast lane, ARP and ping replies |
| `programs/` | `uart_tx`, `uart_rx`, `uart_tx_8e1`, `spi_ctrl` (modes 0-3), `i2c_ctrl`, `crc32`, `usb_ls_dev` (USB 1.1 low-speed device, bit and link level), `eth10_flp_tx` / `eth10_flp_rx` (10BASE-T link pulses, auto-negotiation), `eth10_rxq` (Ethernet receive queue on the fast lane) |
| `test/` | cocotb test bench (RTL and gate level) |

## Building and testing

```sh
julia --project=<JuliaXLS> jx/test_protocols.jl   # golden model
julia --project=<JuliaXLS> jx/build_rtl.jl        # regenerate src/pw_core.v (XLS resource sharing + SDC schedule;
                                                  #   PW_XLS=plain for the plain JuliaXLS build)
julia --project=<JuliaXLS> jx/trace_equiv.jl      # writes jx/equiv/run.sh (Icarus Verilog replay)
cd test && make -B                                # cocotb, RTL
cd test && make -B GATES=yes                      # cocotb, gate level (after hardening)
python3 tools/pwasm.py programs/uart_tx.pws       # assemble a program
julia --project=<env> jx/pwc/pwc.jl examples/protocols/mixed.md -o out/   # compile a protocol spec to a chip image
julia --project=<env> jx/test_compiler.jl          # protocol compiler tests (golden model)
julia --project=<env> jx/learn/test_lpe.jl         # learned protocol engine study (I2C, CAN, USB LS)
```

The GDS is built by the Tiny Tapeout GitHub action (LibreLane, IHP SG13CMOS5L, SRAM macro recipe from
`ttihp-cmos5l-sram-example`).
