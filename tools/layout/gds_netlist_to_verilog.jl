# Verilog netlist of a hardened layout, from the dump of gds_netlist_dump.py (cells and nets found in the GDS).
#   julia gds_netlist_to_verilog.jl <dump.txt> <out.v> <top> <cell models .v ...>
# Pin names come from the labels in each cell's layout, pin directions from the cell models. Checked on the way:
# every pin found in the layout is a port of the model; every input of every cell is connected; no net has two
# drivers; no net with loads is without a driver. The result is simulated in place of the place-and-route netlist.
dump, out, top = ARGS[1], ARGS[2], ARGS[3]
models = ARGS[4:end]

# ports of the cell models: name => (direction, width)
ports = Dict{String,Dict{String,Tuple{Symbol,Int}}}()
for f in models
    src = replace(read(f, String), r"//[^\n]*" => "")
    src = replace(src, r"`ifdef USE_POWER_PINS.*?`endif"s => "")
    for m in eachmatch(r"\bmodule\s+(\w+)\s*(?:#\s*\(.*?\)\s*)?\((.*?)\)\s*;(.*?)\bendmodule"s, src)
        d = Dict{String,Tuple{Symbol,Int}}()
        for q in eachmatch(r"\b(input|output|inout)\b\s*(?:wire|reg)?\s*(?:\[\s*(\d+)\s*:\s*(\d+)\s*\])?\s*([^;]*?)\s*;", m[3])
            w = q[2] === nothing ? 0 : abs(parse(Int, q[2]) - parse(Int, q[3])) + 1
            for nm in split(q[4], ',')
                nm = strip(nm); isempty(nm) || (d[nm] = (Symbol(q[1]), w))
            end
        end
        ports[m[1]] = d
    end
end

SUPPLY = Set(["VDD", "VSS", "VDD!", "VSS!", "VDDARRAY!", "VPWR", "VGND"])
vname(n) = startswith(n, '$') ? "n" * n[2:end] : n            # top-level label (a port bit) or extractor number
insts = Tuple{String,String,Vector{Pair{String,String}}}[]
labels = String[]
problems = String[]
skipped = Dict{String,Int}()
for ln in eachline(dump)
    t = split(ln)
    if t[1] == "P"
        append!(labels, split(t[2], ','))
    elseif t[1] == "I"
        cell = String(t[2])
        startswith(cell, "VIA_") && continue
        pins = Pair{String,String}[]
        for kv in t[4:end]
            k, v = split(kv, '='; limit = 2)
            for pn in split(k, ',')                                 # two labels on one net of the cell
                pn in SUPPLY && continue
                pn == "?" && (push!(problems, "$cell $(t[3]): a connected net of the cell has no pin label"); continue)
                push!(pins, String(pn) => String(v))
            end
        end
        if isempty(pins)
            skipped[cell] = get(skipped, cell, 0) + 1                 # fill, decap: supplies only
            continue
        end
        haskey(ports, cell) || (push!(problems, "$cell: no cell model"); continue)
        push!(insts, (cell, String(t[3]), pins))
    end
end

drivers = Dict{String,Int}(); loads = Dict{String,Int}()
io = IOBuffer()
ninst = Dict{String,Int}()
for (k, (cell, at, pins)) in enumerate(insts)
    P = ports[cell]
    conn = Dict{String,Dict{Int,String}}()                           # port => bit => net (bit -1: scalar)
    for (pn, net) in pins
        m = match(r"^(.*)<(\d+)>$", pn)
        base, bit = m === nothing ? (pn, -1) : (String(m[1]), parse(Int, m[2]))
        if !haskey(P, base)
            push!(problems, "$cell $at: layout pin $pn is not a port of the model"); continue
        end
        get!(conn, base, Dict{Int,String}())[bit] = vname(net)
        dir = P[base][1]
        d = dir == :output ? drivers : loads
        d[vname(net)] = get(d, vname(net), 0) + 1
    end
    args = String[]
    for (pn, (dir, w)) in sort(collect(P); by = first)
        c = get(conn, pn, Dict{Int,String}())
        if w == 0
            if haskey(c, -1)
                push!(args, ".$pn($(c[-1]))")
            else
                dir == :input && push!(problems, "$cell $at: input $pn is not connected")
                push!(args, ".$pn()")
            end
        else
            bits = String[]
            for b in w-1:-1:0
                if haskey(c, b)
                    push!(bits, c[b])
                else
                    dir == :input && push!(problems, "$cell $at: input $pn[$b] is not connected")
                    push!(bits, dir == :input ? "1'bz" : "open_$(k)_$(pn)_$b")
                end
            end
            push!(args, ".$pn({" * join(bits, ", ") * "})")
        end
    end
    ninst[cell] = get(ninst, cell, 0) + 1
    println(io, "  ", cell, " g", k, " (", join(args, ", "), ");")
end

# top-level ports from the labels
bus = Dict{String,Int}(); scal = String[]
for l in labels
    l in SUPPLY && continue
    m = match(r"^(\w+)\[(\d+)\]$", l)
    m === nothing ? push!(scal, l) : (bus[m[1]] = max(get(bus, m[1], 0), parse(Int, m[2]) + 1))
end
isport(n) = n in scal || (match(r"^(\w+)\[\d+\]$", n) !== nothing)
topin(n) = n in ("clk", "rst_n", "ena") || startswith(n, "ui_in[") || startswith(n, "uio_in[")
allnets = union(keys(drivers), keys(loads))
for n in allnets
    nd = get(drivers, n, 0) + (topin(n) ? 1 : 0)
    nd > 1 && push!(problems, "net $n has $nd drivers")
    nd == 0 && get(loads, n, 0) > 0 && push!(problems, "net $n has $(loads[n]) load(s) and no driver")
end
for l in labels
    (l in SUPPLY || topin(l)) && continue
    get(drivers, l, 0) == 0 && push!(problems, "output $l is not driven")
end

open(out, "w") do f
    println(f, "// Netlist extracted from the GDS by gds_netlist_dump.py / gds_netlist_to_verilog.jl: ", length(insts), " cells")
    decl = String[]
    for (b, w) in sort(collect(bus); by = first)
        push!(decl, (startswith(b, "ui_in") || startswith(b, "uio_in") ? "input" : "output") * " wire [$(w-1):0] $b")
    end
    for s in sort(scal); push!(decl, "input wire $s"); end
    println(f, "module ", top, " (", join(decl, ", "), ");")
    for n in sort(collect(allnets)); isport(n) || println(f, "  wire ", n, ";"); end
    for m in eachmatch(r"open_\w+", String(copy(io.data[1:io.size]))); println(f, "  wire ", m.match, ";"); end
    write(f, take!(io))
    println(f, "endmodule")
end
println("cells written: ", length(insts), " (", length(ninst), " types); supply-only cells left out: ", sum(values(skipped); init = 0), " ", sort(collect(skipped); by = first))
println("nets: ", length(allnets), "; top-level ports: ", sort(collect(bus); by = first), " ", sort(scal))
println("flip-flops: ", get(ninst, "sg13cmos5l_dfrbpq_1", 0), "; clock gates: ", get(ninst, "sg13cmos5l_lgcp_1", 0), "; SRAM macros: ", sum(v for (k, v) in ninst if startswith(k, "RM_"); init = 0))
println("problems: ", length(problems))
foreach(p -> println("  ", p), first(problems, 30))
exit(isempty(problems) ? 0 : 1)
