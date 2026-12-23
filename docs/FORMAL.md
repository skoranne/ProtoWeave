# Property checking a protocol

This tutorial shows how to prove that a ProtoWeave program does what its protocol requires, and how that proof
connects, step by step, to the silicon: from the program binary to the gate-level netlist. It uses the UART
transmitter (`programs/uart_tx.pws`) as the running example, and the same flow covers the SPI mode-0 and I2C
controllers. Everything lives under `formal/`.

**Status for version 4.7.** Links ① and ② are about programs and the instruction set, not about the RTL. The Lean
mirror of the instruction set does not have the `XCHG` bit that 4.7 added; the three programs proved here do not use
it. Link ③ is now the trace replay of [VERIFICATION.md](VERIFICATION.md), section 3, which is run on 4.7. Links ④
(SymbiYosys) and ⑤ (equivalence) were last run on RTL from before the 4.6 freeze and have not been repeated; ⑤ was
never closed. The temporal properties of the control blocks, written later with JuliaXLS's `@system` /
`@properties` / `check` and run on 4.7, are in [`formal/props`](../formal/props/README.md).

```
 programs/uart_tx.pws ──pwasm──► machine words ──────────────────────────────────────────────┐
        │                                                                                       │
 ① Lean: theorems about those words on the ISA semantics (ProtoWeave/ISA.lean)                  │
        │     kernel-checked, every byte                                                        │
 ② Lean model ≡ Julia golden model (jx/pw_sim.jl), tick by tick, every byte    lean_conformance │
        │     + the same predicates on the golden model at the real clock dividers               │
 ③ golden model ≡ RTL (src/pw_core.v), every output on every clock of those runs  replay_rtl    │
        │                                                                                       │
 ④ RTL invariants that hold for ANY program and ANY SRAM contents (SymbiYosys, PDR)  run_props   │
        │                                                                                       │
 ⑤ RTL ≡ gate-level netlist (Yosys equiv_*, whole top, all states)                  run_equiv    │
        ▼                                                                                       │
 synthesized IHP sg13cmos5l netlist ◄──────────────────────────────────────────────────────────┘
```

## What is proved, and what is trusted

| Link | Method | Strength | Trusts |
|---|---|---|---|
| ① program → protocol | Lean 4 theorems, `decide +kernel` over all 256 bytes, induction for "forever" | proof (for the stated scenario) | Lean kernel; that `ISA.lean` matches `sm_step` (link ②); the peer models |
| ② Lean ISA ↔ golden model | tick-exact trace comparison of the same binaries, 768 runs | exhaustive for those scenarios, not a proof | Julia, `pw_sim.jl` pin resolution |
| ② predicates at real speed | the Lean predicates re-implemented in Julia, random bytes, real dividers | testing | the Julia re-implementation of the predicates |
| ③ golden model ↔ RTL | the recorded runs replayed on `src/pw_core.v`, all outputs every clock | testing (the RTL is generated from the same model by JuliaXLS) | Icarus Verilog |
| ④ RTL invariants | SymbiYosys: `abc pdr` (P1-P3, P5, P6), k-induction with z3 (P4); both unbounded proofs | proof, any program / SRAM / pins | Yosys front end, ABC, z3; register identification (checked: see below) |
| ⑤ RTL ↔ gates | Yosys `equiv_make / equiv_simple / equiv_induct` | meant as a proof over all states paired by register; **not closed yet** (1033 of 3631 signals unproven; see Step 7) | Yosys, the liberty cell functions |

Not covered: timing (STA does that), the SRAM macro and the pads (black boxes), the host SPI port protocol, the fast
serial lane, multi-SM interaction, clock-divider fractions (the Lean model runs at divider 1; the dividers are
covered by ② at the shipped values).

## Step 0: tools

* Lean 4 (no Mathlib): `curl https://raw.githubusercontent.com/leanprover/elan/master/elan-init.sh -sSf | sh`; the
  project pins `leanprover/lean4:v4.36.0` (`formal/lean/lean-toolchain`).
* Julia ≥ 1.10 with `JSON` (the golden model, as for `jx/test_protocols.jl`); JuliaXLS + Icarus for step ③.
* Yosys, SymbiYosys and ABC: all in `ghcr.io/librelane/librelane:3.1.0rc1`. The container has no SMT solver; the
  `quiet` task and `discover_free.sh` need z3 on `PATH` (step 6 shows how to bring in a host z3). Everything else
  uses ABC's PDR, built in.

## Step 1: the binary goes into Lean

```
python3 formal/gen_lean_programs.py      # -> formal/lean/ProtoWeave/Programs.lean (7 programs)
```

The generator runs `tools/pwasm.py` and writes each program as a Lean value: the exact instruction words, the
configuration registers (`pinctrl`, `execctrl`, `shiftctrl`, CRC) and the initial pins, with the listing as
comments. The proofs are about these words, not about the assembly source:

```lean
/-- programs/uart_tx.pws -/
--   0: 2c270020    pull block        side 1 [7]
--   1: 3c072007    set x, 7          side 0 [7]
--   2: 18000001    out pins, 1
--   3: 00062002    jmp x--, bitloop  [6]
def uartTx : Program :=
  { name := "uart_tx", words := [0x2c270020, 0x3c072007, 0x18000001, 0x00062002],
    config := { pinctrl := 0x01400028, execctrl := 0x00000300, shiftctrl := 0x00002103, ... },
    initPins := 0x00000100, initDirs := 0x00000000, od := 0x00 }
```

To add your program, append a line to `PROGRAMS` in `formal/gen_lean_programs.py` (Lean name, source, `-D`
defines) and rerun it.

The model the words run on:

* `ProtoWeave/ISA.lean`: the instruction decoder and one tick of one state machine (`exec`, `step`), written to
  mirror `sm_step` in `jx/pw_core.jl` field by field: delay ticks, side-set (applied even when stalled, overriding
  the instruction's pin write), the wrap rule, the pin write port `rotl32(mask(count), base)`, shifts, autopush /
  autopull, the ALU, CRC. Its header lists the abstractions: divider 1, one SM, no fast lane / TIME / host port.
* `ProtoWeave/System.lean`: a closed system, the SM plus a **peer** (the device on the other end of the wires) that
  drives `ui` pins and pulls `uio` lines low; the uio lines resolve as on the board (pull-ups, open drain:
  `oe = (dir & ~od) | (~out & od)`). `runSys p peer n st` runs `n` ticks and returns the observed trace (`uo` pads
  and `uio` lines after each tick).

## Step 2: write the property as an executable predicate

Properties are Bool functions on the trace (`ProtoWeave/Props.lean`), so the same text can be evaluated (`#eval`),
proved, and re-implemented in Julia. For the UART the strongest form is the exact waveform:

```lean
/-- 8N1 for byte b, T ticks per bit, after `pre` ticks of idle -/
def uartExpected (T pre : Nat) (b : Nat) (n : Nat) : List Bool :=
  (List.range n).map fun t =>
    if t < pre then true                                  -- idle / previous stop bit
    else if t < pre + T then false                        -- start bit
    else if t < pre + 9 * T then bit b ((t - pre - T) / T) -- data, LSB first
    else true                                             -- stop bit, idle

def uartWave (n b : Nat) : List Bool :=                   -- what the program actually does on uo0
  uoPin 0 (runSys uartTx Peer.none n { sm := initState uartTx [b], peer := () }).1
```

and a receiver's view (`uartDecode`: find the falling edge, sample mid-bit, check start and stop bits). For the
SPI controller the predicate `spiMode0Ok` states: CS frames the transfer and falls once; SCK is low whenever CS is
high; exactly 8 rising SCK edges; MOSI changes only while SCK is low; MOSI at the rising edges is the byte, MSB
first; the byte received is the target's. `i2cWriteOk` states: SDA changes while SCL is high exactly twice (START
falling, STOP rising); 10 rising SCL edges; SDA at the first 8 is the byte, MSB first; the ACK is reported as 0;
the bus ends idle. Write the predicates in linear time (`zip`, `filterMap`; no `getD` in a loop): the kernel will
evaluate them 256 times.

Try them first:

```
cd formal/lean && lake build ProtoWeave.Props
cat > /tmp/t.lean <<'EOF'
import ProtoWeave.Props
open ProtoWeave
#eval uartWave 96 0xA5 == uartExpected 8 8 0xA5 96      -- true
#eval uartDecode 8 (uartWave 96 0xA5)                   -- some 165
EOF
lake env lean /tmp/t.lean
```

## Step 3: prove it for every byte

`ProtoWeave/Proofs/*.lean`. A "for every byte" statement is reduced to a Bool computation that the Lean **kernel**
evaluates (`decide +kernel`): the proof certificate is checked by the kernel itself, no compiled code is trusted.
There is **no `native_decide`** anywhere in the project.

```lean
def uartWaveF (b : Nat) : Bool := uartWave 96 b == uartExpected uartT uartT b 96
theorem uartWave_c0 : chunk uartWaveF 0 = true := by decide +kernel     -- bytes 0..15
...                                                                      -- 16 chunks
theorem uartWave_all : ∀ b, b < 256 → uartWaveF b = true := all256 uartWaveF ...

theorem uart_tx_waveform (b : Nat) (hb : b < 256) :
    uartWave 96 b = uartExpected uartT uartT b 96
```

The 256 cases are split into 16 chunks of 16, one theorem each (`chunk`, glued by `all256`): one 256-case
`decide` kept the kernel's evaluation cache for all of them and needed more than 30 GB; chunks need under 2 GB and
lake checks the modules in parallel. "Forever after" properties use one induction lemma:

```lean
theorem runSys_fixpoint (h : sysStep p pr st = st) :
    ∀ n, runSys p pr n st = (List.replicate n (obsOf p pr st), st)
```

so it is enough to show (by evaluation) that the system has reached a fixed point.

Theorems (all kernel-checked):

| Theorem | Statement |
|---|---|
| `uart_tx_waveform` | every byte: uo0 is exactly idle 8 ticks, start 8 ticks, 8 data bits LSB first 8 ticks each, then high (96 ticks, tick-exact) |
| `uart_tx_decodes` | every byte: a mid-bit sampling receiver decodes it back, start bit low, stop bit high |
| `uart_tx_idle_forever` | every byte: after the frame the system is at a fixed point and TX stays high forever |
| `uart_tx_back_to_back` | two queued bytes (every first byte, every second byte): no gap, the stop bit is exactly 8 ticks |
| `spi_mode0_transaction` | every byte out (and its partner byte `b xor 0xA5` in, so every value in): `spiMode0Ok`, and afterwards a fixed point (CS high forever) |
| `i2c_write_byte` | every byte, START + write + STOP to an acknowledging target: `i2cWriteOk`, then a fixed point (bus idle forever) |
| `step_delay`, `step_halted`, `seqpc_wrap` | general: a delay tick changes only the delay counter; a halted SM never changes; the sequential pc honours `.wrap` |
| `runSys_fixpoint`, `all256`, `sysEq_eq` | the glue lemmas above |

```
cd formal/lean
lake build                     # all proofs
lake exe pwtrace > ../lean_traces.txt     # 768 traces for step ②
```

Limits of ①: the statements are about the scenario they name (a target that answers as the peer model does, the
host pushing the words before the start, divider 1). The SPI theorem covers every transmitted byte and every
received byte, but not all 65536 pairs (that would be `native_decide` territory or a symbolic proof).

## Step 4: the Lean model agrees with the golden model

```
julia --project=<env with JSON> formal/julia/lean_conformance.jl formal/lean_traces.txt
```

Part 1 runs each traced case on `jx/pw_sim.jl` (the golden model JuliaXLS compiles to the RTL): the same program
JSON, divider 1.0, the same TX words, peer models that behave as the Lean peers (the SPI target shifts on falling SCK
while CS is low; the I2C target acknowledges after every 9th falling SCL since START). A recorder peer samples the
pads and lines one clock after every SM0 step (the barrel: one step every 4 clocks), so that the peers have reacted,
as in Lean. It drops the first head slot after the start, which is the fetch of pc 0. Every tick must match.

Part 2 checks the same predicates on the golden model at the shipped dividers (uart 13.5625: 434 clocks per bit;
spi 2; i2c 17.86), with random bytes, a 40-byte UART stream with the host refilling the FIFO, 1 to 4 byte SPI
transactions, and I2C writes. This covers what Lean abstracted: fractional dividers, the host port, FIFO refills.

## Step 5: the golden model agrees with the RTL

```
julia --project=<JuliaXLS> formal/julia/replay_rtl.jl formal/lean_traces.txt formal/build/replay 8
bash formal/build/replay/run.sh
```

With `PW_RECORD=1` every golden-model run records its inputs (pins, SRAM read data) and outputs every clock; the
script reruns 8 conformance cases per protocol and all property runs, and writes one MealyXLS vector test bench per
run, which drives `src/pw_core.v` and compares `uo`, `uio_out`, `uio_oe`, `mwe`, `maddr`, `mdin` every clock (as
`jx/trace_equiv.jl` does for the protocol test suite).

## Step 6: invariants of the RTL for any program

```
podman run --rm -v $PWD:/w:z -v /lib64:/lib64:ro -w /w ghcr.io/librelane/librelane:3.1.0rc1 \
    bash -c 'PATH=/w/bin:$PATH formal/yosys/run_props.sh inv quiet'    # quiet needs z3 on PATH: see run_props.sh
```

`formal/yosys/gen_harness.py` appends assertions to a copy of `src/pw_core.v` (inside the module, so they can name
its registers). `pw_core.v` is generated and its registers are anonymous (`__st_<k>`); the harness finds the few it
needs from their next-state logic (the instruction register loads `m`, its duplicate loads `~m`, the barrel slot
loads itself + 1, TIME is a 32-bit +1 counter, the ring of state machines shifts sm[4] → sm[3] → sm[2]), and reads
every register's reset value from the reset branch. The SRAM read data `m` and all pins are free inputs: the
proofs hold for any program, any SRAM contents, any pin activity.

| | Property | Task |
|---|---|---|
| P1 | the duplicated instruction register always holds the complement of `ir` | inv |
| P1c | the low-bit copy `irc` equals `ir[4:0]` after the first clock out of reset (skipped on RTL without it) | inv |
| P2 | the barrel slot advances by one every clock: each SM steps exactly once every 4 clocks | inv |
| P3 | TIME counts every clock | inv |
| P5 | the program SRAM is written only in the quarter of the SM whose fetch slot this is, and only while that SM is stopped (host program writes and lane frame writes alike) | inv |
| P6 | in reset the chip drives no pin and writes nothing | inv |
| P4 | with the host port idle (CS_n high) the chip is inert: no SRAM write, `uio_oe = 0`, `uo = 0`, and every register except the synchronisers, TIME, the instruction registers, the slot and the fast-lane receiver's line monitors stays at its reset value | quiet |

All are unbounded proofs (not bounded checks): `inv` with ABC's PDR, `quiet` by k-induction with z3 (or `quiet_pdr`
with PDR, slower). The register guesses are checked by the
proofs themselves: had the harness picked the wrong register for, say, the run flag in P5, the proof would fail.
After regenerating the RTL the numbering may change: `gen_harness.py` re-finds the registers; the P4 exceptions
(`PW_FREE`) can be re-found with `formal/yosys/discover_free.sh` (BMC with z3; each counterexample names a register
that moves while idle).

## Step 7: RTL ≡ gates

```
podman run --rm -v $PWD:/w:z -w /w ghcr.io/librelane/librelane:3.1.0rc1 \
    formal/yosys/run_equiv.sh <run>/06-yosys-synthesis/tt_um_jxls_protoweave.nl.v sg13cmos5l_stdcell_typ_1p20V_25C.lib
```

Gold is the RTL top (`src/project.v` + `src/pw_core.v`), gate the netlist LibreLane's synthesis wrote, with the
standard cells read from the liberty file with their logic functions (the Verilog cell models use UDPs, which Yosys
does not read). `equiv_make` pairs the flip-flops by name (synthesis keeps the RTL register names), `equiv_simple`
proves each paired signal from its fan-in cone, `equiv_induct` proves the rest by induction, and
`equiv_status -assert` fails if anything is unproven. The SRAM macro is cut out of both sides first
(`cut_sram.py`): the solver cannot model the black box, so its read data becomes one shared free input and its
input pins become compared outputs. The gold buses are split into bits (`splitnets`) so that the flip-flops pair
with the netlist's bit-level names.

**Status (December 2026): not closed, so this step is not yet a working gate.** On the LibreLane synthesis
netlist (3045 flip-flops) of the RTL with the duplicated instruction register, `equiv_make` pairs 3631 signals;
`equiv_simple -seq 2` proves 2598, `equiv_induct` proves no more, and 1033 stay unproven: whole registers such as
`core.__st_6`, `core.__st_30`, and the SRAM write data `sram_din`. The run takes 4 hours. Unproven is not a
mismatch, since no counterexample was produced. The likely cause is that synthesis removed or merged some
flip-flops (constant bits, the inverted duplicate of `ir`), which leaves RTL registers without a partner, so their
fan-out cannot be proved structurally.

Next things to try: `eqy` with its partitioning; `equiv_struct` / `equiv_purge` plus an inductive strengthening
for the unpaired registers; or per-SM partitioning, or ABC `cec` on the combinational cut. Until one of them works,
the gate-level check is simulation: `jx/trace_equiv.jl` replays the golden-model traces on the netlist, and the
cocotb suite runs on the post-layout netlist. That netlist also adds buffers, clock tree and fillers, which this
step does not cover (LVS does).

## Recipe: adding a new protocol

1. Write the program (`programs/<name>.pws`), and a Julia peer for it if it talks to a device (`jx/peers.jl`).
2. Add it to `PROGRAMS` in `formal/gen_lean_programs.py`; run the generator.
3. In `Props.lean`, write the peer (if any) as a `Peer σ` and the property as a Bool predicate on the trace; check
   it with `#eval` on a few inputs, and look at the waveform (`uoPin`, `uioPin`).
4. Find a run length after which the system is at a fixed point (`sysEq (sysStep …) st`), so that "forever"
   follows from `runSys_fixpoint`.
5. In a new `Proofs/<Name>.lean`: `def myF (b : Nat) : Bool := …`, the 16 chunk theorems (copy a block such as
   `Proofs/Spi.lean`), then the readable theorem. Time one chunk first; if a chunk takes more than a minute or a
   few GB, make the predicate linear, shorten the run, or split the module (as `I2c0..3`).
6. Add the case to `Main.lean` (trace export) and to `conformance` / `properties` in `lean_conformance.jl`, with the
   same peer in Julia. Run steps 4 and 5.
7. Steps 6 and 7 do not depend on the program; rerun them when the RTL or the netlist changes.

## The UART example end to end: commands and measured results

Measured on an Apple M-series laptop (Lean, Julia) and the 48-core build server (Yosys, Icarus), December 2026.

| Step | Command | Result | Time |
|---|---|---|---|
| ① | `python3 formal/gen_lean_programs.py` | 7 programs | < 1 s |
| ① | `cd formal/lean && lake build` | all theorems kernel-checked, no `sorry`, no `native_decide` | 2 min 43 s clean (18 CPU-min, 8 cores) |
| ① | `lake exe pwtrace` | 768 traces (256 UART, 256 SPI, 256 I2C) | < 1 s |
| ② | `julia formal/julia/lean_conformance.jl formal/lean_traces.txt` | uart 256/256, spi 256/256, i2c 256/256 tick-exact; at real dividers: UART 40-byte stream decoded, SPI 24/24 random 1-4 byte transactions, I2C 6/6 | 10 s + 3 s (plus compile) |
| ③ | `replay_rtl.jl` + `run.sh` | 55 test benches, 3,061,616 clocks, 0 mismatches | 16 min |
| ④ | `run_props.sh inv` | P1, P1c, P2, P3, P5, P6 proved (PDR) | 17 s |
| ④ | `run_props.sh quiet` | P4 proved (k-induction, z3) | 13 s |
| ⑤ | `run_equiv.sh` (LibreLane synthesis netlist of this RTL, 3045 flip-flops) | FAIL: 2598 of 3631 paired signals proved, 1033 unproven, no counterexample (see Step 7) | 4 h |

Per-theorem kernel cost (16 bytes per chunk, one core): UART waveform about 3 s, idle-forever about 3 s, two-byte
waveforms about 5 s, SPI about 7 s, I2C about 20 s per chunk.

## Files

| File | |
|---|---|
| `formal/gen_lean_programs.py` | pwasm → `Programs.lean` (+ `formal/programs_manifest.json`) |
| `formal/lean/ProtoWeave/ISA.lean` | decoder and SM tick semantics (mirrors `sm_step`) |
| `formal/lean/ProtoWeave/System.lean` | SM + peer closed system, pin / line resolution, `runSys` |
| `formal/lean/ProtoWeave/Props.lean` | trace predicates and peer models |
| `formal/lean/ProtoWeave/Proofs/*.lean` | the theorems |
| `formal/lean/Main.lean` | `pwtrace`: trace export |
| `formal/julia/lean_conformance.jl` | step ② |
| `formal/julia/replay_rtl.jl` | step ③ |
| `formal/yosys/gen_harness.py`, `pw_core.sby`, `run_props.sh`, `discover_free.sh` | step ④ |
| `formal/yosys/run_equiv.sh`, `cut_sram.py` | step ⑤ |
