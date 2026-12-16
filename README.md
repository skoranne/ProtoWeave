![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg)

# ProtoWeave: a reprogrammable protocol engine (Tiny Tapeout IHP, SG13CMOS5L)

ProtoWeave is an entry for the Jane Street protocol emulator ASIC competition. It does three jobs:
- it runs protocols written as programs;
- it learns protocols it has never been programmed for;
- it computes on encrypted data.

Everything lives in one 8x4-tile design: four barrel state machines, a full-rate serial lane, three coprocessors and
built-in test and repair. All of it shares one 4 KB SRAM.

**How it is built.** The hardware is written in **Julia** and compiled to Verilog by
**[JuliaXLS](https://juliaxls.ai)**. The whole chip is one pure function,
`pw_step(state, inputs) -> (state, outputs)` ([`jx/pw_core.jl`](jx/pw_core.jl)). The same function is both:
- the synthesis source, through XLS IR, then Verilog, then LibreLane GDS;
- the cycle-accurate golden model that every test, trace replay and proof checks against.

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

**The protocol compiler** ([PROTOCOL_COMPILER.md](docs/PROTOCOL_COMPILER.md)) turns a JSON or Markdown table of
interfaces into the chip image. A new protocol family takes a few lines of Julia.

**A fast serial lane runs beside the barrel.** It is a SERDES at the full clock rate:
- NRZ, NRZI and Manchester line coding;
- bit stuffing, sync words, CRC;
- both-edge sampling.

### 2. It learns protocols

**The learned protocol engine** ([LEARNED_PROTOCOLS.md](docs/LEARNED_PROTOCOLS.md)) watches a real device (the
teacher) answer a master on the bus. It learns:
- the bit time, to 1/16 clock;
- the frame sync pattern;
- two response tables, kept in the program SRAM.

Then it answers in the teacher's place.

**Results:**
- In the study: 100/100 unseen transactions correct for I2C, CAN and USB low speed, over four random seeds.
- Inside the chip, in the golden-model test: a USB low-speed function learned through the chip's own pins answers
  every unseen transaction with no bus contention. Without training it answers none.

### 3. Confidential compute and finance on the wire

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

### 4. It tests and repairs itself

**Self-test and repair** ([DFT.md](docs/DFT.md)):
- A March C- **memory BIST** maps bad SRAM blocks.
- A **logic BIST** signature (a MISR over each state machine's state while a self-test program runs) locates a bad
  state machine. The expected signatures come from the golden model.
- **Repair** maps a state machine to another SRAM quarter (QMAP) and fences a bad one (FENCE).

In the tests:
- a dead SRAM quarter is found and mapped out, and the program then gives its exact golden signature from the new
  quarter;
- a stuck-at bit in one state machine is located to that state machine.

### 5. The area goes to work

**From the protocol engine to the full chip.** On its own, the protocol engine filled 45% of the 8x4 tile's core in
std cells (run J, signed off at 22 ns). The added blocks take the core to about 72% std-cell utilisation before
buffering, plus the SRAM macro (12.5% of the core). They are the coprocessors, the learned protocol engine and the
BIST.

**Every block reuses the one SRAM** instead of bringing its own memory:
- the lane's frame buffers;
- the learned engine's tables;
- the HE vectors and FIX buffers;
- the MBIST.

### 6. How the area and the timing were won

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
- **Timing closure in the physical flow** ([tools/timing/README.md](tools/timing/README.md)):
  - fan-out trees instead of buffer chains;
  - repair after global routing;
  - balanced clock-tree levels;
  - heuristic antenna diodes.

### 7. Verified from proofs to gates

- **Lean 4** proofs of program-level protocol properties on the ISA semantics ([FORMAL.md](docs/FORMAL.md)).
- **SymbiYosys** unbounded proofs of RTL invariants.
- **Tests against independent models.** The golden-model suites run the chip against independent protocol peers:
  - core 64 tests, USB 19, 10BASE-T 16, fast lane 23;
  - coprocessors 48, learned engine 8, BIST 17;
  - compiler 90.
- **Trace replay.** Every golden-model trace is replayed on the generated Verilog, comparing every output on every
  clock ([VERIFICATION.md](docs/VERIFICATION.md)).

### Summary

| | |
|---|---|
| Tiles | 8x4 (1724 x 711 um), IHP SG13CMOS5L, 1 x RM_IHPSG13_1P_1024x32 SRAM |
| Clock | run J (protocol engine): signed off at 22 ns (45.45 MHz) at all corners. With the coprocessors, the learned engine and the BIST: hardening at 22 ns in progress. Constraints in [`src/protoweave.sdc`](src/protoweave.sdc) |
| State machines | 4 (barrel, 12.5 M steps/s each at 50 MHz), each with 256 instructions, 4-word TX/RX FIFOs, X/Y/Z, ISR/OSR, ALU with Z/C flags, CRC-32 |
| Fast serial lane | full-clock-rate SERDES: NRZ / NRZI / Manchester, bit stuffing, sync word, CRC, end-of-packet states, both-edge input sampling; frame buffers in stopped SMs' program memory. 10BASE-T Ethernet frames at a 40 MHz clock |
| Coprocessors | linear-HE MAC (LWE mod 2^32: encrypted sums and weighted sums, n up to 511) and a FIX tag=value engine (parse and check, finalize, auto-reply on the lane); see [docs/COPROCESSORS.md](docs/COPROCESSORS.md) |
| Learned protocols | learns timing, sync and response tables from a teacher device, then answers in its place; see [docs/LEARNED_PROTOCOLS.md](docs/LEARNED_PROTOCOLS.md) |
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
