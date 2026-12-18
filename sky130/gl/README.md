# ProtoWeave SKY130: post-route gate-level simulation against the RTL and the golden model

The SKY130 test chip (JuliaXLS + Physical flow, `../run_sky130.jl`) is signed off by simulating the routed netlist
with SPEF-derived delays against the RTL, on the golden-model test traces. Generic tools and the explanation of each
step: `bsc_julia/tools/postroute_sim/` (README there).

1. `julia --project=<JuliaXLS> dump_traces.jl vec2`: the 55 golden-model traces of `jx/test_protocols.jl` as
   per-clock vectors (`ui uio | uo uio_out uio_oe | ein`, hex).
2. `fix_portnets.py` (runs before router-u60 8ecb7e1 only), then `post_route.tcl` in OpenROAD: netlist, SPEF STA, SDF;
   `sdf_prep.py <sdf> gate60t.sdf --drop-celltype jx_sram_1024x32`.
3. `sed 's/^module tt_um_jxls_protoweave/module rtl_top/' ../project_sky130.v > rtl_top.v`
4. CVC (x86-64 box):
   `cvc64 +define+SDF tb_gl.v rtl_top.v ../../src/pw_core.v sram_sim.v gate60.v simlib/stubs.v simlib/primitives_cvc.v -v simlib/hd_timing_sim.v`
   then `run_sdf.sh` (all traces, 32 in parallel). Without `+define+SDF` (and with `-DFUNCTIONAL` in Icarus) the same
   bench checks the netlist at zero delay.

`tb_gl.v` compares, every clock, the netlist's outputs with the RTL's and the RTL's with the golden model's.
`sram_sim.v` is the macro model with zeroed contents and the liberty clk -> dout delay (0.96 ns).

Results on out60_v2 (60 % utilisation, 25 ns): zero delay, first 30 k clocks of all 55 traces: netlist = RTL on every
clock. SDF-timed (CVC): t44 and t37 complete, 0 mismatches against the RTL and the golden model, no timing-check
violations; the full sweep runs with `run_sdf.sh`.
