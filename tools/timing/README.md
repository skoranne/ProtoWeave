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
| dup | +4.11 | -6.85 | +0.08 | see below |

- The mean wire load is far too optimistic; the q90 table with resizer repair lands within 0.1-0.7 ns of the routed
  result for both reference designs. Calibrated on `base`, it predicted `lane`'s failure before the run.
- Removing the synthesis buffers and rebuilding the trees before placement (`rebuffer` mode) predicts worse results
  (`dup`: -3.88 ns with repair). That mode cannot see placement, so it is the pessimistic bound for the flow setting
  `DESIGN_REPAIR_REMOVE_BUFFERS`; the A/B hardening runs below settle it.

**Pareto of the violations.** Post-route `lane`: all 15 (run 1) and 18 (run 2) violating paths start at bit 0 of the
instruction register (`ir`, the registered SRAM output). Its synthesis buffering is a chain: a `buf_1` driving nine
loads and the next buffer, about 20 levels deep, 16 ns of the 20 ns period. One register, 100 % of the TNS. The
pre-layout Pareto (`lane`, q90) ranks the host / SRAM write-enable logic first (83 % of TNS) and `ir` among the
rest: before repair, the long paths dominate; the resizer fixes those and leaves the fan-out chain.

The fix, in `jx/pw_core.jl`: a second copy of the instruction register, `irb`, stored inverted so synthesis cannot
merge it with `ir`; it feeds the operand field of IN, OUT, MOV and ALU (shift counts, source and destination
selects), which halves the load on each `ir` bit. Prediction `lane` -0.55 ns -> `dup` +0.08 ns.
