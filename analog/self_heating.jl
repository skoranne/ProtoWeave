# Self-heating of the radio mode: how far the ring oscillator's carrier moves because the chip warms itself.
#
#   julia analog/self_heating.jl <ring dir> [key=value ...]
#
# <ring dir> holds points.tsv and the ngspice logs of analog/ro_spice.jl (period and supply current per point).
# From them: the ring's energy per period and power, the temperature coefficient of its frequency (temperature
# sweep at one TUNE, typical transistors, 1.20 V) and its supply sensitivity (supply sweep). The thermal side is a
# lumped estimate, not a simulation: the transistor models of the PDK (PSP 103 for the 1.2 V devices) have no
# thermal node, so ngspice sees temperature only as the global `.option temp`.
#
# Parameters (key=value), with the defaults used in docs/RADIO.md:
#   theta_ja=35      K/W  junction to ambient of the packaged chip on a board (QFN with exposed pad: 25 to 45)
#   p_core=14.7e-3   W    the core at the typical corner, as the flow reports it for the radio build (22 ns clock)
#   p_pad=0          W    dissipation in the pad drivers while the carrier is on (from the pad benches, when they exist)
#   duty=0.5              fraction of the time the carrier is on (on/off keying of random data)
#   die_um=300       um   die thickness, for the die's thermal time constant
#   cells=289             cells of the ring (279 delay cells, 8 multiplexers, the gate, the buffer)
#   cell_um2=16.3    um2  area of one delay cell (4.32 x 3.78 um)
#   coef=<dir>            take the temperature and supply coefficients from the small ring of analog/ro_tempco.jl
#                         (logs t+025.log, v123.log, ...) instead of the sweep of the whole ring
using Printf

const K_SI = 150.0          # W/(m K), silicon at 300 K
const ALPHA_SI = 8.8e-5     # m2/s, thermal diffusivity of silicon

function read_points(dir)
    rows = NamedTuple[]
    for l in eachline(joinpath(dir, "points.tsv"))
        nm, tu, cn, v, t = split(l, '\t')
        log = joinpath(dir, nm * ".log")
        isfile(log) || continue
        txt = read(log, String)
        val(k) = (m = match(Regex("^" * k * "\\s*=\\s*([-0-9.eE+]+)", "m"), txt); m === nothing ? NaN : parse(Float64, m[1]))
        p = val("period"); i = -val("idd")
        isnan(p) && continue
        push!(rows, (name=String(nm), tune=parse(Int, tu), corner=String(cn), vdd=parse(Float64, v), temp=parse(Float64, t),
                     period=p, f=1 / p, idd=i, e=parse(Float64, v) * i * p, pwr=parse(Float64, v) * i))
    end
    return rows
end

"Least-squares slope of ln(y) against x: the relative change of y per unit of x."
function logslope(x, y)
    n = length(x); n >= 2 || return NaN
    mx = sum(x) / n; ly = log.(y); my = sum(ly) / n
    return sum((x .- mx) .* (ly .- my)) / sum((x .- mx) .^ 2)
end

function main(args)
    dir = args[1]
    par = Dict("theta_ja" => 35.0, "p_core" => 14.7e-3, "p_pad" => 0.0, "duty" => 0.5, "die_um" => 300.0, "cells" => 289.0, "cell_um2" => 16.3)
    coef = ""
    for a in args[2:end]
        k, v = split(a, '=')
        k == "coef" && (coef = String(v); continue)
        haskey(par, k) || error("unknown parameter $k"); par[k] = parse(Float64, v)
    end
    rows = read_points(dir)
    isempty(rows) && error("no finished points in $dir")
    println("## Ring oscillator: energy and power (ngspice, wire capacitance from the routed layout)\n")
    println("| transistors | supply | temp | TUNE | frequency | supply current | energy per period | power |\n|---|---:|---:|---:|---:|---:|---:|---:|")
    for r in sort(rows; by=r -> (r.corner, r.vdd, r.temp, r.tune))
        @printf("| %s | %.2f V | %g C | %d | %.2f MHz | %.0f uA | %.1f pJ | %.2f mW |\n", r.corner, r.vdd, r.temp, r.tune, r.f / 1e6, r.idd * 1e6, r.e * 1e12, r.pwr * 1e3)
    end

    tsw = [r for r in rows if r.corner == "tt" && r.vdd == 1.20 && r.tune == 62]
    vsw = [r for r in rows if r.corner == "tt" && r.temp == 25.0 && r.tune == 62]
    kT = length(unique(r.temp for r in tsw)) >= 3 ? logslope([r.temp for r in tsw], [r.f for r in tsw]) : NaN
    kV = length(unique(r.vdd for r in vsw)) >= 3 ? logslope([r.vdd for r in vsw], [r.f for r in vsw]) : NaN
    src = "the whole ring"
    if !isempty(coef)                                   # small ring: t<temp>.log at 1.20 V, v<100 V>.log at 25 C
        per(f) = (m = match(r"^period\s*=\s*([-0-9.eE+]+)"m, read(joinpath(coef, f), String)); m === nothing ? NaN : parse(Float64, m[1]))
        ts = [(parse(Float64, f[2:end-4]), per(f)) for f in readdir(coef) if occursin(r"^t[+-]\d+\.log$", f)]
        vs = [(parse(Float64, f[2:end-4]) / 100, per(f)) for f in readdir(coef) if occursin(r"^v\d+\.log$", f)]
        push!(vs, (1.20, per("t+025.log")))
        ts = filter(x -> !isnan(x[2]), ts); vs = filter(x -> !isnan(x[2]) && 1.13 < x[1] < 1.27, vs)
        kT = logslope(first.(ts), 1 ./ last.(ts)); kV = logslope(first.(vs), 1 ./ last.(vs))
        tsw = [(temp=t,) for (t, _) in ts]; vsw = [(vdd=v,) for (v, _) in vs]
        src = "a 5-stage ring of the delay cell with the layout's average wire load"
        println("\nSmall ring, period against temperature (1.20 V): ", join([@sprintf("%g C %.3f ns", t, p * 1e9) for (t, p) in sort(ts)], ", "))
        println("Small ring, period against supply (25 C): ", join([@sprintf("%.2f V %.3f ns", v, p * 1e9) for (v, p) in sort(vs)], ", "))
    end
    println("\n## Sensitivity of the carrier (typical transistors; from ", src, ")\n")
    if isnan(kT)
        println("temperature sweep not finished: no temperature coefficient yet")
    else
        @printf("- temperature: %+.3f %% per K (%d points, %g to %g C)\n", 100kT, length(tsw), minimum(r.temp for r in tsw), maximum(r.temp for r in tsw))
    end
    isnan(kV) || @printf("- supply: %+.2f %% per 10 mV (%d points, %.2f to %.2f V)\n", 100kV * 0.01, length(vsw), minimum(r.vdd for r in vsw), maximum(r.vdd for r in vsw))

    ref = filter(r -> r.corner == "tt" && r.vdd == 1.20 && r.temp == 25.0 && r.tune == 62, rows)
    if isnan(kT)
        println("\n(self-heating estimate needs the temperature coefficient: the temperature sweep, or coef=<dir>)")
        return
    end
    if isempty(ref)
        # the typical point of the whole ring is not there yet: its energy per period from another corner, as C V^2
        o = first(sort(rows; by=r -> abs(r.vdd - 1.20)))
        e = o.e * (1.20 / o.vdd)^2; f0 = 13.56e6
        r0 = (f=f0, pwr=e * f0, e=e)
        @printf("\n(No typical point of the whole ring yet: energy per period %.1f pJ scaled from the %s corner by the square of the supply; carrier taken as 13.56 MHz.)\n", e * 1e12, o.corner)
    else
        r0 = ref[1]
    end
    th = par["theta_ja"]; duty = par["duty"]
    p_on = par["p_core"] + r0.pwr + par["p_pad"]                 # carrier on
    p_off = par["p_core"]                                         # carrier off: the ring is stopped
    p_avg = par["p_core"] + duty * (r0.pwr + par["p_pad"])
    println("\n## Self-heating (lumped estimate)\n")
    @printf("Carrier %.2f MHz. Core %.1f mW, ring %.2f mW, pad drivers %.1f mW while the carrier is on; theta_JA %.0f K/W.\n\n",
            r0.f / 1e6, par["p_core"] * 1e3, r0.pwr * 1e3, par["p_pad"] * 1e3, th)
    println("| state | power | die above ambient | carrier against a cold die |\n|---|---:|---:|---:|")
    for (nm, p) in (("carrier off (listening)", p_off), ("keyed, duty $(round(Int, 100duty)) %", p_avg), ("carrier on continuously", p_on))
        dT = p * th
        @printf("| %s | %.1f mW | %.2f K | %+.3f %% |\n", nm, p * 1e3, dT, 100kT * dT)
    end
    dkey = (p_on - p_off) * th
    @printf("\n- Between listening and continuous transmission the die moves by %.2f K, the carrier by %+.3f %% (%+.0f ppm).\n", dkey, 100kT * dkey, 1e6 * kT * dkey)
    @printf("- theta_JA between 25 and 45 K/W: %.2f to %.2f K for the same step.\n", (p_on - p_off) * 25, (p_on - p_off) * 45)
    # local heating of one cell: an isothermal disk of the cell's area on a silicon half-space, R = 1 / (4 k a)
    a = sqrt(par["cell_um2"] * 1e-12 / pi); rcell = 1 / (4 * K_SI * a); pcell = r0.pwr / par["cells"]
    @printf("- One ring cell: %.2f uW in %.1f um2, spreading resistance %.0f K/W: %.2f mK above the die. The ring has no hot spot.\n",
            pcell * 1e6, par["cell_um2"], rcell, pcell * rcell * 1e3)
    L = par["die_um"] * 1e-6
    @printf("- Time constants: through the die (%.0f um of silicon) about %.1f ms; package and board, seconds to minutes.\n", par["die_um"], L^2 / ALPHA_SI * 1e3)
    if !isnan(kV)
        @printf("- For comparison: 10 mV on the core supply moves the carrier by %+.2f %%, as much as %.1f K.\n", 100kV * 0.01, abs(kV * 0.01 / kT))
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    main(ARGS)
end
