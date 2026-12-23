# Transistor-level simulation of the radio mode's ring oscillator (src/pw_ro.v) with ngspice and the IHP SG13CMOS5L
# models: the loop of one NAND gate, 24 + TUNE delay cells and 8 multiplexers, as instantiated, with the wire
# capacitance of each loop net taken from a routed layout's SPEF. It writes one netlist per (TUNE, corner, supply,
# temperature) point and a list of them; run_spice.sh runs them, and `collect` reads the measured periods.
#
#   julia analog/ro_spice.jl gen <dir> [layout.spef]      # netlists + points.tsv
#   julia analog/ro_spice.jl collect <dir>                # results table from the .log files
#
# gen also writes three stop benches (ro_stop_*): the enable is dropped at three phases of the carrier, and the time
# of the ring's last edge after that is measured (the core holds the enable low for 31 clocks before a restart).
#
# Not in the simulation: wire resistance (the SPEF's capacitance is lumped at each node), supply noise, mismatch.
using Printf

const CELL = "sg13cmos5l_"
const BASE = 24

"Wire capacitance (F) of the net each instance of `osc` drives, from a SPEF (name map, D_NET totals, driver in *CONN)."
function spef_caps(path)
    names = Dict{String,String}(); caps = Dict{String,Float64}(); unit = 1e-12
    net = ""; total = 0.0; inconn = false
    for l in eachline(path)
        if (m = match(r"^\*C_UNIT\s+([0-9.eE+-]+)\s+(\w+)", l)) !== nothing
            unit = parse(Float64, m[1]) * (uppercase(m[2]) == "FF" ? 1e-15 : 1e-12)
        elseif (m = match(r"^\*(\d+)\s+(\S+)$", l)) !== nothing
            names[m[1]] = replace(m[2], "\\" => "")
        elseif (m = match(r"^\*D_NET\s+\*?(\S+)\s+([0-9.eE+-]+)", l)) !== nothing
            net = m[1]; total = parse(Float64, m[2]) * unit; inconn = false
        elseif startswith(l, "*CONN")
            inconn = true
        elseif startswith(l, "*CAP") || startswith(l, "*RES") || startswith(l, "*END")
            inconn = false
        elseif inconn && (m = match(r"^\*I\s+\*?(\S+?):(\w+)\s+O", l)) !== nothing
            inst = get(names, m[1], m[1])
            startswith(inst, "osc.") && (caps[inst] = total)
        end
    end
    return caps
end

"SPICE netlist of the ring at `tune`; `caps`: instance => wire capacitance of its output net."
function ring_netlist(tune::Int, corner::String, vdd::Float64, temp::Float64, caps; tstop_ns::Float64, en_off_ns=nothing)
    io = IOBuffer()
    c(inst, node) = (v = get(caps, inst, 0.0); v > 0 && @printf(io, "c_%s %s 0 %.4gf\n", replace(node, r"\W" => "_"), node, v * 1e15))
    println(io, "* ProtoWeave ring oscillator, TUNE = $tune, corner $corner, $(vdd) V, $(temp) C")
    println(io, ".lib cornerMOSlv.lib mos_$corner\n.include sg13cmos5l_stdcell.spice\n.option temp=$temp\n.option reltol=1e-3")
    println(io, "vdd vdd 0 $vdd")
    println(io, en_off_ns === nothing ? "ven en 0 pulse(0 $vdd 1n 100p 100p 1 2)" : "ven en 0 pulse(0 $vdd 1n 100p 100p $(en_off_ns - 1.1)n 1)")
    for k in 0:7
        println(io, "vt$k t$k 0 ", (tune >> k) & 1 == 1 ? vdd : 0)
    end
    println(io, "xgate b0 en n8 vdd 0 $(CELL)nand2_1"); c("osc.gate", "b0")
    for i in 0:BASE-1
        o = i == BASE - 1 ? "n0" : "b$(i+1)"
        println(io, "xfix$i $o b$i vdd 0 $(CELL)dlygate4sd3_1"); c("osc.fix[$i].d", o)
    end
    for k in 0:7
        n = 1 << k
        for i in 0:n-1
            a = i == 0 ? "n$k" : "c$(k)_$i"
            println(io, "xu$(k)_$i c$(k)_$(i+1) $a vdd 0 $(CELL)dlygate4sd3_1"); c("osc.seg[$k].u[$i].d", "c$(k)_$(i+1)")
        end
        println(io, "xm$k n$(k+1) n$k c$(k)_$n t$k vdd 0 $(CELL)mux2_1"); c("osc.seg[$k].m", "n$(k+1)")
    end
    println(io, "xobuf ro n8 vdd 0 $(CELL)buf_4")
    @printf(io, "cro ro 0 %.4gf\n", (get(caps, "osc.obuf", 20e-15) + 20e-15) * 1e15)       # wire + about 20 fF of gate loads
    println(io, ".tran 20p $(tstop_ns)n")
    half = vdd / 2
    if en_off_ns !== nothing
        println(io, ".meas tran tlast when v(n8)=$half cross=last\n.meas tran tlastro when v(ro)=$half cross=last")
        println(io, ".meas tran vend find v(n8) at=$(tstop_ns - 1)n\n.meas tran vmid find v(n4) at=$(tstop_ns - 1)n\n.end")
        return String(take!(io))
    end
    println(io, ".meas tran tf2 when v(n8)=$half fall=2\n.meas tran tr3 when v(n8)=$half rise=3\n.meas tran tf3 when v(n8)=$half fall=3")
    println(io, ".meas tran period param='tf3-tf2'\n.meas tran tlow param='tr3-tf2'")     # tlow: one period and the low time (rise 3 follows fall 3)
    # supply current averaged over the second half of the run (several periods, not a whole number of them)
    println(io, ".meas tran idd avg i(vdd) from=$(tstop_ns / 2)n to=$(tstop_ns)n\n.end")
    return String(take!(io))
end

const CORNERS = [("tt", 1.20, 25.0), ("ff", 1.32, -40.0), ("ss", 1.08, 125.0)]
const TUNES = [0, 15, 28, 62, 100, 159, 242, 255]

function gen(dir, spef)
    mkpath(dir)
    caps = spef === nothing ? Dict{String,Float64}() : spef_caps(spef)
    isempty(caps) || @printf("SPEF: %d nets of osc, %.1f fF in all, largest %.1f fF\n", length(caps), sum(values(caps)) * 1e15, maximum(values(caps)) * 1e15)
    pts = Tuple{String,Int,String,Float64,Float64}[]
    for (cn, v, t) in CORNERS, tu in TUNES
        push!(pts, (@sprintf("ro_%s_t%03d", cn, tu), tu, cn, v, t))
    end
    for v in (1.14, 1.17, 1.23, 1.26)                    # supply sensitivity at the 13.56 MHz setting, typical
        push!(pts, (@sprintf("ro_vdd%03d_t062", round(Int, 100v)), 62, "tt", v, 25.0))
    end
    for t in (-40.0, 0.0, 50.0, 85.0, 125.0)             # temperature sensitivity, typical transistors, 1.20 V
        push!(pts, (@sprintf("ro_temp%+04d_t062", round(Int, t)), 62, "tt", 1.20, t))
    end
    open(joinpath(dir, "points.tsv"), "w") do io
        for (nm, tu, cn, v, t) in pts
            est = 2 * (12.9 + 0.394 * tu) * (cn == "ff" ? 0.68 : cn == "ss" ? 1.6 : 1.0)      # ns, from the post-layout SDF
            write(joinpath(dir, nm * ".spice"), ring_netlist(tu, cn, v, t, caps; tstop_ns=ceil(2 + 3.5 * est)))     # the third rising edge is 3 periods after the enable
            println(io, join((nm, tu, cn, v, t), '\t'))
        end
    end
    open(joinpath(dir, "stop.tsv"), "w") do io                 # typical, TUNE 62 (period about 75 ns): enable off at three phases
        for off in (160.0, 185.0, 210.0)
            nm = @sprintf("ro_stop_%03d", off)
            write(joinpath(dir, nm * ".spice"), ring_netlist(62, "tt", 1.20, 25.0, caps; tstop_ns=off + 120, en_off_ns=off))
            println(io, join((nm, off), '\t'))
        end
    end
    println(length(pts), " netlists in ", dir)
end

function collect_results(dir)
    rows = []
    for l in (isfile(joinpath(dir, "points.tsv")) ? eachline(joinpath(dir, "points.tsv")) : String[])
        nm, tu, cn, v, t = split(l, '\t')
        log = joinpath(dir, nm * ".log")
        val(k) = (isfile(log) || return NaN; m = match(Regex("^" * k * "\\s*=\\s*([-0-9.eE+]+)", "m"), read(log, String)); m === nothing ? NaN : parse(Float64, m[1]))
        p = val("period"); lo = val("tlow"); i = val("idd")
        push!(rows, (nm, parse(Int, tu), cn, parse(Float64, v), parse(Float64, t), p, lo, i))
    end
    println("| point | TUNE | transistors | supply | temp | period | frequency | low time / period | supply current |\n|---|---:|---|---:|---:|---:|---:|---:|---:|")
    for (nm, tu, cn, v, t, p, lo, i) in rows
        @printf("| %s | %d | %s | %.2f V | %g C | %.2f ns | %.3f MHz | %.1f %% | %.1f uA |\n", nm, tu, cn, v, t, p * 1e9, 1e-6 / p, 100 * (lo - p) / p, -i * 1e6)
    end
    if isfile(joinpath(dir, "stop.tsv"))
        println("\n| stop bench | enable off | last edge in the ring | after enable off | loop node at the end |\n|---|---:|---:|---:|---:|")
        for l in eachline(joinpath(dir, "stop.tsv"))
            nm, off = split(l, '\t'); o = parse(Float64, off)
            txt = isfile(joinpath(dir, nm * ".log")) ? read(joinpath(dir, nm * ".log"), String) : ""
            v(k) = (m = match(Regex("^" * k * "\\s*=\\s*([-0-9.eE+]+)", "m"), txt); m === nothing ? NaN : parse(Float64, m[1]))
            @printf("| %s | %.0f ns | %.2f ns | %.2f ns | %.3f V |\n", nm, o, v("tlast") * 1e9, v("tlast") * 1e9 - o, v("vend"))
        end
    end
    return rows
end

if abspath(PROGRAM_FILE) == @__FILE__
    cmd = get(ARGS, 1, "")
    cmd == "gen" ? gen(ARGS[2], length(ARGS) >= 3 ? ARGS[3] : nothing) :
    cmd == "collect" ? collect_results(ARGS[2]) : error("usage: ro_spice.jl gen <dir> [spef] | collect <dir>")
end
