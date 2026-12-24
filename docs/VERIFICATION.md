# ProtoWeave verification

**No silicon exists.** Everything on this page is simulation, proof or a tool report on version 4.9 (the core with the radio mode and
without the FIX engine, 22 ns clock at the slowest corner). The numbers were produced by the commands shown next to them.

| layer | checked against | how far the reference is independent |
|---|---|---|
| 1. Julia model (`pw_step`) | peer models of each protocol, through the host SPI pins | separate code, written from the specifications by the same AI assistant as the design: a shared misreading of a specification would pass. The CAN peer uses the product's frame codec; USB full speed is a loopback |
| 2. control blocks | temporal properties (`formal/props`, JuliaXLS `@properties`) | the properties are statements of intent; each model is tied to the Julia code by a comparison that is exhaustive for two blocks and sampled for four |
| 3. generated Verilog | the Julia model, every output on every clock | none as to intent: the model is the design source. It checks the compiler (JuliaXLS, XLS) on the recorded stimuli |
| 4. top level, RTL and gates | Python peers in cocotb, with IHP's SRAM model | separate code, same author as above; 9 tests |
| 5. layout | the netlist (LVS), the timing constraints (STA), the layout rules (precheck), and the GDS on its own (section 5) | tools of other authors |

The defects that 4.9 fixes are in section 6, and what is **not** verified in section 7.

## 1. Golden model (Julia): `jx/test_protocols.jl`

The design source, `pw_step` in `jx/pw_core.jl`, is the cycle-accurate model. `jx/pw_sim.jl` wraps it with:

- behavioural SRAMs (one-cycle synchronous read, like the IHP macro);
- the pads and open-drain bus resolution with pull-ups;
- a bit-level host SPI master.

Every host access in the tests goes through the host SPI pins of the model. The protocol peers in `jx/peers.jl` are
written from the specifications, in code separate from the design:

- a UART receiver (centre sampling, parity check) and transmitter (programmable baud, so it can be mismatched);
- an SPI target in all four modes;
- an I2C EEPROM-style target (open drain, ACK/NACK, repeated START, programmable clock stretching);
- a USB 1.1 low-speed host port (SYNC, NRZI, bit stuffing, CRC5/CRC16, EOP; edge-resynchronised receiver that
  measures the device's turnaround and edge timing; programmable bit rate);
- an IEEE 802.3 link partner (clause 14 NLPs, clause 28 FLP bursts with adjustable timing, its own arbitration) and a
  pulse monitor that checks every interval against the 802.3 tolerances;
- a 10BASE-T transmitter (Manchester in real time: bit-rate offset, random per-edge jitter, random phase against the
  chip clock, TP_IDL; it also gives the falling-edge sample) and receiver (checks TD- = !TD+, exact half-bit timing,
  Manchester validity, TP_IDL >= 250 ns, and decodes the frame), with an independent CRC-32 / FCS.

The peers also count bus contention.

| test | checks |
|---|---|
| host interface | ID, register R/W, all 256 IMEM words of SM1 and SM3 (and the SRAM contents), four independent register files, SMEN, PINOUT on the pads |
| UART TX 8N1 | 24 bytes incl. 0x00/0xFF/0x55/0xAA, no framing errors |
| UART RX 8N1 | 24 random bytes at nominal, +2 %, -2 % baud and at 50 ticks/bit; break/framing error raises v0 and pushes nothing |
| SPI controller modes 0-3 | 10 random bytes each way, one CS frame, SCK idles at CPOL |
| I2C controller, stretch 0 / 40 | write 2 bytes at a register, repeated-START readback, all ACKs, NACK on a missing address, no contention |
| four protocols concurrently | UART TX (SM0) + SPI (SM1) + I2C (SM2) + UART RX (SM3) at once, no contention |
| two protocols concurrently + live reprogramming | UART TX + SPI at once; SM0 is reloaded as a UART receiver while SPI keeps running; then SM1 is reloaded as an I2C controller while the UART keeps receiving |
| UART 8E1 / 8O1 | ALU parity instruction, receiver checks the parity bit |
| CRC-32 engine | CRC-32 of "123456789" = 0xCBF43926; residue 0xDEBB20E3 and `jmp crcok` after appending the CRC |
| USB low-speed device (`usb_ls_dev`, 6 testsets) | IN -> staged DATA1 with bit stuffing and host ACK; IN -> NAK; odd-length and zero-length replies; SETUP + DATA0 -> ACK with the RX FIFO drained over SPI (clk/8); corrupted DATA0 -> no handshake; host bit rate +-0.25 %; turnaround 2-7.5 bit times, edge jitter 0, no contention |

| 10BASE-T link pulses (`eth10_flp_tx` / `eth10_flp_rx`, 4 testsets) | NLPs, then repeating FLP bursts, all intervals and the burst length within 802.3 limits; RX of NLP and code words at nominal timing and at the four clock/data timing corners with 80 and 100 ns pulses; a cut-short burst dropped; full auto-negotiation with an 802.3 partner (both sides complete, 10BASE-T full duplex), then NLPs |

| fast serial lane, 10BASE-T at 40 MHz (5 testsets) | TX: preamble + frame + generated FCS + TP_IDL, decoded by the 802.3 receiver model, while an SM sends NLPs on the same pins; RX: 64 / 300 / 1000-byte frames at +-100 ppm with +-10 ns random jitter per edge, data and FCS check; bad FCS flagged; oversized frame truncated with the overflow flag; the `eth10_rxq` SM re-arming the lane for three frames; NRZI + bit stuffing + CRC16 (USB full-speed framing) loopback |

`jx/test_protocols.jl` also includes the coprocessor (`test_cop.jl`), the learned protocol engine inside the core
(`test_lpe_core.jl`) and the memory BIST (`test_bist.jl`).

All suites (`julia --project=. jx/<file>`; the `model` CI job runs them):

| suite | what | checks |
|---|---|---:|
| `test_protocols.jl` | the table above, coprocessor, learned engine, BIST | 176 |
| `test_v47.jl` | `XCHG`, fast SPI and JTAG, the RX FIFO level, 4.6 programs unchanged | 160 |
| `test_compiler.jl` | every generator of the protocol compiler, every example spec, the coverage page names every generator | 117 |
| `test_serial2.jl` | LIN, DMX512, MIDI, 1-Wire | 787 |
| `test_finance.jl` | ITCH / MoldUDP64 receiver, OUCH / SoupBinTCP sender | 186 |
| `test_targets.jl` | SPI target, I2C target, controller and target on one chip | 290 |
| `test_debug.jl` | JTAG, SWD, SWO, PS/2 | 442 |
| `test_fix.jl` | FIX receive gate, transmit stamper, the host's session layer | 94 |
| `test_soup.jl` | SoupBinTCP framing, both heartbeats, the silence watchdog | 34 |
| `test_time.jl` | IRIG-B generator and receiver, heartbeat and watchdog | 565 |
| `test_radio.jl` | radio mode: oscillator, tuning, carrier, detector, two chips over a modelled air | 63 |
| `test_v49.jl` | the four defects of 4.8 (section 6), directed tests of instructions and registers, the compiler's input checks | 130 |
| | | **3,044, all pass** |

`jx/test_matrix.jl` (UART, SPI, I2C and concurrency settings, 137 of 146 pass, 9 refused by the compiler as beyond
the state machine's rate) writes the tables of [PROTOCOLS.md](PROTOCOLS.md).

**Tests that must fail.** The suites contain negative cases (wrong parity, framing error, bad CRC, corrupted USB
packet, wrong CAN identifier, oversized frame). No mutation run of the core has been made: there is no measurement
of how many deliberately wrong cores these suites would catch.

### Protocol compiler: `jx/test_compiler.jl`

Every generator of the protocol compiler ([PROTOCOL_COMPILER.md](PROTOCOL_COMPILER.md)) is compiled from a spec,
loaded into the golden model through the host SPI port (the image's own register writes) and run against a peer
model (`jx/peers_generic.jl`, `jx/peers.jl`) or its partner protocol on another SM:

| testset | what is checked |
|---|---|
| spec formats, checks | JSON and Markdown table give identical images; host-port pins, impossible rates, unknown protocols, SM exhaustion, the Ethernet clock and shared pins are reported |
| UART TX (6) | 8N1, 7E1, 9O2 MSB first, 8N1 inverted, 5 bits mark parity, 16E1 MSB first inverted: every frame decoded by the peer, parity and stop bits correct |
| UART RX (5) | the same family at -1.5 % to +1.5 % rate error; a corrupted parity bit is reported, a framing error drops the frame and sets the sticky flag |
| SPI (5) | modes 0-3, 5/8/12/16 bits, MSB and LSB first, CS active low and high: both directions |
| I2C, USB LS, 10BASE-T, USB FS | compiled images equal the hand-written programs and lane values; I2C write / read back; Ethernet frames sent and received; USB full-speed framing loopback |
| CAN (6) | chip -> node with ACK and without; node -> chip at 0 and +-4000 ppm (resynchronisation); arbitration lost to a lower identifier, winner decoded by the chip; the chip's receiver hears its own frames |
| NoC (5) | AXI4-Stream, 4-phase, 2-phase and credit links between two SMs over the virtual pins with random host back-pressure: 40 transfers each, in order, none lost; 4-phase sequence and bundled-data stability; flits never exceed credits |
| user protocol | `examples/protocols/ws2812.jl`: pulse widths and bit period of WS2812 data |

Every protocol family also has an example spec in `examples/protocols/`, and the suite compiles each of them.

Result: **117 / 117 pass** (`julia --project=. jx/test_compiler.jl`).

## 2. Temporal properties of the control blocks: `formal/props`

JuliaXLS has properties in the language of the design: `@system` describes a block, `@properties` states
`always`, `never`, `leads_to`, `reachable`, `recoverable` and `deadlock_free` forms in the style of SMV and
SystemVerilog assertions, and `check` decides them with an explicit-state engine and writes a Lean 4 certificate.
Six control blocks have such properties: the FIFO, state-machine execution, the host SPI target, the pending host
accesses, the SRAM port and the memory BIST.

Result of `julia --project=<JuliaXLS> formal/props/run_all.jl` on this version, with the engine: **248 properties hold, 26 are
refuted, all 274 as the run expects**. The 26 are properties that must fail when their assumption is dropped (a FIFO
without its callers' guards, a blocked instruction without a serving host) and two wrong properties of the SRAM
port that are kept as findings. Lean checked 141 of the verdicts when the same models were run
on 4.7; it was not repeated on 4.9, and the others are on models too large for the Lean export or were skipped by the run's
limits. What each block's model is compared with, and the defects
the properties found, are in [formal/props/README.md](../formal/props/README.md).

The other formal work ([FORMAL.md](FORMAL.md)): Lean proofs about three programs on a mirrored instruction-set
semantics, and SymbiYosys invariants of the RTL. The SymbiYosys runs and the RTL-to-gates equivalence were made on
RTL from before the 4.6 freeze and **have not been repeated since**; the equivalence was not closed there either
(1,033 of 3,631 signals unproven).

## 3. Generated Verilog against the Julia model: `jx/trace_equiv.jl`

Every golden-model test run records each clock's full input vector (pads, the falling-edge pad sample, SRAM read
data) and full output vector (pads, SRAM address, write enable, write data). A vector test bench replays each trace
on the generated `src/pw_core.v` in Icarus Verilog and compares every output bit on every clock.

Result on the 4.9 RTL of this commit (`julia --project=<JuliaXLS> jx/trace_equiv.jl <dir>`, then `<dir>/run.sh`;
`PW_TESTS=jx/<suite>` chooses the suite):

| traces of | traces | clocks | mismatches | left out as too long |
|---|---:|---:|---:|---:|
| `test_protocols.jl` | 58 | 20,349,180 | 0 | 2 |
| `test_v47.jl` | 63 | 2,322,496 | 0 | 0 |
| `test_radio.jl` | 18 | 4,316,156 | 0 | 0 |
| `test_compiler.jl` | 32 | 2,078,388 | 0 | 0 |
| `test_serial2.jl` | 28 | 12,409,948 | 0 | 0 |
| `test_finance.jl` | 18 | 5,252,301 | 0 | 0 |
| `test_targets.jl` | 166 | 11,650,760 | 0 | 0 |
| `test_debug.jl` | 89 | 32,152,460 | 0 | 1 |
| `test_fix.jl` | 5 | 3,260,885 | 0 | 0 |
| `test_soup.jl` | 7 | 4,300,967 | 0 | 0 |
| `test_time.jl` | 11 | 5,903,460 | 0 | 0 |
| `test_v49.jl` | 272 | 5,173,892 | 0 | 0 |
| **all twelve suites** | **767** | **109,170,893** | **0** | 3 |

The three runs left out are longer than 4 M clocks (`PW_RECORD_MAX`) and have no replay.

**What this shows.** The Verilog that JuliaXLS and XLS wrote behaves as the Julia function on these stimuli. The
model is the design source, so the replay cannot find a mistake of intent; sections 1 and 2 are for that.

## 4. cocotb, RTL and gate level: `test/test.py`

The Tiny Tapeout test bench (`tb.v` and IHP's behavioural model of the SRAM macro) runs the top level
`tt_um_jxls_protoweave` through the host SPI port, with the assembler (`tools/pwasm.py`) and host library
(`tools/pwhost.py`) that a board would use. The peers are written in Python.

| test | |
|---|---|
| test_host_interface | ID, IMEM write / read back, PINOUT |
| test_uart_tx | 4 bytes 8N1 |
| test_spi_loopback | MOSI -> MISO loopback, 3 bytes |
| test_i2c | write, then repeated-START read from an I2C target model (SM2) |
| test_uart_8e1 | parity framing |
| test_crc32 | against Python `zlib.crc32` (SM3) |
| test_usb_ls | USB low-speed device: SETUP + DATA0 -> ACK, IN -> staged DATA1 -> host ACK |
| test_eth10_link_pulses | 10BASE-T link pulses, intervals scaled 16x: TX on SM0 looped into RX on SM1 |
| test_lane_eth10_loopback | fast lane: a 60-byte Manchester frame with FCS on uo0 / uo1, looped into ui0, received into SM3's quarter |
| test_radio | the ring tuned to 13.56 MHz, the carrier measured on the pad, a UART through pad, wire and detector |

| netlist | result |
|---|---|
| RTL (`make -B` in `test/`) | 10 / 10 |
| place-and-route netlist with the cell models (`test/run_gl.sh`, the files of TT's gl_test action) | 9 / 9, `test_radio` skipped: the cell models have no delay, so the ring cannot run |
| netlist extracted from the GDS (section 5) | 9 / 9, `test_radio` skipped |

**Protocol models by others** (`test/thirdparty/`, RTL, CI job `thirdparty`). The unmodified PyPI packages cocotbext-uart
0.1.4, cocotbext-i2c 0.1.2 and cocotbext-spi 0.6.2 against images of the protocol compiler, in both roles; **12 of 12 pass**:

| their model | our role | what |
|---|---|---|
| `UartSink`, `UartSource` | transmitter, receiver | 115200 baud, 16 bytes; reception also at +2 % and -2 % |
| `SpiSlaveLoopback` | controller | modes 0 to 3, 1 MHz, 5 words both ways |
| `SpiMaster` | target | modes 0 to 3, 1 MHz, 4 words both ways in one frame |
| `I2cMemory` | controller | 400 kHz: write 4 bytes, read back 3 with repeated START, NACK from an absent address |
| `I2cMaster` | target | 400 kHz: write, read, silence at another address |

Their first run, on 4.8, found the first defect of section 6. The tests now read the FIFO in just the way that lost words
then. No such model was used for the other protocols.

Not run at the top level or at gate level: the coprocessor, the learned engine, the BIST, the protocol compiler's
images. They have the model suites and the trace replay only.

## 5. Physical sign-off

Flow: Tiny Tapeout's `tt_tool.py`, LibreLane 3.1.0rc1 in its official image (OpenROAD, Magic, Netgen, KLayout),
PDK IHP SG13CMOS5L, 8x4 tiles. Constraints: [`src/protoweave.sdc`](../src/protoweave.sdc), 22 ns clock (45.45 MHz),
0.25 ns setup and 0.05 ns hold uncertainty, 5 % derate. The figures below are in
[`signoff/metrics.json`](signoff/metrics.json) and [`signoff/sta_summary.rpt`](signoff/sta_summary.rpt), the flow's
own files of the build that is submitted: the `gds` workflow on GitHub for commit `6cfad08`
([run 51512391996](https://github.com/skoranne/ProtoWeave/actions/runs/51512391996)). The figures are of one run. The flow is not fully repeatable: 4.8 built on one day and stopped on
another with the same design sources, when the resizer met a long wire into a protected cell of the ring oscillator
(`RSZ-3006`). In 4.9 ordinary buffers (`osc.iso*` in `src/pw_ro.v`) stand between such wires and the ring.

| check | result |
|---|---|
| setup, slow corner (1.08 V, 125 C) | **+0.19 ns** at 22 ns, 0 violations |
| setup, typical (1.20 V, 25 C) / fast (1.32 V, -40 C) | +8.25 ns / +9.59 ns |
| hold, fast corner | **+0.23 ns**, 0 violations |
| hold, typical / slow | +0.37 ns / +0.61 ns |
| detailed routing | 0 violations |
| LVS (Magic extraction, Netgen) | match, 0 errors |
| antenna | 0 violating nets (150 antenna cells) |
| Tiny Tapeout precheck (KLayout DRC deck, pins, boundary, cell names) | passed |
| cells | 36,630 standard cells (4,233 flip-flops, 105 clock gates, 11,604 timing and clock buffers, 289 cells of the ring) and the SRAM macro; 54,761 fill and decap |
| cell area, utilisation | 592,683 µm², 55.5 % |
| wire length, vias | 2.42 m, 263,315 |
| power as the flow reports it (vectorless) | 12.9 mW |

**Clock.** The layout is constrained to 22 ns (45.45 MHz) at the slowest corner (1.08 V, 125 C). The examples and the default
clock are 50 MHz. Taking the 2 ns off the slacks above, this build meets 50 MHz at the typical corner (by 6.3 ns) and at the
fast one, and misses it at the slowest by about 1.8 ns: about 45.8 MHz is its limit at 1.08 V, 125 C. A local build with the
same sources and settings had +3.08 ns at the slow corner and +0.20 ns of hold (36,682 cells): the placement differs from
run to run, and the one that counts is the GitHub build above.
Protocol rates scale with the clock, and every tool takes the actual one.

**Why 22 ns.** At 20 ns the slow-corner result depends on the placement, which differs from run to run: 4.8 gave +0.69 ns, 4.9
-0.73 ns, and -1.24 ns with a slightly larger hold margin. The longest paths are in the state machines' shared datapath. A build that
passes only sometimes is not a submission, so the constraint was relaxed.

**Hold.** It closes with +0.23 ns at the fast corner, after 5,472 hold buffers (4,412 after clock-tree
synthesis and 1,060 after global routing, from the flow's logs), and does not depend on the clock. The
cause is about 0.5 ns of clock skew between flip-flops on the clock tree and flip-flops behind a clock gate (every
group of flip-flops with a common enable has one). The margin asked of the tool matters:
with 0.15 ns after both repair steps, builds of 4.9 ended between +0.06 ns and violations at the fast corner; with 0.2 and
0.25 ns one gave +0.15 ns, and with the 0.25 and 0.3 ns used here a local build gave +0.20 ns and the GitHub build +0.23 ns. A re-harden will move it. Timing is checked with one
set of wire parasitics (nominal), as Tiny Tapeout's flow does it: there is no RC min / max corner behind these slacks.

**Checks that are off, downgraded or noisy**, with the flow's own counts:

| item | state | why it is accepted here |
|---|---|---|
| OpenROAD PSM power-grid check | 12,839 violations as warnings, among them `Unconnected instance sram0/VDD!`; `ERROR_ON_PDN_VIOLATIONS` off | PSM does not follow the Tiny Tapeout SRAM stripe recipe (TT's own SRAM example fails the same way). The supplies are checked on the GDS instead: section 5.1 |
| IR-drop report | off (`RUN_IRDROP_REPORT`) | needs the same PSM grid; **no IR-drop number exists for this build** |
| Magic DRC, KLayout DRC, KLayout XOR in the flow | off: Tiny Tapeout's generated configuration turns them off | the precheck runs the KLayout DRC deck on the final GDS |
| Magic illegal overlaps | 24, as warnings (Tiny Tapeout's configuration does not make them errors) | not looked into one by one; LVS, the precheck's DRC and the checks of section 5.1 pass |
| max slew / max capacitance / max fan-out | 11 / 7 / 6 violations | design-rule limits, not timing failures |
| lint | 1 warning | |
| yosys equivalence step (`RUN_EQY`) | off | section 2 |

### 5.1 The GDS on its own: supplies, shorts, SRAM ports, and a simulation of what is in it

The flow's LVS takes the macro and the cells as black boxes, and its power-grid check does not work on this design.
The scripts of [`tools/layout`](../tools/layout/README.md) extract all metal and via layers of the final GDS, the
inside of the macro included, and check what usually goes wrong with a macro:

| check | result |
|---|---|
| nets that carry a supply and a ground label | 0 |
| top-level `VPWR` / `VGND` | one net each |
| SRAM supplies | `VDD!` and `VDDARRAY!` on `VPWR`, `VSS!` on `VGND` |
| labelled supply nets of any cell that do not reach `VPWR` / `VGND` | 0 |
| placed cells in the GDS | 91,392: the 36,631 of the netlist below and 54,761 fill and decap |
| SRAM signal ports found in the layout / reaching no other cell | 190 / 0 |
| cells found in the GDS | 36,631: 4,233 flip-flops, 105 clock gates, 1 SRAM, as in the flow's report |
| pins that are no port of the cell model, open inputs, nets with two drivers, nets without a driver | 0, 0, 0, 0 |
| cocotb gate-level suite on the netlist extracted from the GDS | 9 / 9, `test_radio` skipped |
| net cross-check of the DEF and the cell layouts (MAGPARSER `db_netxcheck`): 36,303 nets, 5.52 M shapes | 0 shorts, 0 opens, 0 pin conflicts, 0 unconnected pins |

These checks were run on the submitted GDS (GitHub's build of `6cfad08`). They can fail: a Metal4 bar across the power
stripes, the removal of the power shapes over the macro and the deletion of one routing via are each reported, on this GDS.

Limits: no devices are extracted, so the inside of each cell and of the macro is IHP's; unlabelled metal inside
the macro is not checked; the simulation is functional, without delays (the extracted parasitics are in the static
timing analysis); no SDF-annotated simulation has been run.

## 6. Defects of version 4.8, fixed in 4.9

Found by the review and the third-party models of section 4. `jx/test_v49.jl` has a test for each that fails on 4.8.

| defect of 4.8 | effect | 4.9 |
|---|---|---|
| Reading an SM's RX FIFO while it was empty could lose a word: the read reported level 0 and still popped, so a word that arrived during the read was dropped (43 of 301 arrival times in a sweep) | data loss for a host that polls the FIFO without asking for the level | a read that reports level 0 does not pop (0 of 301) |
| A host write to an unmapped address (0x440-0x47F, 0x4D0 and up) stayed pending and blocked reads of SM registers | stale read data | such a write is ignored |
| The lane's overflow flag was missed for a frame 1 to 7 bytes longer than its buffer when the next quarter's machine ran | a truncated frame looked complete | the flag is set whether that machine runs or not |
| Restarting a machine did not clear ISR | the first MSB-first word after a restart could carry old upper bits | ISR is cleared |

The suites of the time did not find the first one: their machines pushed so fast that the FIFO was never read empty. The
protocol compiler was corrected at the same time: it refuses machine numbers above 3, unknown parameters and lane rates the
receiver cannot follow, and an image first stops the radio, the lane and the learned engine that an earlier one left running.

## 7. Not verified

- **Anything on hardware.** No chip, no FPGA prototype, no measurement.
- **Analogue behaviour** outside the radio link ([RADIO.md](RADIO.md) has its transistor-level simulations): the 10BASE-T and USB line drivers (external parts), the SRAM's timing
  beyond its library model.
- **RTL against gates by proof.** Gate-level simulation of nine tests only.
- **IR drop** (above).
- **The clock of the demo board.** The board's RP2350 generates it. 10BASE-T needs 40 MHz within 100 ppm (a
  dedicated oscillator) and USB full speed 48 MHz; neither was tried on a board.
- **Protocol conformance.** No protocol was run against a certified implementation or a compliance suite; USB,
  CAN and Ethernet are checked against models written for this project.
- **The learned protocol engine** against a real device: it learned from simulated device models.
- **Mutation coverage** beyond the 38 deliberate faults of `jx/mutate.jl`. 36 of them are caught by `test_v49.jl`,
`test_v47.jl`, `test_protocols.jl`, `test_compiler.jl` or `test_finance.jl` (34 in one full run, two by a test
strengthened after it). The other two change nothing that can be seen: a second mechanism does the same job. The faults
were chosen by hand, most of them by a reviewer; on 4.8, 20 of 34 had survived.

## 8. Tools and AI use

- **JuliaXLS** (the author's Julia high-level-synthesis framework; not public) generated
  `src/pw_core.v` from `jx/pw_core.jl` through XLS (`opt_main`, `codegen_main`, release 11114), and provides the
  property checker of section 2. Nothing in the generated Verilog was edited by hand: `jx/xls/regen.sh`
  rebuilds it byte for byte from the committed XLS IR with the public XLS release.
- Icarus Verilog and cocotb (simulation); LibreLane, OpenROAD, Yosys, Magic, Netgen, KLayout (hardening); the Tiny
  Tapeout support tools (precheck); Lean 4; SymbiYosys; MAGPARSER (the author's layout engine) for the net
  cross-check.
- **AI.** Anthropic's Claude, through Claude Code (mostly Claude Opus 5.5 and Claude Fable 5.2; Claude Haiku 5.5 and Opus 5.6 for the last commits), wrote most of the
  Julia source of the core, the assembler, the protocol programs, the compiler's generators, the peer models, the
  tests, the flow and check scripts and the first drafts of the documents, and ran the tools. The commits carry
  its co-author line, one merge commit excepted. The author set the architecture and the goals, chose and rejected features, wrote JuliaXLS
  and decides what the repository claims.
- **How the AI's work was checked.** By the layers of this page, each reproducible with the command given. The
  properties of section 2 found defects that the tests had not. Before submission, three AI reviewers without
  access to the development history were asked to find reasons this entry would lose; the limits stated on this
  page and the removal of several claims come from that review.
- **What that leaves open.** The peer models and the design have one author, so an error common to both is
  possible. No person has read the generated Verilog line by line.
