# Dump the golden-model traces as pin-level vectors for the SKY130 post-route gate-level simulation:
# one line per clock: ui uio uo uio_out uio_oe ein (hex), from jx/test_protocols.jl (PW_RECORD).
ENV["PW_RECORD"] = "1"
include(joinpath(@__DIR__, "..", "..", "jx", "test_protocols.jl"))
out = length(ARGS) > 0 ? ARGS[1] : joinpath(@__DIR__, "vec"); mkpath(out)
n = 0
for (k, tr) in enumerate(ALL_TRACES)
    isempty(tr) && continue
    open(joinpath(out, "t$(k).hex"), "w") do io
        for (i, o) in tr
            println(io, string(i.ui, base=16, pad=2), string(i.uio, base=16, pad=2), string(o.uo, base=16, pad=2),
                    string(o.uio_out, base=16, pad=2), string(o.uio_oe, base=16, pad=2), string(i.ein, base=16, pad=4))
        end
    end
    println("t$(k) ", length(tr)); global n += 1
end
println("TRACES ", n)
