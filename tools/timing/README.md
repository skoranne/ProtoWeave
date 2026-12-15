# Timing closure prediction for the JuliaXLS-generated core

Predicts the post-route setup slack of the 8x4 tile from the RTL, in minutes instead of a 70-minute hardening run,
and shows which registers to fix. Calibrated on one routed run of the tile and checked against the others.

| file | what |
|---|---|
| `../../jx/xls_pareto.sh` | XLS level: shortest clock period per pipeline depth with the XLS delay models (sky130, asap7) |
| `wlm_fit.py` | fits a fan-out wire-load model (wire capacitance per fan-out, mean and quantiles) from a routed run's SPEF |
| `predict_in_container.sh` | LibreLane synthesis of an RTL version, then `predict.tcl` in each mode, then `pareto.py` |
| `predict.tcl` | OpenROAD/OpenSTA at the slow corner (1.08 V, 125 C): fan-out repair, wire-load model on every net, optional resizer setup repair, project SDC |
| `actual.tcl` | the same reports from a routed netlist + SPEF (the reference) |
| `pareto.py` | groups the violating register-to-register paths by startpoint register: the few registers that cause most of the negative slack |

## Method

1. **XLS level.** `codegen_main --clock_period_ps=1` makes the XLS scheduler report the shortest feasible period.
   Sweeping the pipeline depth gives the period / pipeline-register Pareto front.
2. **Gate level.** Synthesis exactly as in the hardening flow (LibreLane `Yosys.Synthesis`). On that netlist:
   - nets above the SDC fan-out limit (10) are buffered (`repair_design -pre_placement`), as the flow does after
     placement;
   - every net gets a wire capacitance from its fan-out, `C_wire(fo)`, taken from the routed SPEF of a reference run
     of the same tile (`wlm_fit.py`). The 90th percentile per fan-out (`q90`) is used: critical paths run through the
     long nets, not the average ones;
   - `+repair`: the resizer's setup repair (`repair_timing`), which the flow runs after placement, CTS and global
     routing;
   - STA against `src/protoweave.sdc`. Ideal clock: the reference run's clock skew is 0.5 ns, inside the 0.25 ns
     uncertainty plus the derates for this purpose.
3. **Pareto.** `pareto.py` on the violating paths, by startpoint register, cumulative share of the total negative slack.

Running it (in the LibreLane image used for hardening):

```
python3 tools/timing/wlm_fit.py runs/wokwi/final/spef/nom/tt_um_jxls_protoweave.nom.spef --out tools/timing/wlm_base.json
podman run --rm --user 0 -e WLM_Q=q90 --entrypoint bash -v <work>:/w:z -v <pdk>:/pdk:z -v tools/timing:/t:ro,z \
  ghcr.io/librelane/librelane:3.1.0rc1 /t/predict_in_container.sh /t/wlm_base.json asis+repair
```

`<work>` holds a copy of `src/` (with `config_merged.json` from a `tt_tool.py --harden` run) and `tt/`.

## Results (slow corner, 20 ns clock)

Three versions of the core: `base` (commit 01d1eb4, no fast lane), `lane` (with the fast serial lane), `dup` (lane,
instruction register duplicated).

**XLS delay models** (shortest period, ns; in brackets the pipeline registers XLS adds):

| version | sky130, 1 stage | sky130, 2 stages | asap7, 1 stage | asap7, 2 stages |
|---|---|---|---|---|
| base | 9.39 | 9.34 (69) | 4.18 | 4.13 (71) |
| lane | 9.39 | 9.35 (66) | 4.18 | 4.13 (71) |
| dup | 9.35 | 8.52 (98) | 3.50 | 3.24 (88) |

- The logic depth is the same for all three versions: XLS sees no difference between `base` (which closes with 1.7 ns
  to spare) and `lane` (which fails by 0.8-1.3 ns). The difference is physical: fan-out and wire load.
- Pipelining does not pay: pw_core is a Mealy machine whose state feeds back every clock, so the recurrence through
  the state bounds the period. Two stages gain 1-9 % for 66-98 extra flops, and they delay every output by one clock,
  which breaks the cycle-exact pin timing the golden model defines. PIPELINE mode stays an experiment; the build
  uses one stage (`--pipeline_stages=1`).

**Gate level with the wire-load model** (register-to-register WNS, ns):

| version | WLM mean | WLM q90 | WLM q90 + repair | **actual (post-route)** |
|---|---|---|---|---|
| base | +9.65 | +1.62 | +1.62 | **+1.73** |
| lane | +3.44 | -7.98 | -0.55 | **-0.83** (run 1), **-1.28** (run 2, post-GRT repair) |
| dup | +4.11 | -6.85 | +0.08 | **-1.35** (B: buffers kept), **-3.99** (A: `DESIGN_REPAIR_REMOVE_BUFFERS`) |
| lowcopy | | | | **-2.76** (C: flow of B), **-3.15** (D: ABC without `buffer -c`) |
| sramreg | | | | **-0.63** (E: flow of B), **-0.44** (F: placement density 50 %); at 22 ns **+1.56** (J) |

- The mean wire load is far too optimistic; the q90 table with resizer repair lands within 0.1-0.7 ns of the routed
  result for both reference designs. Calibrated on `base`, it predicted `lane`'s failure before the run.
- Removing the synthesis buffers and rebuilding the trees before placement (`rebuffer` mode) predicts worse results
  (`dup`: -3.88 ns with repair). That mode cannot see placement, so it is the pessimistic bound for the flow setting
  `DESIGN_REPAIR_REMOVE_BUFFERS`. The A/B runs settle it: with buffer removal (A) the routed slack is -3.99 ns, 0.1 ns
  from the rebuffer prediction (-3.88); keeping the synthesis buffers (B) gives -1.35 ns. The flow keeps them.

**Pareto of the violations.** Post-route `lane`: all 15 (run 1) and 18 (run 2) violating paths start at bit 0 of the
instruction register (`ir`, the registered SRAM output). Its synthesis buffering is a chain: a `buf_1` driving nine
loads and the next buffer, about 20 levels deep, 16 ns of the 20 ns period. One register, 100 % of the TNS. The
pre-layout Pareto (`lane`, q90) ranks the host / SRAM write-enable logic first (83 % of TNS) and `ir` among the
rest: before repair, the long paths dominate; the resizer fixes those and leaves the fan-out chain.

The fix, in `jx/pw_core.jl`: a second copy of the instruction register, `irb`, stored inverted so synthesis cannot
merge it with `ir`; it feeds the operand field of IN, OUT, MOV and ALU (shift counts, source and destination
selects), which halves the load on each `ir` bit. Prediction `lane` -0.55 ns -> `dup` +0.08 ns.

**Result of the duplication (run B, post-route).** WNS -1.35 ns (lane run 2: -1.28 ns), TNS
-27.5 ns, 61 violating paths. The prediction (+0.08 ns) was 1.4 ns optimistic. The Pareto has not changed: 59 of the
61 paths, 99.3 % of the TNS, still start at `ir[0]` (the flip-flop whose D input is SRAM output bit 0), through the
same buffer chain. `irb` took the IN/OUT/MOV/ALU operand loads, but bit 0 also feeds the JMP target, the SET
immediate, the WAIT / PIN pin index and the delay / side-set decode, so its chain is still long. Next steps: give
the low operand bits (0-4) their own copies for JMP / SET / WAIT / PIN, or let synthesis build balanced fan-out
trees for `ir` instead of chains.

**Both next steps tried (runs C and D, post-route, slow corner).** `lowcopy`: a third copy `irc` of `ir[4:0]`
(reset 0x1f so synthesis keeps it apart) feeds the JMP target, SET immediate and WAIT / PIN index
(`jx/pw_core.jl`; golden model 130/130, trace equivalence 37 traces, 5,266,396 cycles, 0 mismatches).

| run | RTL | synthesis | WNS | TNS | violating | hold WNS | DRC / LVS / antenna |
|---|---|---|---|---|---|---|---|
| B | dup | DELAY 4 (`buffer -c -N 10`) | -1.35 | -27.5 | 61 | ok | 0 / 0 / 0 |
| C | lowcopy | as B | -2.76 | -107.5 | 124 | +0.13 | 0 / 0 / 0 |
| D | lowcopy | `src/abc_delay4_nobuf.abc`: DELAY 4 without `buffer -c`; OpenROAD builds the fan-out trees after placement | -3.15 | -200.8 | 120 | +0.11 | 0 / 0 / 0 |

- The copy worked for what it targeted: no violating path starts at `ir` any more in C or D.
- The no-chain synthesis (D) is worse, like run A: the placer-stage repair builds its trees from `buf_1` cells
  driving 17 loads (0.9-1.3 ns slew), so trees are no better than ABC's chains here. The flow keeps the B setting;
  the script stays in `src/` for reference.
- **The real limiter is now visible: every one of the worst paths ends at the SRAM** (all 42 of its data / address /
  enable inputs: 32 `A_DIN` + 8 `A_ADDR` + `A_WEN` / `A_REN`). In C the worst starts at the fast lane's `pinsel`
  register (`__st_47`, RX pin select [20:16]); in D at a ring SM field. The cone, all in one clock (`loom_step` in
  `jx/pw_core.jl`): RX pin select (32:1 mux) -> line decoder -> word assembly (`rw`, `rwn`, `rqv`) -> write request
  -> SRAM address mux and the variable shift `rw >> (32 - rwn)` -> `A_DIN`. Arrival 24.4 ns against 21.6 ns
  required (the SRAM's setup is 0.47 ns). With ir off the critical list the placement-dependent spread between runs
  (B -1.35 vs C -2.76 on near-identical logic) is about 1.5 ns, so B was partly luck.
- Next fix (architecture, not synthesis): register the lane's buffer write: drive the SRAM write from the word
  already in `rq` / `rqv` at the start of the clock (one clock later than now; the lane has a 4-clock slot anyway)
  and register the selected RX pin bit. That cuts the cone at the SRAM.

**The SRAM-write fix (runs E and F).** `loom_step` now decides each buffer access from the lane state at the start
of the clock (`l.rqv`, `l.rq`, `l.rfin`, `l.raddr`, `l.tst`, `l.tnv`, `l.tcrcph`, `l.taddr`); a word completed in
this clock is written in a later slot, and the last partial word is right-aligned into `rw` at the end of the
frame, so the variable shift is no longer in front of the SRAM. The RX pin bit was left unregistered: once the SRAM
was off the cone it no longer mattered. Golden model 130/130, compiler 90/90, cocotb RTL 9/9, trace equivalence
37 traces / 5,266,396 cycles / 0 mismatches, RTL invariants (P1-P6) proved.

| run | RTL | setting | WNS | TNS | violating | hold WNS | DRC / LVS / antenna |
|---|---|---|---|---|---|---|---|
| E | sramreg | flow of B | -0.63 | -6.67 | 17 | +0.12 | 0 / 0 / 0 |
| F | sramreg | `PL_TARGET_DENSITY_PCT` 50 | -0.44 | -1.47 | 5 | +0.10 | 0 / 0 / 1 |

No violating path ends at the SRAM any more. The worst paths (both runs) start at a 17-bit ring register
(`__st_135`) and end in a 32-bit register (`__st_105`), about 30 cells deep, and **carry two hold-fix delay cells
(`dlygate4sd3`, about 0.63 ns each)**: the netlist has 4860 of them. The hold repair margins (0.15 ns placement,
0.12 ns after global routing) put delay on the start of nets whose other branches are setup-critical. Next runs:
smaller hold margins (G: 0.05 / 0.05, H: 0.10 / 0.08, both at density 50 %).

At the slow corner the chip already runs at 1 / 20.44 ns = 48.9 MHz, above the 40 MHz the 10BASE-T lane needs.

**Flow settings (runs G-J, all sramreg RTL).**

| run | density | hold margins (pl / grt) | clock | WNS | TNS | violating | hold WNS | wirelength (um) | hold cells |
|---|---|---|---|---|---|---|---|---|---|
| E | 55 % | 0.15 / 0.12 | 20 ns | -0.63 | -6.67 | 17 | +0.12 | 1,772,499 | 4860 |
| F | 50 % | 0.15 / 0.12 | 20 ns | -0.44 | -1.47 | 5 | +0.10 | 1,798,259 | |
| G | 50 % | 0.05 / 0.05 | 20 ns | -1.08 | -23.1 | 35 | +0.001 | | 2856 |
| H | 50 % | 0.10 / 0.08 | 20 ns | -1.24 | -12.0 | 36 | +0.07 | | 3592 |
| I | 60 % | 0.15 / 0.12 | 20 ns | -0.92 | -7.67 | 22 | +0.14 | 1,674,701 | 4921 |
| **J** | 50 % | 0.15 / 0.12 | **22 ns** | **+1.56** | 0 | 0 | +0.10 | 1,798,259 | |

- Smaller hold margins remove hold cells (and take them off the worst path) but setup gets worse, and G leaves no
  hold margin. Placement noise between runs is about +-0.5 ns.
- Higher placement density shortens the wiring (-6 % from 50 to 60 %) but slack falls: the worst paths are about
  110 cells deep, dominated by cell delay, and dense placement leaves the resizer less room.
- The remaining limiter is the head state machine's execute step (pc / delay counter -> next state, one clock).
  Each SM steps once every 4 clocks, so splitting the step over two barrel slots would recover 50 MHz; that is an
  architecture change. The shipped setting is J: 22 ns, density 50 %; DRC 0, LVS clean, hold met, 1 antenna
  warning.
