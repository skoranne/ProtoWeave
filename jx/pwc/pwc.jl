# ProtoWeave protocol compiler, command line:
#   julia --project=<env with JSON> jx/pwc/pwc.jl SPEC (.json | .md | .csv) [-o OUTDIR]
#   julia ... jx/pwc/pwc.jl --list              # the protocols and their parameters
include(joinpath(@__DIR__, "ProtoWeaveCompiler.jl"))
using .PWC

function main(args)
    if isempty(args) || args[1] in ("-h", "--help")
        println("usage: pwc.jl SPEC [-o OUTDIR] | --list"); return 0
    end
    if args[1] == "--list"
        for p in protocols()
            println("== $p\n", PWC.DOCS[p], "\n")
        end
        return 0
    end
    spec = args[1]
    out = (i = findfirst(==("-o"), args)) === nothing ? splitext(spec)[1] * "_out" : args[i+1]
    img = compile_spec(load_spec(spec))
    write_outputs(img, out)
    for p in sort(img.programs; by=p -> p["sm"])
        println("SM$(p["sm"]): $(p["channel"])/$(p["role"]) ($(length(p["words"])) instructions)")
    end
    isempty(img.lane) || println("lane: ", img.channels[findfirst(c -> haskey(c["fifo"], "buffers"), img.channels)]["name"])
    foreach(w -> println("warning: ", w), img.warnings)
    println("wrote $out/image.json, report.md and the .pws files ($(length(img.writes)) register writes)")
    return 0
end
exit(main(ARGS))
