# Temporal properties of the control blocks (`formal/props`)

Link ④ of `docs/FORMAL.md` proves invariants of the whole RTL with SymbiYosys. The files here add what that
chain does not state: **temporal properties of each control block** (ordering, response, starvation,
deadlock, latency), written with `JuliaXLS.Formal` (SMV / SystemVerilog-assertion style forms), decided by
an explicit-state engine and certified in Lean 4. Guide to the property language: `FORMAL.md` in the JuliaXLS
repository.

```sh
julia --project=<JuliaXLS> formal/props/run_all.jl                 # all blocks, with Lean (about 15 min)
PW_LEAN=0 julia --project=<JuliaXLS> formal/props/run_all.jl       # engine verdicts only
julia --project=<JuliaXLS> formal/props/run_all.jl fifo bist       # some blocks
PW_QMAP_SWEEP=1 julia --project=<JuliaXLS> formal/props/host_pending.jl   # all 256 QMAP values
```

Set `JULIAXLS` to a JuliaXLS checkout. JuliaXLS is the author's Julia high-level-synthesis framework
(https://juliaxls.ai); its source is not public at the time of writing, so these runs cannot be repeated without
it. `--project` is needed only for `JSON.jl`, which the simulator of the golden model loads. Lean files go to
`formal/props/build/` (ignored).

## How a model is tied to the design

`pw_core` as a whole does not fit an explicit-state engine (thousands of state bits). Each file models one
block: its control registers, with the data path reduced to what the properties need. A model that is not
compared with the design proves nothing about it, so every file first checks **model = golden model**:

| block | file | golden code | comparison |
|---|---|---|---|
| FIFO | `fifo.jl` | `fifo_update` + callers' guards | exhaustive: all 10,240 (state, input) combinations |
| State machine execution (the four machines of the barrel) | `sm_exec.jl` | `sm_step` + `sm_commit` | 200,000 random (state, instruction, host action) samples: next en / valid / stalled / dly / FIFO levels, stall, push, pop, pc change |
| Host SPI target | `host_spi.jl` | head of `pw_step` | co-simulation: 801,166 clocks of 3,000 SPI frames with random bit timing, commands and aborts |
| Pending host accesses, QMAP | `host_pending.jl` | `pw_step`, pending slots | golden model at SCK = clk/2 and clk/4: every written word looked up in the state |
| Program SRAM port | `sram_port.jl` | `pw_step`, SRAM port | golden-model run with a looping machine and host writes: fetch-slot rules on every clock |
| MBIST March C- sequencer | `bist.jl` | `bist_step` + `bist_cmd` | exhaustive: all 1,152 (state, input) combinations |

The first and last are exhaustive, so those models *are* the golden control logic (for one data bit, and
for a three-word range). The others are tests of the abstraction, not proofs of it.

## What is proved

"Lean" means: every verdict of the run, proof or counterexample, was checked by Lean.

| block | properties | result |
|---|---:|---|
| `fifo.jl` | 13 | all proved, Lean. Without the callers' guards 5 fail (overflow, underflow, order) |
| `sm_exec.jl`, TX side / RX side | 26 each | all proved except the covers of the other side, Lean. Both FIFOs together: 26 proved (16,200 states, engine only) |
| `host_spi.jl` | 23 | all proved, Lean |
| `host_pending.jl` | 12 + 9 | all proved for a QMAP that is a permutation (16,516 and 8,244 states, engine only: too many states for the Lean export) |
| `sram_port.jl` | 19 | 17 proved, 2 refuted on purpose (below), Lean |
| `bist.jl` | 16 (+2) | all proved, Lean; the march takes exactly 10 grants per word |

Highlights:

- **No starvation of a blocked instruction** (`sm_exec.jl`): a blocking `PULL` / autopull `OUT` on an empty
  TX FIFO, a blocking `PUSH` / autopush `IN` on a full RX FIFO and a `WAIT` always complete (or the machine is
  stopped), given that the host serves the FIFOs and the awaited pin level is present when the machine steps.
  Without a serving host the first two are refuted with a loop, as they must be.
- **One pending slot is enough** (`host_pending.jl`): with host events of one kind at least 8 clocks apart
  (the SPI port needs 64 per word), a host write is applied within 3 clocks, is never replaced before it is
  applied, an RX pop likewise, a program read within 7 clocks, and a register read always follows the write
  and the pop before it.
- **The SRAM slot of a running machine is never taken** and its program is never written
  (`sram_port.jl`); one access per clock; the SRAM enable is on exactly when an access is made; the lowest
  priority (the multiply-accumulate coprocessor or the MBIST, on one shared input) is served whenever the others
  pause, and its request is not forgotten.
- **The march terminates** on any grant pattern in which the port is granted again and again (`bist.jl`), never
  leaves the programmed range, reads before it writes each word, and compares every granted read.

## Findings

1. **A quarter that QMAP maps out cannot be accessed, and an access to it blocks the pending slot.** QMAP is
   host-writable (`0x4B6`); the repair of `docs/DFT.md` writes values that are not permutations on purpose
   (`0xEC`: machine 1 moves to quarter 3, quarter 1 is abandoned). A quarter that no machine maps to is never
   in the fetch slot, so a host program write to it waits forever; the next host write replaces it, and a
   register read issued behind it does not complete until then. `host_pending.jl` refutes `write_lands`,
   `write_kept`, `mem_read`, `read_kept` and `reg_read` for QMAP `0xe0`, and the golden model agrees: 16 of
   76 written words are lost, exactly the 16 program words of the abandoned quarter. For the 24 permutations
   nothing is lost, also at SCK = clk/2 (`PW_QMAP_SWEEP=1` checks all 256 values in the model). Consequence
   for the host loader: after a repair it must never address the abandoned quarter; the hardware does not
   reject or time out such an access.
2. **Host program accesses to a running machine** (`sram_port.jl`, properties `write_applied` and
   `read_is_asked`, refuted on purpose). `docs/ARCHITECTURE.md` says program memory is accessible only while
   its machine is stopped. The properties show what happens otherwise: a write is dropped (the pending slot
   is cleared), and a *read* is answered with the SRAM output of that machine's fetch, not with the word
   that was asked for. Confirmed on the golden model: with machine 0 looping at pc 0 on the word `0x00000000`,
   a host read of word `0x020` (`0xdeadbeef` in the SRAM) returns `0x00000000`.
3. **A host push into a full TX FIFO is dropped** (`sm_exec.jl`, cover `c_dropped` is reachable): the host has
   to read the level first (`R_FSTAT`). Documented behaviour, now with a reachable witness.
4. Two properties I first wrote were wrong and were refuted: a cover that asked for a push into a full RX
   FIFO in the clock of a pop (the guard uses the occupancy before the pop, so the push waits one turn), and
   `wait_served` without a serving host (the host may load a blocking `PULL` while a `WAIT` is stalled).

## Not covered

The fast serial lane (`loom_step`: line coding, stuffing, CRC, end of packet), the learned protocol engine,
the multiply-accumulate coprocessor, the pin multiplexing in `pad_out`, the data path of the state machines, and
clock-divider arithmetic. The models are of the Julia golden model; links ③ and ⑤ of `docs/FORMAL.md` carry
that to RTL and gates. The SM execution, host SPI, pending-slot and SRAM-port models are tied to the golden
model by testing, not by proof.
