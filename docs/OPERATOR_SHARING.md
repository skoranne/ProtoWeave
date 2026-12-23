# Operator sharing and exclusivity

**The tool.** JuliaXLS has an operator-sharing checker (`OpSharing`, `scripts/op_sharing.jl` in the JuliaXLS
repository; JuliaXLS is the author's Julia high-level-synthesis framework, https://juliaxls.ai, and its source is
not public at the time of writing, so the commands below need a checkout of it). It reads XLS IR, and for every large operator computes the condition under which the operator's
result can reach an output, a state update or a channel. Two operators of one kind whose conditions never hold
together are mutually exclusive, so one operator can do both jobs.

**What it reports.**
- The groups of operators it proved exclusive, with the area that sharing each group saves after paying for the
  input multiplexers.
- The pairs of large operators it could not prove exclusive.
- A what-if analysis: name hardware units by the state fields their operators read, assume some of them are made
  exclusive by a mode or busy register, and see the area that register would save.

## ProtoWeave results

**Version.** This study was run on the 4.6 core, which still contained the FIX engine (removed in 4.7; the 4.6 run
named it as one more unit). It has not been rerun on 4.7. Rows about that engine alone have been removed. The
other figures are those of the 4.6 run, and the sharing savings below include it.

**How it was run.** On `pw_core.ir`, the IR before optimisation, whose single parameter is the packed `(Top, TopIn)`.
`struct_bit_map(Top, TopIn)` names every operator's source fields. The cost model is in NAND2 gate equivalents
(GE). In it a variable shift costs one multiplexer level per amount bit that can be 1, and a shift by a constant
is wiring.

```
julia scripts/op_sharing.jl pw_core.ir --types jx/pw_core.jl Top TopIn \
      --unit 'HE=^s[.]cop[.]h' --unit 'LPE=^s[.]lpe' --unit 'LANE=^s[.]loom' \
      --unit 'BIST=^s[.]bist' --unit 'SM=^s[.](sm|ir)' --unit 'HOST=^s[.]host' [--assume HE,LPE]
```

**Large operators by unit:**

| Unit | Large operators | GE |
|---|---|---|
| State machine datapath (head of the barrel) | 58 | 9624 |
| Learned protocol engine | 28 | 2472 |
| Fast lane | 34 | 2648 |
| Host port | 16 | 1072 |
| BIST | 9 | 684 |
| Multiply-accumulate coprocessor (unit HE) | 3 | 672 |

**What a mode register would save** (sharing savings, GE; 4.6 run, "the removed engine" is the one named above):

| Units made mutually exclusive | Saving |
|---|---|
| none (proved exclusive as designed) | 520 |
| HE, the removed engine and the learned engine | 352 |
| all background engines (HE, the removed engine, LPE, BIST, lane) | 320 |

## Findings

**A mode register is not worth it.** Making the background engines mutually exclusive saves nothing. The greedy
groups even come out smaller, because forcing exclusivity merges operators of very different widths.
- **Adders.** These engines' large operators are mostly 16- and 32-bit adders. An n-way input multiplexer costs
  about as much as an adder, so shared adders never pay.
- **Shifters.** Their few variable shifters (LPE nibble insert/extract, lane) select
  bytes or nibbles. They cost 2 multiplexer levels, not 5.

**The large operators that are not exclusive sit in the state machine datapath, and the ISA makes them concurrent.**
Each of these is a 32-bit rotation, built from a left-shift and right-shift pair:
- **Input:** the pins rotated by `in_base` (used by IN, MOV and WAIT; always active).
- **Write port:** the write-port mask and value rotated by `out_base` or `set_base`. This port is already shared
  by OUT, MOV, SET and PIN.
- **Side-set:** the side-set mask and value rotated by `side_base`. Side-set happens in the same clock as the
  instruction's own pin write.

No mode register can make the write port and the side-set exclusive without changing the instruction set. Neither
can it separate the state machine from the engines: they run in parallel by design.

**What XLS left unshared although the checker proved it exclusive:**
- 16-bit IN, OUT and ALU shifters, which are exclusive by opcode (about 360 GE after multiplexers).

They are on the state machine's execute path, the design's critical timing path, so sharing them would trade slack
for under 1 % of the area.

## The rotated pin masks: where the shifters came from

**The source wrote them.** The masks were written as `rotl32(mask32(n), b)`.
- `mask32(n)` is a thermometer code: one comparator per bit, no shifter.
- `rotl32(x, b)` is `(x << b) | (x >> (32 - b))`.
- Julia lowers `<<` and `>>` to its `shl_int` and `lshr_int` intrinsics. JuliaCompiler maps those one to one to XLS
  `shll` and `shrl` (`_BINOPS` in `julia_compiler/calls.jl`).
- XLS `opt_main` keeps both shifters. It does not know that the shifted value is a thermometer code, so it has no
  cheaper form to choose.

`jx/why_shifter.jl` shows this per kernel. For each one it lists the shift intrinsics in Julia's typed IR, the
variable shifts in the XLS IR (as emitted and after `opt_main`), and a Yosys + ABC gate count:

| Kernel | Julia `shl_int` / `lshr_int` sites | XLS variable shifts (emitted → opt) | Cells | Area (NAND2) |
|---|---|---|---|---|
| `rotl32(mask32(n), b)` (as written before) | 2 / 2 | 2 → 2 | 597 | 750 |
| `mask32(n)` | 1 / 1 (in the loop; constant after unrolling) | 0 → 0 | 74 | 70 |
| `rotl32(x, b)` | 1 / 1 | 2 → 2 | 453 | 668 |
| `rotmask32(n, b)` (shifter-free) | 3 / 3 (all in `mask32` loops) | 0 → 0 | 311 | 320 |

So the rotated mask costs a full 32-bit rotator (668 of its 750) on top of the thermometer.

**The rewrite.** `rotmask32(n, b)` (`jx/pw_core.jl`) builds the same function from comparators. Bit k is set when
`(k − b) mod 32 < n`. Let e = b + n. Then the mask is:
- `mask32(e) & ~mask32(b)` when e ≤ 32;
- `~mask32(b) | mask32(e − 32)` when e > 32 (the run wraps past bit 31).

It costs three thermometer banks, a 6-bit add and a select: 320 against 750 in this gate count. `why_shifter.jl`
checks it against the original for every count 0–63 and base 0–31, for both the write-port and side-set forms.

**What it does in the whole design.** Measured with Yosys + ABC on the IHP typical library, in µm² of cell area:

| RTL | Timing-driven (`abc -D 22000`) | Area-only (`abc`) |
|---|---|---|
| As shipped (`rotl32(mask32(n), b)`) | 458,775 | 461,748 |
| Hand-written `rotmask32` for both masks | 458,974 (+0.04 %) | 461,721 (−0.01 %) |
| JuliaXLS `IRRewrite` pass on the shipped source (4 shifts rewritten, all proved) | 458,818 (+0.01 %) | 461,518 (−0.05 %) |

The difference is within synthesis noise. In the full design, ABC already reduces these two shifters: each mask is
a function of only 9 bits (count and base), which leaves it little to gain. The rotator cost shown in the table above
is real only for a standalone rotator.

So `pw_step` keeps `rotl32(mask32(n), b)`, and `jx/build_rtl.jl` leaves the pass off by default
(`PW_IR_REWRITE=1` turns it on). `rotmask32` stays in `jx/pw_core.jl` for the study, and it is checked by
`jx/why_shifter.jl`.

## The compiler pass: JuliaXLS `IRRewrite`

The same rewrite, done by the compiler for any design (`src/backend/ir_rewrite.jl` in JuliaXLS):

**What it rewrites.** A variable `shll` or `shrl` of one of these values becomes comparator logic:
- a low thermometer (ones in bits [0, c));
- a high thermometer (ones in bits [z, w));
- a one-hot value, or zero (bit j).

**How it recognises them.** By the value, not by the code pattern:
- it cuts the shifted value's cone at its narrowest set of nodes, using max-flow;
- it evaluates the value for every assignment of those nodes, up to 16 bits;
- it reuses a node of the cone as the count when one fits, including `min(n, K)`.

**How each rewrite is proved.** Before a rewrite is kept, JuliaXLS LEC proves the old and new logic equal by SAT,
with the cut and the shift amount left free. That covers every context the node can appear in. A rewrite that
fails the proof is left out.

**Where it helps.** It pays off where the shifted value has many live bits that synthesis cannot reduce. In the
standalone kernels it cut a rotated mask from 750 to 304 gate equivalents, a shifted high mask from 450 to 118, and
a shifted one-hot value from 144 to 87.
