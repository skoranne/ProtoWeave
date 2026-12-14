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
| Clock | 50 MHz target, signed off at 20 ns at all corners (slow corner +1.73 ns); constraints in [`src/protoweave.sdc`](src/protoweave.sdc) |
| State machines | 4 (barrel, 12.5 M steps/s each at 50 MHz), each with 256 instructions, 4-word TX/RX FIFOs, X/Y/Z, ISR/OSR, ALU with Z/C flags, CRC-32 |
| Pins | 8 bidirectional (per-pin open drain), 7 outputs, 5 inputs, 8 virtual flag pins; host SPI on ui[7:5]/uo[7] |

## Documents

- [docs/info.md](docs/info.md): Tiny Tapeout datasheet page (how it works, how to test).
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): block diagram, host protocol and register map.
- [docs/ISA.md](docs/ISA.md): instruction set and assembler directives.
- [docs/VERIFICATION.md](docs/VERIFICATION.md): verification plan and results, plus tool and AI use.

## Repository map

| path | |
|---|---|
| `jx/pw_core.jl` | the design (JuliaXLS source and golden model) |
| `jx/build_rtl.jl` | JuliaXLS -> `src/pw_core.v` |
| `jx/pw_sim.jl`, `jx/peers.jl`, `jx/test_protocols.jl` | golden-model simulator, independent protocol peers, tests |
| `jx/trace_equiv.jl` | replays all golden-model traces on the generated Verilog, every output on every clock |
| `src/project.v` | TT top level: core + SRAM macros |
| `tools/pwasm.py` | assembler (`.pws` -> JSON / hex) |
| `tools/pwhost.py` | host driver (any SPI transport); `tools/pw_mpy_demo.py` for the RP2350 demo board |
| `programs/` | `uart_tx`, `uart_rx`, `uart_tx_8e1`, `spi_ctrl` (modes 0-3), `i2c_ctrl`, `crc32` |
| `test/` | cocotb test bench (RTL and gate level) |

## Building and testing

```sh
julia --project=<JuliaXLS> jx/test_protocols.jl   # golden model
julia --project=<JuliaXLS> jx/build_rtl.jl        # regenerate src/pw_core.v
julia --project=<JuliaXLS> jx/trace_equiv.jl      # writes jx/equiv/run.sh (Icarus Verilog replay)
cd test && make -B                                # cocotb, RTL
cd test && make -B GATES=yes                      # cocotb, gate level (after hardening)
python3 tools/pwasm.py programs/uart_tx.pws       # assemble a program
```

The GDS is built by the Tiny Tapeout GitHub action (LibreLane, IHP SG13CMOS5L, SRAM macro recipe from
`ttihp-cmos5l-sram-example`).
