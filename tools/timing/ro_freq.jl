# Frequency range of the radio mode's ring oscillator from a post-layout SDF (LibreLane: runs/wokwi/final/sdf/<corner>/
# or <NN>-openroad-stapostpnr/<corner>/*.sdf): the cell and wire delays of instance `osc` (src/pw_ro.v) summed round
# the loop, for TUNE = 0 and TUNE = 255, and per TUNE step.
#   julia tools/timing/ro_freq.jl <file.sdf> [...]
# One period is every node of the loop rising once and falling once, so it is the sum over the loop of each cell's
# rise + fall delay and twice each wire delay. The typical value of each (min:typ:max) triple is used.

triple(s) = (v = split(strip(s, ['(', ')']), ':'); isempty(v[1]) ? 0.0 : parse(Float64, v[min(2, end)]))

function ro_delays(path)
    un(s) = replace(s, "\\" => "")
    scale = 1.0
    cell = Dict{String,Dict{String,Float64}}()          # instance => input pin => rise + fall delay (ns)
    wire = Dict{String,Float64}()                       # destination pin => rise + fall wire delay (ns)
    inst = ""
    for l in eachline(path)
        if (m = match(r"\(TIMESCALE\s+([0-9.]+)\s*(ns|ps)\)", l)) !== nothing
            scale = parse(Float64, m[1]) * (m[2] == "ps" ? 1e-3 : 1.0)
        elseif (m = match(r"\(INSTANCE\s*([^)\s]*)\)", l)) !== nothing
            inst = un(m[1])
        elseif startswith(inst, "osc.") && (m = match(r"\(IOPATH\s+(\S+)\s+\S+\s+(\([^)]*\))\s+(\([^)]*\))", l)) !== nothing
            get!(cell, inst, Dict{String,Float64}())[m[1]] = (triple(m[2]) + triple(m[3])) * scale
        elseif (m = match(r"\(INTERCONNECT\s+(\S+)\s+(\S+)\s+(\([^)]*\))(?:\s+(\([^)]*\)))?", l)) !== nothing
            dst = un(m[2]); startswith(dst, "osc.") || continue
            r = triple(m[3]); wire[dst] = (r + (m[4] === nothing ? r : triple(m[4]))) * scale
        end
    end
    return cell, wire
end

function ro_report(path)
    cell, wire = ro_delays(path)
    isempty(cell) && (println(path, ": no instance osc.* (not a radio-mode netlist?)"); return nothing)
    dly(inst, pin) = get(get(cell, inst, Dict{String,Float64}()), pin, NaN) + get(wire, inst * "." * pin, 0.0)       # SDF divider "."
    base = dly("osc.gate", "B") + sum(dly("osc.fix[$i].d", "A") for i in 0:23)
    seg = [sum(dly("osc.seg[$k].u[$i].d", "A") for i in 0:(1<<k)-1) for k in 0:7]
    thru = [dly("osc.seg[$k].m", "A0") for k in 0:7]; take = [dly("osc.seg[$k].m", "A1") for k in 0:7]
    # timing analysis cuts the loop at one arc, which is then not in the SDF: that multiplexer gets the others' median
    for v in (thru, take)
        ok = sort(filter(!isnan, v)); cut = findall(isnan, v)
        isempty(cut) || (v[cut] .= ok[(length(ok)+1)>>1]; println("  (", length(cut), " arc cut by the timer: median of the others used)"))
    end
    period(t) = base + sum(((t >> k) & 1 == 1) ? seg[k+1] + take[k+1] : thru[k+1] for k in 0:7)
    f(t) = 1e3 / period(t)
    println(basename(dirname(path)), "/", basename(path), ": ", length(cell), " cells of osc")
    println("  TUNE 0: ", round(f(0), digits=2), " MHz   TUNE 255: ", round(f(255), digits=2), " MHz   per unit of TUNE: ",
            round((period(255) - period(0)) / 255 / 2, digits=3), " ns of half period (fixed part ", round(period(0) / 2, digits=2), " ns)")
    for fc in (6.78, 13.56, 27.12)
        t = argmin(t -> abs(f(t) - fc), 0:255)
        println("  nearest to ", fc, " MHz: TUNE ", t, " -> ", round(f(t), digits=3), " MHz (", round(100 * (f(t) / fc - 1), digits=2), " %)")
    end
    return (f0=f(0), f255=f(255))
end

if abspath(PROGRAM_FILE) == @__FILE__
    isempty(ARGS) && error("usage: ro_freq.jl <file.sdf> [...]")
    foreach(ro_report, ARGS)
end
