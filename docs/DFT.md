# Built-in self-test and repair

ProtoWeave tests itself after manufacturing and works around what it finds. The parts that can fail without
killing the chip are mapped out:
- a bad SRAM quarter or block;
- a bad state machine (one of four).

The parts every function needs are only detected, not repaired:
- the shared datapath;
- the host port.

**No scan chains.** Tiny Tapeout does not insert scan chains, and the flow gives no scan access. So everything here
is built-in: the chip runs the tests, and the host reads the results over SPI.

**Where it lives.** The source is `jx/pw_bist.jl`, called from `pw_step`. It is compiled by JuliaXLS with the rest of
the core and checked by `jx/test_bist.jl`.

| Engine | What it covers | How |
|---|---|---|
| **MBIST** | the 1024 x 32 program SRAM: stuck-at, transition and address-decoder faults | March C- (10N operations) with a host-chosen data background; bad 32-word blocks, failure count, first failing address and syndrome |
| **Repair** | a bad SRAM quarter; a bad state machine | QMAP: each state machine fetches from any physical quarter. FENCE: a marked state machine is held stopped and can never drive a pin |
| **LBIST** | each state machine's state (registers, FIFOs, flags) and the shared datapath as it acts on them | a 32-bit MISR compacts the architectural state of the selected state machines once per barrel turn while a self-test program (`programs/selftest.pws`) runs; the expected signature comes from the golden model |
| **Software repair** | bad words inside a good quarter | the BIST block map goes to the host. The host places programs, lane frame buffers, LPE tables and HE vectors in good blocks |

## How each engine works

### Memory BIST (March C-)

**The algorithm.** March C- is

```
{w0}  up(r0, w1)  up(r1, w0)  down(r0, w1)  down(r1, w0)  {r0}
```

- "0" is the data background (register BBG) and "1" its complement.
- It runs over a word range (BRANGE), normally all 1024 words.
- Running it with the backgrounds 0x00000000, 0x55555555, 0x33333333 and 0x0F0F0F0F also covers coupling between
  neighbouring bits of a word.

**What a failure records.**
- the bit of its 32-word block in BMAP;
- the failure count (BFAIL[15:0]);
- for the first failure only, its address (BFAIL[25:16]) and syndrome, read XOR expected (BSYN).

**Sharing the SRAM port.** The MBIST does not get its own SRAM port. It takes the HE engine's input of the SRAM
multiplexer, which works because the two never run at the same time. Its request comes from its registers, like
every other SRAM client of this core, so the SRAM address path gains no multiplexer input and no logic depth.

**Speed.** A request is granted in the fetch slot of its quarter, when that quarter's state machine is stopped: one
operation every 4 clocks. A full March C- takes 10 × 1024 × 4 ≈ 41 k clocks plus slot alignment, measured at
47.5 k clocks (about 1 ms at 45 MHz).

**Comparing reads.** A granted read is compared one clock later, when the SRAM output arrives (a one-stage
pipeline), against an expected value held in a register.

### Repair: QMAP and FENCE

**QMAP: moving a state machine to another quarter.** `QMAP[2k+1:2k]` is the physical quarter that state machine k
fetches from. Reset is `0xE4`, the identity map.

- **No timing cost.** The quarter of the state machine in the fetch slot is a register (`q3`), loaded one clock
  ahead from QMAP. The fetch address becomes `{q3, pc}` instead of `{id3, pc}`: a register replaces a 2-bit adder,
  so the fetch path gets shorter, not longer.
- **Everything follows the map.** The lane, the coprocessors, the learned protocol engine and the MBIST all match
  their physical quarter against `q3`.

**Two state machines can share a quarter.** Each has its own PC and wrap range, so they can split the 256 words, or
run the same code.

**FENCE: taking a state machine out.** `FENCE[k]` holds state machine k stopped:
- its commit is forced to "not enabled", so SMEN and CTRL cannot start it;
- a fenced state machine never executes, so it never drives a pin.

**Repairing a dead quarter (`jx/test_bist.jl`).** In the test, all of quarter 1 is stuck at 0:
1. The MBIST marks blocks 8-15, which is quarter 1, as bad.
2. State machine 1's program, loaded there, gives a wrong signature.
3. The host fences state machine 3, maps state machine 1 to quarter 3 (`QMAP = 0xEC`) and reloads.
4. State machine 1 then produces exactly its golden signature.

The chip keeps working with three state machines.

### Logic BIST (signature)

**What is compacted.** The MISR (BMISR) takes ring stage 4, the state machine that committed in the previous clock,
from registers. It compacts that state machine while the state machine is selected in BMMASK and running. Covered:
- X, Y, Z, ISR and OSR and their bit counts;
- the PC, the CRC and the Z/C flags.

**The update.** It is a 32-bit MISR with the CRC-32 polynomial: `misr = (misr >> 1) ^ (lsb ? 0xEDB88320 : 0) ^ sig`.

**Timing.** The MISR is fed from registers, not from the commit logic, so it is off the critical path.

**The self-test program.** `programs/selftest.pws` exercises:
- every ALU operation, with immediates and registers;
- the Z/C flags;
- both shift directions;
- the CRC unit;
- the MOV variants (invert, bit reverse);
- conditional jumps and loop counters.

It uses no pins and no FIFOs, and it ends with HALT. So the signature is a fixed function of the hardware and of the
barrel phase at which the host's SMEN write lands. Both are reproduced by the cycle-accurate golden model, which
gives the expected signature for each state machine.

**Locating a fault.** One state machine is selected at a time.
- A wrong signature in one state machine is a fault in that state machine's state: fence it.
- Wrong signatures in all four point at the shared datapath or the SRAM. In that case the MBIST says which.

In the test, x[3] of state machine 2 is stuck at 1. Only state machine 2's signature differs.

## Registers (`0x4B0 + r`)

| r | addr | name | fields |
|---|---|---|---|
| 0 | 0x4B0 | BCTL | write [0] start March C- (clears the results); read [0] busy, [1] done, [2] fail, [6:4] element, [25:16] current word |
| 1 | 0x4B1 | BBG | data background |
| 2 | 0x4B2 | BRANGE | [9:0] first word, [25:16] last word (reset 0-1023) |
| 3 | 0x4B3 | BMAP | bad 32-word blocks (bit b = words 32b .. 32b + 31); writable |
| 4 | 0x4B4 | BFAIL | [15:0] failing reads (saturating), [25:16] first failing word |
| 5 | 0x4B5 | BSYN | first syndrome (read XOR expected) |
| 6 | 0x4B6 | QMAP | [2k+1:2k] physical quarter of state machine k (reset 0xE4) |
| 7 | 0x4B7 | FENCE | [3:0] state machines held stopped |
| 8 | 0x4B8 | BMISR | signature (write: seed) |
| 9 | 0x4B9 | BMMASK | [3:0] state machines compacted |

## Test and repair procedure (host)

1. Stop all state machines (SMEN = 0) and leave QMAP at the identity map.
2. MBIST: for each background (0, 0x55555555, 0x33333333, 0x0F0F0F0F), write BBG and BRANGE, write BCTL = 1,
   poll until done, then read BMAP / BFAIL / BSYN. OR the maps together.
3. A quarter with any bad block:
   - If the problem is only a few blocks, keep the quarter and place code and buffers around those blocks
     (software repair).
   - If the quarter is mostly bad, fence one state machine and map the state machine that owned the bad quarter to
     a good one.
4. LBIST: load `selftest`, seed BMISR, set BMMASK to one state machine, start it with SMEN, wait for HALT and read
   BMISR. Compare with the golden signature for that state machine.
   - One mismatching state machine: fence it.
   - All mismatching: the chip has a shared-logic fault.
5. Write the resulting QMAP and FENCE. The protocol compiler and the host loader then place programs for the
   logical state machines.

## Limits

- **Results are not kept.** There are no fuses: QMAP and FENCE are registers, so the host repeats the test (or stores
  the result) at every power-up.
- **The SRAM has no spare rows or columns.** The IHP macro has none, so repair is by quarter (hardware) or by block
  (software). JuliaXLS's MBIST generator (`MBIST.jl`, with spare-row/column BIRA) applies to SRAMs it compiles
  itself, not to this hard macro.
- **No ATPG coverage figure.** The LBIST covers architectural state through a functional program. Logic that the
  program never sensitises, for example pin input paths and the host port, is not covered. Without scan there is no
  structural (ATPG) coverage number.
- **Unreachable quarters.** A quarter that no state machine maps to has no fetch slot, so host access to it waits.
  Run the MBIST with the identity map.
