# ProtoWeave SKY130: post-route gate-level simulation against the RTL and the golden model

The SKY130 test chip (JuliaXLS + Physical flow, `../run_sky130.jl`) is signed off by simulating the routed netlist
with SPEF-derived delays against the RTL, on the golden-model test traces. Generic tools and the explanation of each
step: `tools/postroute_sim/` of the JuliaXLS repository (README there; not public at the time of writing).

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

Results on out60_v2 (60 % utilisation, 25 ns clock), SDF-timed in CVC, all 55 traces run to the end (8.83 M clocks):

| traces | netlist vs RTL | RTL vs golden model |
|---|---|---|
| 52 of 55 | 0 mismatches | 0 mismatches |
| t52, t54 (memory BIST with injected stuck-at faults; repair around a bad quarter) | 0 mismatches | differ from clock 44273: the golden model injects SRAM faults (`sim.sa0` / `sim.sa1`) that a pin-level bench with a fault-free SRAM model cannot reproduce |
| t50 (USB low-speed, learned engine) | 0 mismatches | X from clock 498330 (see below) |

No setup or hold timing-check violations in any trace.

**t50.** `project_sky130.v` keeps the last SRAM read word in `hold`, a register without reset (it imitates the IHP
macro, whose output holds the last read). From reset to the first SRAM read, `hold` is X in simulation, and from
clock 336208 that X reaches the SRAM control logic and later `uio_oe`. With `hold` set at time 0 to 0x00000000,
0xffffffff or 0xa5a5a5a5 (`initial r.hold = ...` in the bench), the RTL matches the golden model on all 890265 clocks
of t50 in every case: the value is never used, the X is simulation pessimism. The netlist matches the RTL either way.

The bench streams the trace one line per clock (`$fscanf`); an earlier version loaded it with `$readmemh` into a
2 M-entry array, which went X past several hundred thousand clocks in CVC on the long traces (t32, t46, t50).
