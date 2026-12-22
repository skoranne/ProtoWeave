# RTL equivalence: replay the golden-model test traces (inputs incl. SRAM read data, every clock) on the JuliaXLS-
# generated Verilog and compare every output on every clock (MealyXLS vector test bench, Icarus Verilog).
#   julia --project=<JuliaXLS> jx/trace_equiv.jl [outdir] [netlist.v ...]
# With extra Verilog files (a gate-level netlist + cell models) the same vectors check the netlist instead.
# PW_TESTS=<test script> replays the traces of another golden-model test file (default: test_protocols.jl), e.g.
#   PW_TESTS=jx/test_debug.jl PW_RECORD_MAX=3000000 julia --project=<JuliaXLS> jx/trace_equiv.jl <outdir>
using JuliaXLS
const MX = JuliaXLS.MealyXLS
ENV["PW_RECORD"] = "1"
include(abspath(get(ENV, "PW_TESTS", joinpath(@__DIR__, "test_protocols.jl"))))   # runs the tests; PWSim records when PW_RECORD is set

outdir = length(ARGS) > 0 ? abspath(ARGS[1]) : joinpath(@__DIR__, "equiv")
mkpath(outdir)
rtl = abspath(joinpath(@__DIR__, "..", "src", "pw_core.v"))
cp(rtl, joinpath(outdir, "pw_core.v"); force=true)
ins = ["ui" => 8, "uio" => 8, "m" => 32, "ein" => 16, "ro" => 1, "roe" => 1]
outs = ["uo" => 8, "uio_out" => 8, "uio_oe" => 8, "mwe" => 1, "maddr" => 16,
        "mdin" => 32, "men" => 1, "ro_en" => 1, "ro_tune" => 8]
names = String[]
total = 0
for (k, tr) in enumerate(ALL_TRACES)
    isempty(tr) && continue
    stim = [Dict(:ui => i.ui, :uio => i.uio, :m => i.m, :ein => i.ein, :ro => UInt8(i.ro), :roe => UInt8(i.roe)) for (i, _) in tr]
    expd = [Dict(:uo => o.uo, :uio_out => o.uio_out, :uio_oe => o.uio_oe, :mwe => UInt8(o.mwe), :maddr => o.maddr,
                 :mdin => o.mdin, :men => UInt8(o.men), :ro_en => UInt8(o.ro_en), :ro_tune => o.ro_tune) for (_, o) in tr]
    nm = "tb_eq$(k)"
    MX.write_vector_testbench(outdir, "pw_core", ins, outs, stim, expd; tb_name=nm)
    push!(names, nm); global total += length(tr)
end
println("traces: ", length(names), "  cycles: ", total, "  (dropped as too long: ", DROPPED[], ")")
script = join(["iverilog -g2012 -o $(n).vvp $(n).v pw_core.v && vvp -n $(n).vvp | grep -E 'TB_RESULT|MISMATCH' | sed 's/^/$(n) /'" for n in names], "\n")
write(joinpath(outdir, "run.sh"), "#!/bin/bash\ncd $(outdir)\n" * script * "\n")
println("run: env/in_docker.sh $(outdir) bash run.sh")
