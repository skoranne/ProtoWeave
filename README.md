![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg)

# ProtoWeave: a reprogrammable protocol engine (Tiny Tapeout IHP, SG13CMOS5L)

ProtoWeave is an entry for the Jane Street protocol emulator ASIC competition. It bit-bangs protocols with four
independent PIO-style state machines that share one execute datapath round-robin (a barrel). Each has a
256-instruction program in a shared 1024 x 32-bit IHP SRAM and its own clock divider, FIFOs, shift registers,
ALU state, CRC unit and side-set. Programs are written in a small assembly language, and
the host loads them over SPI at run time. UART, SPI and I2C are the required protocols; the same engine covers 8E1
parity, CRC-checked framing and more.

The hardware is written in **Julia** and compiled to Verilog by **JuliaXLS**. The whole core is one pure function,
`pw_step(state, inputs) -> (state, outputs)` in [`jx/pw_core.jl`](jx/pw_core.jl). The same function is the
cycle-accurate golden model used by the tests.

| | |
|---|---|
| Tiles | 8x4 (1724 x 711 um), IHP SG13CMOS5L, 1 x RM_IHPSG13_1P_1024x32 SRAM |
| Clock | signed off at 22 ns (45.45 MHz) at all corners (slow corner +1.56 ns, about 48.9 MHz); about 53 MHz at the typical corner, so the 50 MHz used by the examples runs at typical conditions; the 10BASE-T lane needs 40 MHz. Constraints in [`src/protoweave.sdc`](src/protoweave.sdc) |
| State machines | 4 (barrel, 12.5 M steps/s each at 50 MHz), each with 256 instructions, 4-word TX/RX FIFOs, X/Y/Z, ISR/OSR, ALU with Z/C flags, CRC-32 |
| Fast serial lane | full-clock-rate SERDES: NRZ / NRZI / Manchester, bit stuffing, sync word, CRC, end-of-packet states, both-edge input sampling; frame buffers in stopped SMs' program memory. 10BASE-T Ethernet frames at a 40 MHz clock |
| Coprocessors | linear-HE MAC (LWE mod 2^32: encrypted sums and weighted sums, n up to 511) and a FIX tag=value engine (parse and check, finalize, auto-reply on the lane); see [docs/COPROCESSORS.md](docs/COPROCESSORS.md) |
| Learned protocols | learns timing, sync and response tables from a teacher device, then answers in its place; see [docs/LEARNED_PROTOCOLS.md](docs/LEARNED_PROTOCOLS.md) |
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
julia --project=<JuliaXLS> jx/build_rtl.jl        # regenerate src/pw_core.v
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
