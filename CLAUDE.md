# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

ProtoWeave is a Tiny Tapeout chip (IHP SG13CMOS5L, 8x4 tiles, top module `tt_um_jxls_protoweave`, 50 MHz typical, 22 ns at the slow corner): a
reprogrammable protocol engine, entered in the Jane Street Protocol Emulator ASIC competition. The whole core is one
pure Julia function, `pw_step(s::Top, i::TopIn) -> (Top, TopOut)` in `jx/pw_core.jl`. JuliaXLS compiles it to
`src/pw_core.v`; the same function, run in Julia, is the cycle-accurate golden model for every test.

## Commands

`<JuliaXLS>` is a checkout of the JuliaXLS package (the author's Julia high-level-synthesis framework,
https://juliaxls.ai; not in this repo, and it is not public). Only the RTL build,
trace replay, `formal/props` and the `sky130/` and `tools/lsyn_area.jl` flows need it. The golden-model tests and the protocol compiler need only an
environment with `JSON.jl`, plus `python3` on `PATH` (the Julia side shells out to `tools/pwasm.py`).

```sh
# Golden model (Julia). Each file is a script of nested @testsets; there is no name filter.
julia --project=<env> jx/test_protocols.jl     # core + USB + 10BASE-T + lane; also includes the three files below
julia --project=<env> jx/test_cop.jl           # multiply-accumulate coprocessor   } run alone, or as part of
julia --project=<env> jx/test_lpe_core.jl      # learned protocol engine in core   } test_protocols.jl
julia --project=<env> jx/test_bist.jl          # MBIST / logic BIST / repair       }
julia --project=<env> jx/test_compiler.jl      # protocol compiler
julia --project=<env> jx/test_targets.jl       # SPI / I2C targets
julia --project=<env> jx/test_serial2.jl       # LIN, DMX512, MIDI, 1-Wire
julia --project=<env> jx/test_debug.jl         # JTAG, SWD, SWO, PS/2
julia --project=<env> jx/test_finance.jl       # ITCH / OUCH
julia --project=<env> jx/test_fix.jl           # FIX (fix_rx, fix_tx, host session layer)
julia --project=<env> jx/test_soup.jl          # SoupBinTCP framing and heartbeats
julia --project=<env> jx/test_time.jl          # IRIG-B time code, heartbeat / watchdog
julia --project=<env> jx/test_radio.jl         # radio mode: oscillator, detector, two chips over a modelled air
julia --project=<env> jx/test_matrix.jl        # conformance sweep, 3-5 min; REWRITES docs/protocol_matrix.json and
                                               #   the tables in docs/PROTOCOLS.md (--tables: only rewrite tables)
julia jx/learn/test_lpe.jl                     # stand-alone learned-engine study (I2C, CAN, USB LS)

# RTL
julia --project=<JuliaXLS> jx/build_rtl.jl     # jx/pw_core.jl -> src/pw_core.v (PW_XLS=plain: no resource sharing)
julia --project=<JuliaXLS> jx/trace_equiv.jl   # records all test_protocols.jl traces, writes jx/equiv/run.sh
bash jx/equiv/run.sh                           # Icarus replay: every output, every clock; look for MISMATCH

# cocotb (Icarus), top level with the SRAM behavioural model
cd test && make -B                             # RTL
cd test && make -B COCOTB_TEST_FILTER=test_uart_tx    # one test (cocotb 2.x, pinned in test/requirements.txt)
PDK_ROOT=<pdk> test/run_gl.sh [netlist.v]      # gate level, as TT's gl_test action runs it

# Assembler and protocol compiler
python3 tools/pwasm.py programs/uart_tx.pws [-o out.json] [-D NAME=VALUE]
julia --project=<env> jx/pwc/pwc.jl examples/protocols/mixed.md -o out/    # -> image.json, report.md, .pws
julia --project=<env> jx/pwc/pwc.jl --list                                 # protocols and their parameters

# Formal (docs/FORMAL.md has the full sequence)
python3 formal/gen_lean_programs.py            # programs/*.pws -> formal/lean/ProtoWeave/Programs.lean
cd formal/lean && lake build && lake exe pwtrace > ../lean_traces.txt
julia --project=<env> formal/julia/lean_conformance.jl formal/lean_traces.txt
formal/yosys/run_props.sh [inv quiet]          # SymbiYosys; needs sby (librelane container), z3 for `quiet`
```

Simulation knobs (environment): `PW_RECORD=1` records per-clock traces into `ALL_TRACES` (`PW_RECORD_MAX` caps the
length, default 1.5 M clocks); `PW_MEN_X=1` makes the SRAM model return garbage when not enabled.

The GDS is not built locally by default: the Tiny Tapeout GitHub actions (`gds`, `precheck`, `gl_test`, `viewer`,
`docs`, `test`) run on every push, with LibreLane configured by `src/config.json`, `src/protoweave.sdc` and
`src/pdn_cfg.tcl`. `main` serves the GDS viewer site, so it should only carry a configuration that passed the full CI.

## Generated files: edit the source, not the output

| output | source | regenerate with |
|---|---|---|
| `src/pw_core.v` | `jx/pw_core.jl` (+ `pw_cop.jl`, `learn/lpe.jl`, `pw_bist.jl`) | `jx/build_rtl.jl`, then replay with `jx/trace_equiv.jl` |
| tables between `<!-- matrix:NAME -->` markers in `docs/PROTOCOLS.md`, `docs/protocol_matrix.json` | `jx/test_matrix.jl` | run it |
| `formal/lean/ProtoWeave/Programs.lean` | `programs/*.pws` | `formal/gen_lean_programs.py` |
| `jx/learn/rtl/lpe_core.v` | `jx/learn/lpe.jl` | `jx/learn/build_lpe.jl` |

`lsyn/` holds frozen RTL snapshots with their routed results (a synthesis benchmark); they are not the live design.
`sky130/` is a separate internal SKY130 test chip built with the JuliaXLS physical flow; the submission is the IHP
build in `src/`.

## Architecture

**One step function.** `pw_step` is a Mealy machine: all state lives in the immutable `Top` struct (fixed-width
unsigned fields, `Bool`s, `NTuple`s), and each call is one clock. XLS generates a single stage and cannot retime it,
so all pipelining is written by hand in the Julia source (registered SRAM requests, look-ahead registers, the
duplicated instruction registers `ir` / `irb` / `irc`). A change that adds a register stage changes cycle-level
behaviour, and every recorded trace must still match.

**Barrel.** Four PIO-style state machines (`SM`) sit in a ring of registers and share one execute datapath
(`sm_step`). Each clock the head executes one instruction and moves to the tail, so every SM steps once every
`NSM = 4` clocks. Tests and peers scale all bit periods by `TS = NSM`. The program SRAM is read for the SM
two places behind the head and its output is registered, so the SRAM access time is not in the execute path.
The four SMs are not four sets of flip-flops: their state rotates through the four ring stages, so a fault in a
ring stage or in the datapath affects all four (the logic BIST detects it, FENCE cannot work around it).

**One SRAM, six clients.** A single 1024 x 32 macro (address = `sm << 8 | pc`) holds the four programs. One
fixed-priority multiplexer serves instruction fetch, host program access, the fast lane's frame buffers, the learned
engine's tables, the multiply-accumulate coprocessor, and the memory BIST, which shares the coprocessor's input (they
never run together). A quarter is only usable as a buffer when its SM is stopped. `src/project.v` is the
hand-written TT top: the core plus the SRAM macro, pin wiring and the reset synchroniser (`rst_n` is asserted
asynchronously and released on a clock edge).

**Blocks beside the barrel**, all inside `pw_step`:
- `Loom` (`loom_step`): the fast serial lane, a full-clock-rate SERDES (NRZ / NRZI / Manchester, stuffing, sync
  word, CRC) for USB full-speed framing and 10BASE-T frames.
- `jx/pw_cop.jl`: the vector multiply-accumulate coprocessor (mod 2^32). Write "multiply-accumulate", never "MAC"
  alone. It can serve as the linear part of an LWE homomorphic scheme; no security level is claimed. The FIX engine
  that sat here was removed in 4.7: globals 22-31 (`0x496-0x49F`) read 0 and ignore writes, and `tools/pwcop.py` has
  no FIX helpers.
- `jx/learn/lpe.jl`: the learned protocol engine. `jx/learn/` also has its stand-alone study and host search.
- `jx/pw_bist.jl`: March C- memory BIST with a bad-block map, a go/no-go MISR signature, QMAP quarter remap and
  FENCE (holds an SM stopped).
- `jx/pw_radio.jl` (silicon 4.8, `docs/RADIO.md`; analogue simulations in `analog/`): on/off-keyed carrier from a ring oscillator
  and a carrier detector. The oscillator itself is `src/pw_ro.v`, hand-instantiated cells in a loop (the one part not
  generated from Julia); the core gets its output as the inputs `ro` / `roe` and passes `ro` to the pads
  combinationally. `PWSim` models it in continuous time (`sim.t`, `ro_speed`), and `pair!` steps two chips with
  different clocks together.

**Host interface.** Everything is configured over a bit-level SPI target (`Host`) on `ui[7:5]` / `uo[7]`. Host
writes to an SM are held in one pending slot and applied when that SM comes round. Address map: `0x000-0x3FF`
program memory, `0x400-0x43F` SM registers, `0x480-0x495` globals, lane and coprocessor, `0x496-0x49F` reserved,
`0x4A0-0x4AF` learned engine, `0x4B0+` BIST, `0x4C0+` radio. Pins are one 32-entry space: 0-7 `uio`, 8-15 `uo`, 16-23 `ui`, 24-31 virtual. Full register map and ISA:
`docs/ARCHITECTURE.md`, `docs/DATASHEET.md`, `docs/ISA.md`.

**Test structure.** `jx/pw_sim.jl` (`PWSim`) wraps `pw_step` with the SRAM model, wired-bus resolution with
contention counting, and a bit-banged host SPI master (`hwrite!`, `hread!`, `hpush!`, `hpop!`, `load!`). Tests never
poke state directly; every access goes through the host SPI pins. Protocol peers (`jx/peers*.jl`) are written
independently from the protocol specifications and are pushed onto `sim.peers` to run every clock. The cocotb bench
(`test/test.py`) repeats a subset on the Verilog top using the Python host tools.

**Software stack.**
- `tools/pwasm.py` assembles `.pws` programs to JSON (instruction words plus SM register values). The Julia
  simulator, the protocol compiler, cocotb and the Lean generator all call this one assembler.
- `jx/pwc/` (module `PWC`) is the protocol compiler: spec (JSON / Markdown table / Dict) -> per-channel programs,
  SM and pin allocation, clock dividers -> `image.json`, the ordered host register writes. Each protocol is a
  generator registered with `@protocol` in a `protocols_*.jl` file; new files must be `include`d at the bottom of
  `ProtoWeaveCompiler.jl`.
- `tools/pwhost.py` is the host driver over any SPI transport; `tools/pw{usb,can,eth10,cop,fin,serial2,debug}.py` are the
  host-side halves of individual protocols (framing, CRCs, FIFO formats).

**Adding a protocol** normally touches no hardware: a generator in `jx/pwc/`, a peer in `jx/peers_*.jl`, a test file,
and a row in `docs/PROTOCOLS.md`. Changes to `jx/pw_core.jl` mean regenerating the RTL, replaying all traces, and
re-running the TT CI for timing.

**Version.** The core is 4.9 (`PW_VERSION = 0x00040900`): 4.7 plus the radio mode (4.8) and four fixes (`docs/VERIFICATION.md` section 6). Against 4.6, 4.7 adds the XCHG instruction (an OUT that also
shifts the pins in, in the same step) and the RX FIFO level in the RX read word, has the reset synchroniser in
`src/project.v`, sets the lane receiver's done / CRC-good flags one clock after the frame end, and has no FIX
engine. Programs and compiler images written for 4.6 run unchanged on 4.7.

**No silicon exists.** Every result is simulation (golden model, RTL, gate-level netlist) or a check of the
place-and-route flow. Do not write "measured" or "the chip does" for anything that implies hardware.
