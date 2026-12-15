# ProtoWeave verification

Verification has four layers. Each checks the one below it against an independent reference.

## 1. Golden model (Julia): `jx/test_protocols.jl`

The design source, `pw_step` in `jx/pw_core.jl`, is the cycle-accurate model. `jx/pw_sim.jl` wraps it with:

- behavioural SRAMs (one-cycle synchronous read, like the IHP macro);
- the pads and open-drain bus resolution with pull-ups;
- a bit-level host SPI master.

Every host access in the tests goes through the real host SPI pins. The protocol peers in `jx/peers.jl` are written
independently of the design:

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

Result: **130 / 130 pass** (`julia --project=<JuliaXLS> jx/test_protocols.jl`).

### Protocol compiler: `jx/test_compiler.jl`

Every generator of the protocol compiler ([PROTOCOL_COMPILER.md](PROTOCOL_COMPILER.md)) is compiled from a spec,
loaded into the golden model through the host SPI port (the image's own register writes) and run against an
independent peer (`jx/peers_generic.jl`, `jx/peers.jl`) or its partner protocol on another SM:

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

Result: **90 / 90 pass** (`julia --project=<env with JSON.jl> jx/test_compiler.jl`).

## 2. RTL equivalence (Julia model vs generated Verilog): `jx/trace_equiv.jl`

Every golden-model test run records each clock's full input vector (pads, the falling-edge pad sample and SRAM read
data) and full output vector (pads, SRAM address/write enable/write data). The MealyXLS vector test bench replays
each trace on the JuliaXLS-generated `src/pw_core.v` in Icarus Verilog and compares all 73 output bits on every
clock. Traces longer than 1.5 M clocks (the nominal-timing link-pulse runs) are not recorded; their behaviour is
covered by the time-scaled runs and the RTL test.

Result: **37 traces (all testsets, including USB, link pulses and the fast lane), 5,266,396 clock cycles, 0
mismatches**, on the RTL with the duplicated instruction register and again on the RTL with the third low-bit copy
(`irc`).

## 3. cocotb (RTL and gate level): `test/test.py`

This is the Tiny Tapeout test bench (`tb.v` plus the IHP SRAM behavioural model). It runs the top-level
`tt_um_jxls_protoweave` with the real SRAM macro model, through the host SPI port, using the same assembler
(`tools/pwasm.py`) and host library (`tools/pwhost.py`) that the demo board uses. Peers are written in Python.

| test | |
|---|---|
| test_host_interface | ID, IMEM write/readback, PINOUT |
| test_uart_tx | 4 bytes 8N1 |
| test_spi_loopback | MOSI->MISO loopback, 3 bytes |
| test_i2c | write then repeated-START read from an I2C target model (SM2) |
| test_uart_8e1 | parity framing |
| test_crc32 | against Python `zlib.crc32` (SM3) |
| test_usb_ls | USB low-speed device: SETUP + DATA0 -> ACK, IN -> staged DATA1 -> host ACK (host SPI at clk/8) |
| test_eth10_link_pulses | 10BASE-T link pulses, intervals scaled 16x: TX on SM0 looped back into RX on SM1; NLPs, then a code word |
| test_lane_eth10_loopback | fast lane: a 60-byte frame from SM2's quarter, Manchester with FCS on uo0/uo1, looped into ui0 (both clock edges sampled by `project.v`), received into SM3's quarter; data, FCS and flags checked |

Results: RTL **9 / 9 pass** (`make -B` in `test/`). Gate level, on the submission netlist with the sg13cmos5l cell
models and the SRAM model (`test/run_gl.sh`, the same files as TT's gl_test action): **6 / 6 pass** (8x4 netlist;
the USB, link-pulse and lane tests not yet run at gate level).

## 4. Physical sign-off

Flow: TT's `tt_tool.py --create-user-config`, then LibreLane **3.1.0rc1 in its official image**
(`ghcr.io/librelane/librelane:3.1.0rc1`, OpenROAD 26.4, Magic 8.3.706, Netgen 1.5.333), which is what
`tt-gds-action@ttihp27a` runs for ihp-sg13cmos5l. PDK IHP-Open-PDK e73adb40. Constraints: `src/protoweave.sdc`
(22 ns clock, 0.25 ns uncertainty, ±5 % derate, I/O budgets of the TT mux). `src/config.json`: placement
density 50 %, synthesis buffers kept.

| check | result |
|---|---|
| setup, slow 1.08 V 125 C | WNS **+1.56 ns** at 22 ns (Fmax about 48.9 MHz worst case) |
| setup, typical 1.20 V 25 C | WNS +3.25 ns (about 53 MHz) |
| setup, fast 1.32 V -40 C | WNS +4.02 ns |
| hold, all corners | WNS +0.10 ns (fast corner), 0 violations |
| detailed routing | 0 DRC violations |
| LVS (Netgen) | circuits match, 0 errors |
| antenna | 1 violating net (warning) |
| power (vectorless, as reported by the flow) | 14.3 mW |

The table is for the current RTL (lane with registered SRAM access, duplicated instruction register, low-bit copy),
run J in `tools/timing/README.md`. The TT precheck (KLayout DRC deck, pins, boundary, cell names: 10 / 10 on the
earlier layout) runs in the GitHub GDS action on every push. 50 MHz, the rate the examples and default dividers
use, has timing margin at the typical corner but not at the slow (1.08 V, 125 C) one.

Open items:
- 63 max-slew and 20 max-cap warnings remain (LibreLane warnings, not sign-off errors).
- `RUN_IRDROP_REPORT` is off: with this LibreLane release, PSM reports the TT SRAM stripe recipe as shorted to the
  macro's Metal4 OBS band, and TT's own ttihp-cmos5l-sram-example fails the same way. The macro GDS has no Metal4
  under the stripes there and LVS is clean. The same layout's IR drop with the previous OpenROAD release was
  0.18 mV worst.
- The precheck ran locally with KLayout 0.30.12 (TT pins 0.30.4 through Nix); the GitHub action re-runs it.

## Tool and AI use

- JuliaXLS (Julia -> XLS IR -> Verilog) generated the RTL from `jx/pw_core.jl`. The same function is the golden
  model, so the model and the RTL cannot drift apart.
- Icarus Verilog, cocotb, LibreLane/OpenROAD/Yosys/KLayout/Magic/Netgen (official LibreLane image for hardening; iic-osic-tools container for simulation) and the TT
  support tools (precheck).
- An AI coding assistant (Claude) wrote large parts of the Julia core, assembler, programs, test benches and
  documentation under the author's direction. The results above are what the tools report; nothing was
  hand-edited in the generated Verilog.
