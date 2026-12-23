# Transistor-level simulation of the I/O pads in the radio mode's signal path, with ngspice and the IHP SG13CMOS5L
# models (cells of libs.ref/sg13cmos5l_io). Two stages, because the receive benches bias the input at its threshold:
#
#   julia analog/pad_spice.jl gen1 <dir> [sg13cmos5l_io.spice]   # input threshold / delay, output drive, tuned loop
#   analog/run_spice.sh <dir>
#   julia analog/pad_spice.jl gen2 <dir>        # reads the thresholds; input sensitivity, two coupled loops
#   analog/run_spice.sh <dir>
#   julia analog/pad_spice.jl collect <dir>     # tables
#
# The pad cells are the PDK's (IOPadIn, IOPadInOut4mA/16mA/30mA). Which of them a shuttle's pad frame uses, the
# bond wire, the package and the board are not in these simulations; the loop is an ideal inductor with a series
# resistance, and the coupling between two loops is a coupling factor, converted to a distance by a formula.
#
# ESD diodes. With the PDK's diode models (dantenna, dpantenna; diodes.lib) ngspice 47 stops converging as soon as a
# pad moves at 10 C or more (the time step falls to femtoseconds at the first edge; -40 C and 0 C run). Given the
# path of the PDK's pad netlist, gen1 writes a copy in which each of the 13 diode instances is a capacitor of the
# diode's zero-bias junction capacitance (cj0 of the area, perimeter and corner models), and the benches use the
# copy. The diodes are reverse biased while a pad stays between the rails, so what is lost is their clamping
# outside the rails and their leakage, and the capacitance is slightly high (it falls with reverse bias).
using Printf

const VDD = 1.2
const L_LOOP = 1.0e-6          # H: a few turns of 25 mm diameter
const Q_LOOP = 50.0            # unloaded Q of the coil
const C_BOARD = 5.0e-12        # F: pin, trace and connector at each pad

const IOFILE = Ref("sg13cmos5l_io.spice")
const IOCAP = "sg13cmos5l_io_capdiodes.spice"

# zero-bias junction capacitance: (per um^2 of area, per 0.5 um of l + w, per corner), from diodes.lib
const CJ0 = Dict("dantenna" => (9.371e-16, 1.821e-17, 5e-18), "dpantenna" => (8.252e-16, 3.657e-17, 3e-18))
len(s) = parse(Float64, s[1:end-1]) * (s[end] == 'u' ? 1e-6 : s[end] == 'n' ? 1e-9 : error("unit of " * s))

"Copy of the pad netlist with every dantenna / dpantenna instance replaced by its zero-bias junction capacitance."
function patch_io(src, dst)
    n = 0
    open(dst, "w") do io
        println(io, "* ", basename(src), " with the ESD diodes replaced by capacitors (analog/pad_spice.jl, patch_io)")
        for l in eachline(src)
            m = match(r"^X(\S+)\s+(\S+)\s+(\S+)\s+(dantenna|dpantenna)\s+l=(\S+)\s+w=(\S+)\s+m=(\d+)\s*$", l)
            if m === nothing
                occursin("antenna", l) && !startswith(l, "*") && error("diode line not understood: " * l)
                println(io, l)
            else
                a, p, c = CJ0[m[4]]; L = len(m[5]); W = len(m[6])
                cap = parse(Int, m[7]) * (a * L * W / 1e-12 + p * (L + W) / 0.5e-6 + 4c)
                @printf(io, "C%s %s %s %.4gf\n", m[1], m[2], m[3], cap * 1e15); n += 1
            end
        end
    end
    println(n, " diodes replaced by capacitors in ", dst)
end

header(corner, temp) = """
.lib cornerMOSlv.lib mos_$corner
.lib cornerMOShv.lib mos_$corner
.lib cornerRES.lib res_typ
.lib cornerDIO.lib dio_tt
.include $(IOFILE[])
.global sub!
.option temp=$temp
vsub sub! 0 0
vdd vdd 0 $VDD
"""

cres(f) = 1 / ((2pi * f)^2 * L_LOOP)             # capacitor that resonates L_LOOP at f
rloss(f) = 2pi * f * L_LOOP / Q_LOOP

"Coupling factor of two equal coaxial circular loops (radius a, wire radius r) at distance d; dipole form, good for d >= a."
kcoax(d; a=12.5e-3, r=0.25e-3) = (pi / (2 * (log(8a / r) - 2))) * a^3 / (a^2 + d^2)^1.5

const PVT = [("tt", 3.3, 25.0), ("tt", 3.0, 25.0), ("tt", 3.6, 25.0), ("tt", 3.3, -40.0), ("tt", 3.3, 85.0), ("tt", 3.3, 125.0),
             ("ss", 3.0, 125.0), ("ff", 3.6, -40.0), ("sf", 3.3, 25.0), ("fs", 3.3, 25.0)]
pvtname(c, v, t) = @sprintf("%s_%02dv_%s%03d", c, round(Int, 10v), t < 0 ? "m" : "p", round(Int, abs(t)))

# ---- stage 1 --------------------------------------------------------------------------------------------------

"Input pad: pad ramped up and down slowly; threshold each way, width of the transition, pad capacitance, supply current."
function in_thr(c, vio, t)
    header(c, t) * """
    vio iovdd 0 $vio
    vpad pad 0 pwl(0 0 100u $vio 200u 0)
    xpad pad p2c vdd 0 iovdd 0 sg13cmos5l_IOPadIn
    cl p2c 0 20f
    .tran 2n 200u
    .meas tran vup find v(pad) when v(p2c)=$(VDD / 2) rise=1
    .meas tran vdn find v(pad) when v(p2c)=$(VDD / 2) fall=1
    .meas tran v10 find v(pad) when v(p2c)=$(0.1VDD) rise=1
    .meas tran v90 find v(pad) when v(p2c)=$(0.9VDD) rise=1
    .meas tran icap avg i(vpad) from=5u to=15u
    .meas tran ipeak min i(vio)
    .end
    """
end

"Input pad: full-swing edges; delay from the pad to the core side."
function in_delay(c, vio, t)
    header(c, t) * """
    vio iovdd 0 $vio
    vpad pad 0 pulse(0 $vio 2n 1n 1n 19n 40n)
    xpad pad p2c vdd 0 iovdd 0 sg13cmos5l_IOPadIn
    cl p2c 0 20f
    .tran 10p 80n
    .meas tran tdr trig v(pad) val=$(vio / 2) rise=2 targ v(p2c) val=$(VDD / 2) rise=2
    .meas tran tdf trig v(pad) val=$(vio / 2) fall=1 targ v(p2c) val=$(VDD / 2) fall=1
    .end
    """
end

"Output pad held high or low, pad voltage swept: current at 0.4 V from the rail and at half the supply."
function out_dc(c, vio, t, ma, high)
    a, b = high ? (vio - 0.4, vio / 2) : (0.4, vio / 2)
    header(c, t) * """
    vio iovdd 0 $vio
    vc c2p 0 $(high ? VDD : 0)
    ven en 0 $VDD
    vpad pad 0 0
    xpad pad c2p p2c en vdd 0 iovdd 0 sg13cmos5l_IOPadInOut$(ma)mA
    .dc vpad 0 $vio 0.01
    .meas dc i04 find i(vpad) at=$a
    .meas dc ihalf find i(vpad) at=$b
    .end
    """
end

"Output pad driven with a square wave at f into a capacitor."
function out_tran(c, vio, t, ma, f, cl)
    T = 1 / f
    header(c, t) * """
    vio iovdd 0 $vio
    vc c2p 0 pulse(0 $VDD 1n 50p 50p $(T / 2 - 50e-12) $T)
    ven en 0 $VDD
    xpad pad c2p p2c en vdd 0 iovdd 0 sg13cmos5l_IOPadInOut$(ma)mA
    cl pad 0 $cl
    .tran $(T / 2000) $(8T)
    .meas tran tr trig v(pad) val=$(0.1vio) rise=6 targ v(pad) val=$(0.9vio) rise=6
    .meas tran tf trig v(pad) val=$(0.9vio) fall=6 targ v(pad) val=$(0.1vio) fall=6
    .meas tran tdr trig v(c2p) val=$(VDD / 2) rise=6 targ v(pad) val=$(vio / 2) rise=6
    .meas tran tdf trig v(c2p) val=$(VDD / 2) fall=6 targ v(pad) val=$(vio / 2) fall=6
    .meas tran vhi max v(pad) from=$(4T) to=$(8T)
    .meas tran vlo min v(pad) from=$(4T) to=$(8T)
    .meas tran iavg avg i(vio) from=$(4T) to=$(8T)
    .end
    """
end

"Lines of a transmitter: pads P and N (complementary), or P alone, into a series-resonant loop with series resistor rser."
function tx_lines(vio, ma, f, rser, diff; lname="ltx")
    T = 1 / f
    s = """
    vio iovdd 0 $vio
    vcp c2pp 0 pulse(0 $VDD 1n 50p 50p $(T / 2 - 50e-12) $T)
    ven en 0 $VDD
    xpp padp c2pp p2cp en vdd 0 iovdd 0 sg13cmos5l_IOPadInOut$(ma)mA
    cbp padp 0 $C_BOARD
    rser padp t1 $(max(rser, 1e-3))
    vsense t1 t2 0
    $lname t2 t3 $L_LOOP
    rloss t3 t4 $(rloss(f))
    """
    if diff
        s *= """
        vcn c2pn 0 pulse($VDD 0 1n 50p 50p $(T / 2 - 50e-12) $T)
        xpn padn c2pn p2cn en vdd 0 iovdd 0 sg13cmos5l_IOPadInOut$(ma)mA
        cbn padn 0 $C_BOARD
        cres t4 padn $(cres(f))
        """
    else
        s *= "cres t4 0 $(cres(f))\n"
    end
    return s
end

"Output pads into the loop: loop current, voltage over the coil, supply current."
function out_loop(c, vio, t, ma, f, rser, diff)
    T = 1 / f
    header(c, t) * tx_lines(vio, ma, f, rser, diff) * """
    .tran $(T / 200) $(40T)
    .meas tran ipk max i(vsense) from=$(25T) to=$(40T)
    .meas tran irms rms i(vsense) from=$(25T) to=$(40T)
    .meas tran vphi max v(padp) from=$(25T) to=$(40T)
    .meas tran vplo min v(padp) from=$(25T) to=$(40T)
    .meas tran iavg avg i(vio) from=$(25T) to=$(40T)
    .end
    """
end

# ---- stage 2 --------------------------------------------------------------------------------------------------

"Input pad biased `off` below its threshold `vth`, with a sine of amplitude `amp` at f on top."
function in_sens(c, vio, t, vth, off, amp, f)
    T = 1 / f
    header(c, t) * """
    vio iovdd 0 $vio
    vpad pad 0 sin($(vth - off) $amp $f)
    xpad pad p2c vdd 0 iovdd 0 sg13cmos5l_IOPadIn
    cl p2c 0 20f
    .tran $(T / 200) $(20T)
    .meas tran pmax max v(p2c) from=$(8T) to=$(20T)
    .meas tran pmin min v(p2c) from=$(8T) to=$(20T)
    .meas tran pavg avg v(p2c) from=$(8T) to=$(20T)
    .end
    """
end

"Two loops with coupling k: transmitter as in out_loop (carrier at f*(1+detune)); receiver loop resonant at f, one end on a bias `off` below the input's threshold, the other on the input pad."
function link(c, vio, t, vth, off, k, f, rser, detune)
    ft = f * (1 + detune); T = 1 / ft
    cpad = 1.0e-12
    header(c, t) * tx_lines(vio, 30, ft, rser, true) * """
    vb nb 0 $(vth - off)
    lrx rxa nb $L_LOOP
    rrx rxa pad $(rloss(f))
    crx pad nb $(cres(f) - C_BOARD - cpad)
    cbr pad 0 $C_BOARD
    kc ltx lrx $k
    xrx pad p2c vdd 0 iovdd 0 sg13cmos5l_IOPadIn
    cl p2c 0 20f
    .tran $(T / 100) $(110T)
    .meas tran vamax max v(pad) from=$(90T) to=$(110T)
    .meas tran vamin min v(pad) from=$(90T) to=$(110T)
    .meas tran pmax max v(p2c) from=$(90T) to=$(110T)
    .meas tran pmin min v(p2c) from=$(90T) to=$(110T)
    .meas tran pavg avg v(p2c) from=$(90T) to=$(110T)
    .end
    """
end

# ---- generation and collection ----------------------------------------------------------------------------------

mutable struct Gen
    dir::String
    rows::Vector{String}
end
function add!(g::Gen, group, name, text, keys, params...)
    write(joinpath(g.dir, name * ".spice"), "* ProtoWeave radio, pad bench $group: $name\n" * replace(text, r"^ +"m => ""))
    push!(g.rows, join((group, name, join(keys, ','), params...), '\t'))
end
finish(g::Gen, file) = (open(io -> foreach(r -> println(io, r), g.rows), joinpath(g.dir, file), "w"); println(length(g.rows), " netlists listed in ", file))

const F0 = 13.56e6

function gen1(dir, io=nothing)
    mkpath(dir); g = Gen(dir, String[])
    io === nothing || (patch_io(io, joinpath(dir, IOCAP)); IOFILE[] = IOCAP)
    for (c, v, t) in PVT
        p = pvtname(c, v, t)
        add!(g, "in_thr", "in_thr_" * p, in_thr(c, v, t), ("vup", "vdn", "v10", "v90", "icap", "ipeak"), c, v, t)
        add!(g, "in_delay", "in_delay_" * p, in_delay(c, v, t), ("tdr", "tdf"), c, v, t)
    end
    for ma in (4, 16, 30), (c, v, t) in (("tt", 3.3, 25.0), ("ss", 3.0, 125.0), ("ff", 3.6, -40.0)), high in (true, false)
        add!(g, "out_dc", @sprintf("out_dc_%02dma_%s_%s", ma, c, high ? "hi" : "lo"), out_dc(c, v, t, ma, high), ("i04", "ihalf"), c, v, t, ma, high)
    end
    for ma in (4, 16, 30), cl in (15e-12, 50e-12)
        add!(g, "out_tran", @sprintf("out_tran_%02dma_%02dp_tt", ma, round(Int, cl * 1e12)), out_tran("tt", 3.3, 25.0, ma, F0, cl),
             ("tr", "tf", "tdr", "tdf", "vhi", "vlo", "iavg"), "tt", 3.3, 25.0, ma, cl)
    end
    for (c, v, t) in (("ss", 3.0, 125.0), ("ff", 3.6, -40.0))
        add!(g, "out_tran", @sprintf("out_tran_30ma_15p_%s", c), out_tran(c, v, t, 30, F0, 15e-12), ("tr", "tf", "tdr", "tdf", "vhi", "vlo", "iavg"), c, v, t, 30, 15e-12)
    end
    lk = ("ipk", "irms", "vphi", "vplo", "iavg")
    for ma in (4, 16, 30), rser in (0.0, 100.0, 330.0)
        add!(g, "out_loop", @sprintf("out_loop_%02dma_r%03d_diff", ma, rser), out_loop("tt", 3.3, 25.0, ma, F0, rser, true), lk, "tt", 3.3, 25.0, ma, F0, rser, true)
    end
    for rser in (0.0, 100.0)
        add!(g, "out_loop", @sprintf("out_loop_30ma_r%03d_single", rser), out_loop("tt", 3.3, 25.0, 30, F0, rser, false), lk, "tt", 3.3, 25.0, 30, F0, rser, false)
    end
    add!(g, "out_loop", "out_loop_30ma_r100_diff_6m78", out_loop("tt", 3.3, 25.0, 30, F0 / 2, 100.0, true), lk, "tt", 3.3, 25.0, 30, F0 / 2, 100.0, true)
    for (c, v, t) in (("ss", 3.0, 125.0), ("ff", 3.6, -40.0))
        add!(g, "out_loop", "out_loop_30ma_r100_diff_" * c, out_loop(c, v, t, 30, F0, 100.0, true), lk, c, v, t, 30, F0, 100.0, true)
    end
    finish(g, "points1.tsv")
end

meas(log, k) = (isfile(log) || return NaN; m = match(Regex("^" * k * "\\s*=\\s*([-0-9.eE+]+)", "m"), read(log, String)); m === nothing ? NaN : parse(Float64, m[1]))

"Rows of a points file with their measured values: (group, name, Dict key => value, params)."
function results(dir, file)
    out = []
    isfile(joinpath(dir, file)) || return out
    for l in eachline(joinpath(dir, file))
        f = split(l, '\t')
        push!(out, (f[1], f[2], Dict(k => meas(joinpath(dir, f[2] * ".log"), k) for k in split(f[3], ',')), f[4:end]))
    end
    return out
end

function gen2(dir)
    g = Gen(dir, String[])
    isfile(joinpath(dir, IOCAP)) && (IOFILE[] = IOCAP)
    thr = Dict{String,Float64}()
    for (grp, name, m, p) in results(dir, "points1.tsv")
        grp == "in_thr" && (thr[replace(name, "in_thr_" => "")] = (m["vup"] + m["vdn"]) / 2)
    end
    vt = thr[pvtname("tt", 3.3, 25.0)]
    isnan(vt) && error("no threshold: run stage 1 first")
    @printf("threshold, typical: %.4f V\n", vt)
    sk = ("pmax", "pmin", "pavg")
    for f in (6.78e6, 13.56e6, 27.12e6, 40.68e6), amp in (0.5e-3, 1e-3, 2e-3, 5e-3, 10e-3, 20e-3, 50e-3)
        add!(g, "in_sens", @sprintf("in_sens_f%05.2f_a%04.1fm", f / 1e6, amp * 1e3), in_sens("tt", 3.3, 25.0, vt, 0.0, amp, f), sk, f, amp, 0.0)
    end
    for off in (10e-3, 50e-3), rel in (0.8, 0.95, 1.05, 1.2, 1.5)
        amp = off * rel
        add!(g, "in_sens", @sprintf("in_sens_off%02dm_a%05.1fm", off * 1e3, amp * 1e3), in_sens("tt", 3.3, 25.0, vt, off, amp, F0), sk, F0, amp, off)
    end
    lk = ("vamax", "vamin", "pmax", "pmin", "pavg")
    for k in (0.1, 0.03, 0.01, 0.003, 0.001, 0.0003, 0.0001), off in (0.0, 20e-3, 100e-3)
        add!(g, "link", @sprintf("link_k%.0e_off%03dm", k, off * 1e3), link("tt", 3.3, 25.0, vt, off, k, F0, 100.0, 0.0), lk, k, off, 100.0, 0.0)
    end
    for det in (0.005, 0.01, 0.02, 0.05)
        add!(g, "link", @sprintf("link_k1e-02_off020m_det%04.1f", 100det), link("tt", 3.3, 25.0, vt, 20e-3, 0.01, F0, 100.0, det), lk, 0.01, 20e-3, 100.0, det)
    end
    for (c, v, t) in (("ss", 3.0, 125.0), ("ff", 3.6, -40.0))            # each corner biased from its own threshold
        add!(g, "link", "link_k3e-03_off020m_" * c, link(c, v, t, thr[pvtname(c, v, t)], 20e-3, 0.003, F0, 100.0, 0.0), lk, 0.003, 20e-3, 100.0, 0.0)
    end
    finish(g, "points2.tsv")
end

function collect_results(dir)
    r = vcat(results(dir, "points1.tsv"), results(dir, "points2.tsv"))
    sel(g) = filter(x -> x[1] == g, r)
    println("\n### Input pad: threshold\n| point | rising | falling | hysteresis | 10-90 % width | pad capacitance | peak I/O supply current |\n|---|---:|---:|---:|---:|---:|---:|")
    for (_, n, m, p) in sel("in_thr")
        vio = parse(Float64, p[2])
        @printf("| %s | %.4f V | %.4f V | %.2f mV | %.3f mV | %.2f pF | %.0f uA |\n", replace(n, "in_thr_" => ""), m["vup"], m["vdn"], 1e3 * (m["vup"] - m["vdn"]),
                1e3 * (m["v90"] - m["v10"]), abs(m["icap"]) / (vio / 100e-6) * 1e12, abs(m["ipeak"]) * 1e6)
    end
    println("\n### Input pad: delay, full-swing edge\n| point | rise | fall |\n|---|---:|---:|")
    for (_, n, m, p) in sel("in_delay")
        @printf("| %s | %.2f ns | %.2f ns |\n", replace(n, "in_delay_" => ""), m["tdr"] * 1e9, m["tdf"] * 1e9)
    end
    println("\n### Output pad: DC drive\n| point | current 0.4 V from the rail | resistance there | current at half supply |\n|---|---:|---:|---:|")
    for (_, n, m, p) in sel("out_dc")
        @printf("| %s | %.1f mA | %.1f ohm | %.1f mA |\n", replace(n, "out_dc_" => ""), abs(m["i04"]) * 1e3, 0.4 / abs(m["i04"]), abs(m["ihalf"]) * 1e3)
    end
    println("\n### Output pad: 13.56 MHz square wave into a capacitor\n| point | rise 10-90 | fall 90-10 | delay rise | delay fall | high | low | I/O supply current |\n|---|---:|---:|---:|---:|---:|---:|---:|")
    for (_, n, m, p) in sel("out_tran")
        @printf("| %s | %.2f ns | %.2f ns | %.2f ns | %.2f ns | %.2f V | %.2f V | %.2f mA |\n", replace(n, "out_tran_" => ""), m["tr"] * 1e9, m["tf"] * 1e9, m["tdr"] * 1e9, m["tdf"] * 1e9, m["vhi"], m["vlo"], abs(m["iavg"]) * 1e3)
    end
    println("\n### Output pads into the series-resonant loop\n| point | loop current, peak | rms | coil voltage, peak (2 pi f L I) | pad high | pad low | I/O supply current |\n|---|---:|---:|---:|---:|---:|---:|")
    for (_, n, m, p) in sel("out_loop")
        @printf("| %s | %.1f mA | %.1f mA | %.2f V | %.2f V | %.2f V | %.1f mA |\n", replace(n, "out_loop_" => ""), m["ipk"] * 1e3, m["irms"] * 1e3, 2pi * parse(Float64, p[5]) * L_LOOP * m["ipk"], m["vphi"], m["vplo"], abs(m["iavg"]) * 1e3)
    end
    tog(m) = m["pmax"] > 0.9VDD && m["pmin"] < 0.1VDD
    println("\n### Input pad: sine on the threshold\n| point | frequency | amplitude | bias below threshold | core side max | min | mean | toggles |\n|---|---:|---:|---:|---:|---:|---:|---|")
    for (_, n, m, p) in sel("in_sens")
        @printf("| %s | %.2f MHz | %.1f mV | %.0f mV | %.3f V | %.3f V | %.3f V | %s |\n", replace(n, "in_sens_" => ""), parse(Float64, p[1]) / 1e6, parse(Float64, p[2]) * 1e3,
                parse(Float64, p[3]) * 1e3, m["pmax"], m["pmin"], m["pavg"], tog(m) ? "yes" : "no")
    end
    println("\n### Two coupled loops\n| point | k | bias below threshold | detuning | amplitude at the input pad | core side max | min | toggles |\n|---|---:|---:|---:|---:|---:|---:|---|")
    for (_, n, m, p) in sel("link")
        @printf("| %s | %g | %.0f mV | %.1f %% | %.1f mV | %.3f V | %.3f V | %s |\n", replace(n, "link_" => ""), parse(Float64, p[1]), parse(Float64, p[2]) * 1e3, 100 * parse(Float64, p[4]),
                1e3 * (m["vamax"] - m["vamin"]) / 2, m["pmax"], m["pmin"], tog(m) ? "yes" : "no")
    end
    println("\n### Coupling factor of two coaxial 25 mm loops (formula)\n| distance | k |\n|---:|---:|")
    for d in (0.0125, 0.025, 0.05, 0.1, 0.2, 0.4)
        @printf("| %.0f mm | %.2g |\n", d * 1e3, kcoax(d))
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    cmd = get(ARGS, 1, "")
    cmd == "gen1" ? gen1(ARGS[2], length(ARGS) >= 3 ? ARGS[3] : nothing) : cmd == "gen2" ? gen2(ARGS[2]) : cmd == "collect" ? collect_results(ARGS[2]) :
    error("usage: pad_spice.jl gen1 <dir> [io.spice] | gen2 <dir> | collect <dir>")
end
