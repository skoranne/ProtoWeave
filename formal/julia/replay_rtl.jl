# Replay the Lean-conformance and property runs of formal/julia/lean_conformance.jl on the JuliaXLS-generated RTL:
# every clock of every recorded golden-model run (inputs incl. SRAM read data) is applied to src/pw_core.v and every
# output is compared (MealyXLS vector test benches, Icarus Verilog), as jx/trace_equiv.jl does for the protocol tests.
#   julia --project=<JuliaXLS> formal/julia/replay_rtl.jl formal/lean_traces.txt <outdir> [cases per protocol]
#   cd <outdir> && bash run.sh
using JuliaXLS
const MX = JuliaXLS.MealyXLS
ENV["PW_RECORD"] = "1"
include(joinpath(@__DIR__, "lean_conformance.jl"))

path = ARGS[1]
outdir = abspath(ARGS[2]); mkpath(outdir)
lim = length(ARGS) > 2 ? parse(Int, ARGS[3]) : 8
nu, ns, ni, bad = conformance(path; limit=lim)
println("conformance (recorded): uart $nu  spi $ns  i2c $ni  mismatches $(length(bad))")
res = properties()
println("properties (recorded): ", res)
cp(joinpath(ROOT, "src", "pw_core.v"), joinpath(outdir, "pw_core.v"); force=true)
ins = ["ui" => 8, "uio" => 8, "m" => 32, "ein" => 16]
outs = ["uo" => 8, "uio_out" => 8, "uio_oe" => 8, "mwe" => 1, "maddr" => 16, "mdin" => 32, "men" => 1]
names = String[]; total = 0
for (k, tr) in enumerate(ALL_TRACES)
    isempty(tr) && continue
    stim = [Dict(:ui => i.ui, :uio => i.uio, :m => i.m, :ein => i.ein) for (i, _) in tr]
    expd = [Dict(:uo => o.uo, :uio_out => o.uio_out, :uio_oe => o.uio_oe, :mwe => UInt8(o.mwe), :maddr => o.maddr,
                 :mdin => o.mdin, :men => UInt8(o.men)) for (_, o) in tr]
    nm = "tb_lean$(k)"
    MX.write_vector_testbench(outdir, "pw_core", ins, outs, stim, expd; tb_name=nm)
    push!(names, nm); global total += length(tr)
end
println("traces: ", length(names), "  cycles: ", total, "  (dropped as too long: ", DROPPED[], ")")
script = join(["iverilog -g2012 -o $(n).vvp $(n).v pw_core.v && vvp -n $(n).vvp | grep -E 'TB_RESULT|MISMATCH' | sed 's/^/$(n) /'" for n in names], "\n")
write(joinpath(outdir, "run.sh"), "#!/bin/bash\ncd \"\$(dirname \"\$0\")\"\n" * script * "\n")
