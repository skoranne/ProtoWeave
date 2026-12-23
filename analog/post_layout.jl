# Post-layout simulation of the radio's transmit chain: the ring oscillator and every gate between it and the two
# carrier outputs, taken from the routed netlist as the PDK's transistors, with the extracted resistance and
# capacitance of each net from the SPEF.
#
#   julia analog/post_layout.jl gen <dir> <routed netlist .nl.v> <.spef> <sg13cmos5l_stdcell.spice>
#   analog/run_link.sh <dir>
#   julia analog/post_layout.jl collect <dir>              # table, and <dir>/timing.tsv for link_cosim.jl gen
#
# The key is one burst of 1 us, which shows the carrier starting and stopping and gives its period and the delay of
# each edge. link_cosim.jl then sends the whole message with these edges through the transistor-level pads and loops
# (simulating the ring for 0.7 ms is out of reach). Coupling capacitance goes to ground; the inputs of cells outside
# the chain load their net with CPIN each, the outputs with COUT. The register values that select pads uio0 and uio1
# are constant sources (SIDE). A run without the SPEF (pre_*) is the same circuit before layout.
include(joinpath(@__DIR__, "pad_spice.jl"))
const CPIN = 2.5e-15
const COUT = 50e-15                    # F: the wire to the Tiny Tapeout multiplexer, a guess
const KEYNET = "_07409_"                    # the key as it reaches the gates of the carrier (this netlist's name)
const PORTS = ["uio_out[0]", "uio_out[1]"]
# nets of registers and decoders: P = uio0, N = uio1, both enabled, no other driver of the two pads
const SIDE = Dict("core.__st_13" => 1, "core.__st_28" => 1, "core.__st_23[0]" => 1, "core.__st_23[1]" => 0, "_10499_" => 1,
                  "_10497_" => 1, "_10501_" => 1, "_10507_" => 1, "_10546_" => 1, "core.__st_177[0]" => 0, "core.__st_177[1]" => 0,
                  "_10699_" => 0, "_10706_" => 1, "_11934_" => 1, "_11937_" => 1)
# TUNE: the setting nearest 13.56 MHz for each run
const RUNS = [("pre_tt", "tt", 1.20, 25.0, 76, false), ("post_tt", "tt", 1.20, 25.0, 69, true),
              ("post_ss", "ss", 1.08, 125.0, 33, true), ("post_ff", "ff", 1.32, -40.0, 113, true)]
const KEYON, KEYOFF = 400.0, 1400.0                                         # ns
clean(s) = replace(strip(s), "\\" => "")
isout(p) = p in ("X", "Y", "Q", "GCLK", "L_HI", "L_LO")
node(s) = "n_" * replace(s, r"[^\w]" => "_")

function read_netlist(path)
    inst = Dict{String,Tuple{String,Dict{String,String}}}()
    for m in eachmatch(r"(sg13cmos5l_\w+)\s+(\\\S+\s|\w+)\s*\((.*?)\);"s, read(path, String))
        inst[clean(m[2])] = (m[1], Dict(String(q[1]) => clean(q[2]) for q in eachmatch(r"\.(\w+)\s*\(([^)]*)\)", m[3])))
    end
    return inst
end
function chain(inst)
    drv = Dict{String,String}(); ld = Dict{String,Vector{String}}()
    for (i, (_, p)) in inst, (a, n) in p; isout(a) ? (drv[n] = i) : push!(get!(ld, n, String[]), i); end
    seq(i) = occursin(r"dfr|lgcp", inst[i][1])
    function walk(start, next)
        seen = Set{String}(); st = copy(start)
        while !isempty(st)
            i = pop!(st); (i in seen || seq(i)) && continue
            push!(seen, i); append!(st, next(i))
        end
        return seen
    end
    fw = walk(["osc.obuf"], i -> [j for (a, n) in inst[i][2] if isout(a) for j in get(ld, n, String[])])
    bk = walk([drv[p] for p in PORTS], i -> [drv[n] for (a, n) in inst[i][2] if !isout(a) && haskey(drv, n)])
    return union(intersect(fw, bk), Set(i for i in keys(inst) if startswith(i, "osc.") && !startswith(i, "osc.iso")))
end
"RC of the nets in `want`: net => (caps [(node, F)], res [(a, b, ohm)]); nodes are 'instance:PIN', 'port' or 'net:k'."
function read_spef(path, want)
    names = Dict{String,String}(); out = Dict{String,Tuple{Vector{Tuple{String,Float64}},Vector{Tuple{String,String,Float64}}}}()
    full(x) = (p = split(x, ':'); b = get(names, p[1][2:end], p[1]); length(p) == 2 ? "$b:$(p[2])" : b)
    cur = ""; sec = ""; mine = Set{String}()
    # a coupling capacitor names one node of this net and one of its neighbour, in either order
    own(v) = (k = findfirst(x -> x in mine || startswith(x, cur * ":"), v); k === nothing ? error("$cur: capacitor on $v") : v[k])
    for l in eachline(path)
        if (m = match(r"^\*(\d+)\s+(\S+)$", l)) !== nothing; names[m[1]] = clean(m[2])
        elseif startswith(l, "*D_NET"); n = full(split(l)[2]); cur = n in want ? n : ""; empty!(mine); cur != "" && (out[cur] = ([], []))
        elseif startswith(l, "*END"); cur = ""
        elseif cur != "" && (m = match(r"^\*[IP]\s+(\S+)", l)) !== nothing; push!(mine, full(m[1]))
        elseif startswith(l, "*CONN") || startswith(l, "*CAP") || startswith(l, "*RES"); sec = l
        elseif cur != "" && !isempty(l) && isdigit(l[1])
            t = split(l)
            sec == "*CAP" ? push!(out[cur][1], (own(length(t) == 4 ? [full(t[2]), full(t[3])] : [full(t[2])]), 1e-12 * parse(Float64, t[end]))) :
                            push!(out[cur][2], (full(t[2]), full(t[3]), parse(Float64, t[4])))
        end
    end
    return out
end
subckts(path) = Dict(split(l)[2] => split(l)[3:end] for l in eachline(path) if startswith(lowercase(l), ".subckt"))

function gen_post(dir, nl, spef, cells)
    mkpath(dir); inst = read_netlist(nl); set = chain(inst); sub = subckts(cells)
    drives = Dict(n => i for i in set for (a, n) in inst[i][2] if isout(a))
    rc = read_spef(spef, keys(drives))
    loads = Dict{String,Int}(); for (i, (_, p)) in inst, (a, n) in p; (!(i in set) && !isout(a) && haskey(drives, n)) && (loads[n] = get(loads, n, 0) + 1); end
    @printf("%d cells (%d of the ring), %d extracted nets, %.0f fF, %d resistors\n", length(set), count(startswith("osc."), set), length(rc),
            1e15 * sum(c for (cs, _) in values(rc) for (_, c) in cs), sum(length(r) for (_, r) in values(rc)))
    for (nm, corner, vdd, temp, tune, post) in RUNS
        io = IOBuffer()
        println(io, "* $nm: ring and carrier gates ", post ? "with the extracted RC" : "without wires", ", TUNE $tune, $corner, $vdd V, $temp C")
        print(io, replace(replace(header(corner, temp), r".include .*\n" => "", r".lib corner(MOShv|RES|DIO).*\n" => ""), "vdd vdd 0 $VDD" => "vdd vdd 0 $vdd"), ".include sg13cmos5l_stdcell.spice\nven oen 0 pulse(0 $vdd 2n 100p 100p 1 2)\nvkey key 0 pulse(0 $vdd $(KEYON)n 100p 100p $(KEYOFF - KEYON)n 9)\n")
        for (n, v) in SIDE; println(io, "vs_$(node(n)) $(node(n)) 0 ", v * vdd); end
        tn(n) = (m = match(r"^osc\.tune\[(\d)\]$|ro_tune\[(\d)\]", n); m === nothing ? nothing : parse(Int, something(m[1], m[2])))
        used = Set{String}()
        for i in sort(collect(set))
            c, p = inst[i]
            pinnode(a) = begin
                n = p[a]
                haskey(drives, n) && return post && haskey(rc, n) ? node("$i:$a") : node(n)
                n == KEYNET && return "key"
                haskey(SIDE, n) && return node(n)
                i == "osc.gate" && a == "A" && return "oen"
                (m = match(r"^osc\.seg\[(\d)\]\.m$", i)) !== nothing && a == "S" && return (tune >> parse(Int, m[1])) & 1 == 1 ? "vdd" : "0"
                error("$i.$a: net $n has no source")
            end
            println(io, "x", node(i), " ", join([lowercase(q) == "vdd" ? "vdd" : lowercase(q) in ("vss", "sub", "gnd") ? "0" : pinnode(q) for q in sub[c]], " "), " ", c)
        end
        if post
            k = 0
            for (n, (cs, rs)) in rc
                for (a, c) in cs; c > 0 && println(io, "cw$(k += 1) $(node(a)) 0 $c"); end
                for (a, b, r) in rs; println(io, "rw$(k += 1) $(node(a)) $(node(b)) $(max(r, 0.01))"); end
                haskey(loads, n) && println(io, "cw$(k += 1) $(node(drives[n] * ":" * only(a for (a, m) in inst[drives[n]][2] if m == n))) 0 $(loads[n] * CPIN)")
            end
        end
        obuf = post ? node("osc.obuf:X") : node(inst["osc.obuf"][2]["X"])
        print(io, """
        rpo p_out $(node(PORTS[1])) 1
        rno n_out $(node(PORTS[2])) 1
        cpo p_out 0 $COUT
        cno n_out 0 $COUT
        ero ro 0 $obuf 0 1
        .option method=gear maxord=2 reltol=1e-3 abstol=1e-10 vntol=1e-5 itl4=100 klu
        .save v(key) v(ro) v(p_out) v(n_out)
        .tran 1e-10 1.6e-6 0 1e-10
        .end
        """)
        write(joinpath(dir, nm * ".spice"), String(take!(io)))
    end
end

function collect_post(dir, readraw)
    println("| run | transistors | TUNE | carrier | period spread | high time / period, P / N | ring to output, P rise / P fall / N rise / N fall | first edge after key on | last edge after key off | shortest pulse |\n|---|---|---:|---:|---:|---:|---:|---:|---:|---:|")
    tsv = open(joinpath(dir, "timing.tsv"), "w")
    for (nm, corner, vdd, temp, tune, post) in RUNS
        f = joinpath(dir, nm * ".raw"); isfile(f) || continue
        n, d = readraw(f); col(x) = d[findfirst(==(x), n), :]; t = 1e9 .* col("time"); h = vdd / 2
        t[end] > 1599 || error("$nm stopped at $(t[end]) ns"); maximum(diff(t)) < 0.11 || error("$nm: time step $(maximum(diff(t))) ns")
        cross(v, up) = [t[i-1] + (h - v[i-1]) / (v[i] - v[i-1]) * (t[i] - t[i-1]) for i in 2:length(t) if up ? v[i-1] < h <= v[i] : v[i-1] >= h > v[i]]
        ro, p, q = col("v(ro)"), col("v(p_out)"), col("v(n_out)")
        ru, rd = cross(ro, true), cross(ro, false); pu, pd, nu, nd = cross(p, true), cross(p, false), cross(q, true), cross(q, false)
        w(x) = [y for y in x if KEYON + 100 < y < KEYOFF - 100]; per = diff(w(ru)); T = sum(per) / length(per)
        after(a, b) = (v = [minimum(y - x for y in b if y > x) for x in w(a)]; sum(v) / length(v))
        dl = (after(ru, pu), after(rd, pd), after(rd, nu), after(ru, nd)); duty = after(ru, rd) / T
        ev = sort(vcat(pu, pd, nu, nd))
        pulses = vcat([minimum((y - x for y in pd if y > x); init=1e9) for x in pu], [minimum((y - x for y in nd if y > x); init=1e9) for x in nu])
        @printf("| %s | %s, %.2f V, %g C | %d | %.3f MHz | %.3f ns | %.1f / %.1f %% | %.2f / %.2f / %.2f / %.2f ns | %.1f ns | %.1f ns | %.1f ns |\n", nm, corner, vdd, temp, tune, 1e3 / T,
                maximum(per) - minimum(per), 100after(pu, pd) / T, 100after(nu, nd) / T, dl..., ev[1] - KEYON, ev[end] - KEYOFF, minimum(pulses))
        println(tsv, join((nm, corner, vdd, temp, tune, T, duty, dl...), '\t'))
    end
    close(tsv)
end
if abspath(PROGRAM_FILE) == @__FILE__
    if ARGS[1] == "gen"; IOFILE[] = IOCAP; gen_post(ARGS[2:5]...)
    else
        src = read(joinpath(@__DIR__, "link_cosim.jl"), String)              # readraw is defined there
        a = first(findfirst("\"ngspice binary raw file", src)); b = first(findfirst("column(names, d, n)", src))
        include_string(Main, src[a:b-1]); Base.invokelatest(collect_post, ARGS[2], Base.invokelatest(getglobal, Main, :readraw))
    end
end
