# All property files of formal/props: model = golden model (conformance), then the properties, with Lean certificates.
#
#   julia --project=<JuliaXLS> formal/props/run_all.jl [fifo sm_exec host_spi host_pending sram_port bist]
#   PW_LEAN=0        engine verdicts only (about two minutes)
#   PW_QMAP_SWEEP=1  host_pending: all 256 QMAP values
const BLOCKS = ["fifo", "sm_exec", "host_spi", "host_pending", "sram_port", "bist"]
for b in BLOCKS
    include(joinpath(@__DIR__, b * ".jl"))
end

function main(names)
    fns = Dict("fifo" => props_fifo, "sm_exec" => props_sm_exec, "host_spi" => props_host_spi,
               "host_pending" => props_host_pending, "sram_port" => props_sram_port, "bist" => props_bist)
    res = Pair{String,Bool}[]
    for b in BLOCKS
        (isempty(names) || b in names) || continue
        println("\n######## ", b, " ########")
        t0 = time()
        ok = fns[b]()
        push!(res, b => ok)
        println("  ", b, ": ", ok ? "as expected" : "NOT as expected", " (", round(Int, time() - t0), " s)")
    end
    println("\nSummary: ", join(("$(b) $(ok ? "ok" : "FAIL")" for (b, ok) in res), ", "))
    all(last, res)
end

if abspath(PROGRAM_FILE) == @__FILE__
    exit(main(ARGS) ? 0 : 1)
end
