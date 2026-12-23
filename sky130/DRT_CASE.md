# ProtoWeave on SKY130: a detailed-routing test case

ProtoWeave's core, built for SKY130 by the JuliaXLS + Physical flow, is a test case for detailed routing (DRT).
The core is the Tiny Tapeout tile's core, with the IHP SRAM replaced by a JuliaXLS SRAM compiler macro.

## The block

| | |
|---|---|
| Netlist | 28,926 cells (4,877 flops) + `jx_sram_1024x32` (337 x 239 µm), native synthesis + LSyn |
| Floorplan | die 750 x 751 µm, core 723 x 724 µm, 266 rows, utilisation 63.3 % at the floorplan (target 60 %) |
| After clock-tree synthesis and high-fanout buffering | +1,365 clock buffers, +6,607 high-fanout buffers (removed: 1,542 synthesis buffers); routed nets 35,586 |
| Clock | 25 ns, one clock (`clk`, 4,878 sinks) |
| Pin access | 124,955 pins, mean 15.7 access candidates, 40,237 single-track pins given a stacked li1 -> met2 access |

**Why it is hard.** Pin density, not wire length:
- 17,737 cells have pins that are hard to access;
- 8,822 cells have single-track pins.

The design itself is a barrel of four state machines with wide multiplexers and high-fanout decode nets, so the
wire demand is spread over the whole block.

## Run 1: analytic placer (`sky130/out/`, log `flow_run1_stopped.log`)

**Placement.** The congestion estimate after placement was:
- worst tile: 6.31 x capacity;
- tiles over capacity: 1,294 (63.9 %).

**Routing timeline:**

| Time | Event |
|---|---|
| 253 s | Pass 1: 33,020 of 35,586 routed |
| 1,835 s | Closure round 1: 1,117 failed (54 hard, 1,063 deferred) |
| 3,338 s | Closure round 2: 1,044 failed |
| 4,158 s | Closure round 3: 1,156 failed, so the router rolled back to round 2 (1,044) |
| 5,275 s | Fill-only: 57 placed |
| 5,898 s | Negotiation: 7 groups, all rolled back; 987 -> 987 failed; DRC 3 (2 same-net notches, 1 minimum area) |
| 10,428 s | Window rip-up and reroute: 75 of 988 nets tried, 4 kept (about 60 s per net) |

Run 1 was stopped at that point.

**Reading.** Almost all failures are deferred capacity conflicts. The no-path failures (pin, capacity) are only a
few dozen. Demand exceeds supply, so the work is at the placement / capacity level: rip-up and reroute keeps
trying but no order of nets fixes it.

## Run 2: electrostatic placer with routability (`sky130/out_eplace/`)

Same netlist, with these settings:
- `SKY_PLACER=eplace`;
- `SKY_ROUTABILITY=1`, so congestion and pin-escape feedback inflate cells;
- `SKY_PIN_PAD=4`, so cells with 4 or more pins get an extra site.

Placement compared with run 1:

| | Run 1 (analytic) | Run 2 (eplace + routability) |
|---|---|---|
| Wire length after detailed placement (µm) | 1,256,310 | 1,034,228 (−18 %) |
| Worst tile congestion (x capacity) | 6.31 | 3.19 |
| Tiles over capacity | 63.9 % | 58.2 % |
| Abutting pairs of hard-pin cells | 39 | 10 |
| Placement clean of design-rule errors | no | yes |

The worst congestion is halved but still about 3 x capacity, so a feasibility check per panel should still find
panels that cannot be routed. Routing is in progress; the results will be in `flow.log`.

## Proposals for the router

1. **Prove a panel infeasible before routing it.** In each panel (one row or column of routing tiles), the nets
   competing for tracks form an interval graph. Its maximum clique is the peak density, which is exact and found by
   a sweep. With pin-access and design-rule conflicts the graph is no longer an interval graph. Turán's bound,
   ω ≥ n² / (n² − 2m), still gives a cheap lower bound. A panel whose clique is larger than its track count cannot
   be routed in any order. Send it back to placement (spread or inflate cells there) instead of spending rip-up and
   reroute on it: run 1 spent about 3 hours on 75 such nets.
2. **ILP track assignment in feasible panels.** Variables are nets x tracks and access points. Constraints are the
   design-rule conflicts. The objective is vias plus detours. The ILP is small enough per panel to solve exactly,
   and it replaces greedy ordering plus negotiation there.
3. **Pin-access conflict cliques for detailed placement.** Access points of neighbouring cells conflict with each
   other. When the clique bound of these conflicts is larger than the available tracks, detailed placement flips or
   shifts the cell. The router does not get the case.
4. **High-fanout buffering budget.** The aggressive high-fanout setting added 6,607 buffers after the floorplan was
   sized, which raised the real utilisation. Either size the floorplan for them, or use `BLOCK_HFNS=normal`.

## Reproduce

Run from the ProtoWeave checkout, with JuliaXLS at `<JuliaXLS>`. The SRAM views are generated into `sky130/sram/`.

```
julia -t 8 --project=<JuliaXLS> sky130/run_sky130.jl 25 sky130/out
SKY_PLACER=eplace SKY_ROUTABILITY=1 SKY_PIN_PAD=4 julia -t 8 --project=<JuliaXLS> sky130/run_sky130.jl 25 sky130/out_eplace
```

`tt_um_jxls_protoweave_synth.v` in the output directory skips synthesis, which takes about 15 minutes.

## Resolution: size the core for every placed cell

The "60 %" runs above sized the core for the netlist cells only (`util_basis = :netlist`). The high-fanout and
clock-tree buffers, repair cells, taps, diodes and decaps added after that put the real density at 71-77 %.
`run_sky130.jl` now defaults to `SKY_UTIL_BASIS=final`, so the target holds for every cell placed before routing.

| Run | Machine, code | Real density after repair | Unrouted | DRC | LVS | WNS | Flow time |
|---|---|---|---|---|---|---|---|
| out50f, 50 % final | Linux aarch64 host, physsynth-routability 55e4f87 | 47.3 % | 0 | 0 | 0 / 0 | 0 | 329 s |
| out60f_base, 60 % final | Linux aarch64 host, 55e4f87 | 56.7 % | 0 | 0 | 0 / 0 | 0 | 528 s |
| out60, 60 % final | Mac, bsc_julia main 14376c6 | 56.7 % | 0 | 0 | 0 / 0 | 0 | 1,366 s |

Die at 60 %: 888 x 889 µm.

Open router issue: out60f_new, the same density with the placer change, ends with one min-area violation. Closure
re-routes that net for 8 rounds without fixing it; this is with the DRT session.
