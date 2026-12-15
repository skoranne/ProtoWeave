# JuliaXLS: compile lpe_step (lpe.jl) to Verilog, as jx/build_rtl.jl does for the core.
#   julia --project=<JuliaXLS> jx/learn/build_lpe.jl [outdir]      (writes <outdir>/lpe_core.v; default jx/learn/rtl)
using JuliaXLS
const JC = JuliaXLS.JuliaCompiler
include(joinpath(@__DIR__, "lpe.jl"))
out = length(ARGS) > 0 ? ARGS[1] : joinpath(@__DIR__, "rtl")
t = @elapsed cd = JC.clocked(lpe_step, Lpe, LpeIn; reset=lpe_reset(), name="lpe_core")
println("clocked: $(round(t, digits=1)) s")
t = @elapsed r = JC.build_verilog(cd, out)
println("build_verilog: ok=$(r[1]) $(round(t, digits=1)) s -> ", r[2])
r[1] || (println(r[3]); exit(1))
