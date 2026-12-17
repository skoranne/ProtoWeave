# Internal area check with JuliaXLS's own synthesis (native elaboration + ABC + LSyn, every partition CEC-proved).
# CI and the LibreLane flow use Yosys; this is for comparing RTL variants with a stronger synthesis engine.
#   julia -t auto --project=<JuliaXLS> tools/lsyn_area.jl <liberty.lib> <out_dir> <pw_core.v> [more pw_core.v ...]
# Prints one row per netlist: cells, flops, cell area (µm², from the Liberty), CEC status, runtime.
using JuliaXLS
const LEC = JuliaXLS.LEC

function lib_areas(lib::AbstractString)
    a = Dict{String,Float64}(); cur = ""
    for l in eachline(lib)
        m = match(r"^\s*cell\s*\(\s*\"?([\w$]+)\"?\s*\)", l)
        m === nothing || (cur = m[1]; continue)
        m = match(r"^\s*area\s*:\s*([0-9.eE+-]+)", l)
        (m === nothing || isempty(cur) || haskey(a, cur)) || (a[cur] = parse(Float64, m[1]))
    end
    a
end

function netlist_area(v::AbstractString, areas::Dict{String,Float64})
    tot = 0.0; n = 0; unknown = Set{String}()
    for l in eachline(v)
        m = match(r"^\s*([A-Za-z_]\w*)\s+(\\\S+|[A-Za-z_][\w$\[\].]*)\s*\(", l)
        m === nothing && continue
        c = m[1]
        c in ("module", "input", "output", "wire", "assign", "reg") && continue
        haskey(areas, c) ? (tot += areas[c]; n += 1) : push!(unknown, c)
    end
    tot, n, unknown
end

function main(args)
    lib = abspath(args[1]); out = abspath(args[2]); mkpath(out)
    areas = lib_areas(lib)
    println("| RTL | cells | flops | area (µm²) | CEC | runtime |\n|---|---|---|---|---|---|")
    for rtl in args[3:end]
        tag = splitext(basename(rtl))[1]
        nv = joinpath(out, tag * "_lsyn.v")
        r = LEC.native_synthesize_rtl([abspath(rtl)], "pw_core", [lib], nv; clock_period_ns = 22.0, lsyn = true,
                                      verbose = false)
        a, n, unk = netlist_area(nv, areas)
        isempty(unk) || println(stderr, "unknown cells in $tag: ", join(collect(unk)[1:min(end, 5)], ", "))
        println("| ", tag, " | ", r.cells, " | ", r.seq_cells, " | ", round(a; digits = 1), " | ", r.cec_status, " | ",
                round(r.runtime_s; digits = 0), " s |")
        flush(stdout)
    end
end

main(ARGS)
