# End-to-end simulation of the radio link with data on it: chip A's logic -> transistor-level output pads -> two
# coupled loops -> transistor-level input pad -> chip B's logic.
#
#   julia --project=<env with JSON> analog/link_cosim.jl gen <dir>      # one netlist per byte and case, cases.tsv
#   <run ngspice -b on every netlist of <dir>; the PDK's I/O netlist with capacitors for the ESD diodes there>
#   julia --project=<env with JSON> analog/link_cosim.jl decode <dir>   # what chip B receives
#
# After layout: `gen <dir> <timing.tsv>` takes the carrier's period, duty cycle and the delay of every edge from
# analog/post_layout.jl instead of the model's ideal edges, at three corners (pads, supplies and threshold too).
#
# The logic is the golden model (jx/pw_core.jl), two chips with different rings (47 % apart), clocks 150 ppm apart.
# Chip A runs uart_tx.pws at 115200 baud; its line keys the carrier. Every edge of its two pads' core-side inputs
# goes into SPICE as it is, including the pulses the key cuts short. SPICE has the PDK's 30 mA pads, the loops of
# pad_spice.jl (1 uH, Q 50, series resonant transmitter with 100 ohm, 5 pF of board at each pad) with coupling k,
# and the PDK's input pad, biased 20 mV below its threshold, with 5 mV rms of noise on the bias. The crossings of
# the input pad's core-side output are what chip B samples on both clock edges; it runs the detector and
# uart_rx.pws. Each byte is its own transient analysis (one frame, 100 us): the line is idle between them.
#
# Not in it: the ring as transistors (its period is the model's constant; ro_spice.jl has the transistors), jitter,
# the package, coupling between pads and supply on the chip, and real field geometry (k is a number).
include(joinpath(@__DIR__, "pad_spice.jl"))
include(joinpath(@__DIR__, "..", "jx", "pw_sim.jl"))
include(joinpath(@__DIR__, "..", "jx", "peers_radio.jl"))
using Random
IOFILE[] = IOCAP                                                          # ESD diodes as capacitors (pad_spice.jl)

const MSG = codeunits("BANSHEE")
const CASES = [("k3e-03", 3e-3), ("k1e-03", 1e-3), ("k1e-04", 1e-4)]     # the last is meant to fail
const VTH, OFF, NOISE = 1.6529, 0.020, 0.005                              # V; threshold from pad_spice.jl, typical
const FRAME = 100_000.0                                                   # ns simulated per byte
const LEAD = 1_000.0                                                      # ns before the first carrier edge

function uart_prog(name, subs::Pair...)
    text = read(joinpath(@__DIR__, "..", "programs", name * ".pws"), String)
    for s in subs; text = replace(text, s); end
    src = tempname() * ".pws"; write(src, text); p = assemble(src); rm(src)
    return p
end
function uart_chip(; speed, tclk=20.0, t0=0.0)
    sim = PWSim(); sim.ro_speed = speed; sim.tclk = tclk; sim.t = t0; run!(sim, 8)
    tune, f = rf_tune!(sim, 13.56)
    rf_link!(sim; f=13.56, p=0, n=1, key=8, rx=8, v=1, wexp=1, filt=true)
    load!(sim, uart_prog("uart_tx"), 0)
    load!(sim, uart_prog("uart_rx", ".define RX ui0" => ".define RX v1"), 1)
    return sim, tune, f
end

# Peer that records the level of A's pads between the last clock edge and this one: (time, P, N) at every change.
mutable struct PadRec
    ev::Vector{Tuple{Float64,Bool,Bool}}
end
function (r::PadRec)(sim)
    rp = radio_pads(sim.s.radio); on = rp[3] && rp[1] != 0
    half = ro_half(sim, sim.s.radio.tune); t = max(sim.tedge, 0.0)
    while t < sim.t
        ph = (t - sim.ro_t0) / half
        lv = sim.s.radio.run ? iseven(floor(Int, ph + 1e-9)) : true
        p, n = on && lv, on && !lv
        (isempty(r.ev) || (r.ev[end][2], r.ev[end][3]) != (p, n)) && push!(r.ev, (t, p, n))
        t = sim.s.radio.run && on ? sim.ro_t0 + (floor(ph + 1e-9) + 1) * half : sim.t
    end
end

"Chip A sends MSG, one byte at a time; the pad edges, and the start time of each byte's window."
function transmit()
    a, tune, f = uart_chip(speed=0.85)
    rec = PadRec([]); push!(a.peers, rec); starts = Float64[]
    for b in MSG
        n = length(rec.ev)
        hpush!(a, 0, [UInt32(b)]); run!(a, 7000)                         # 140 us: the frame and an idle gap
        push!(starts, rec.ev[findfirst(k -> k > n && (rec.ev[k][2] || rec.ev[k][3]), eachindex(rec.ev))][1] - LEAD)
    end
    return a, tune, f, rec.ev, starts
end

function pwl(io, name, node, ev, t0, which, vdd)
    print(io, "v$name $node 0 pwl(0 0")
    last = false; k = 0
    for e in ev
        t = e[1] - t0; (t <= 0 || t > FRAME) && continue
        e[which] == last && continue
        @printf(io, "\n+ %.4fn %.2f %.4fn %.2f", t, last ? vdd : 0, t + 0.05, e[which] ? vdd : 0)
        last = e[which]
    end
    println(io, ")")
end

# corner => core supply, I/O supply, temperature, input threshold (pad_spice.jl)
const LINK_PVT = Dict("tt" => (1.20, 3.3, 25.0, 1.6529), "ss" => (1.08, 3.0, 125.0, 1.5407), "ff" => (1.32, 3.6, -40.0, 1.8024))

"The key's intervals from the recorded edges, and the pad edges they make with the timing measured after layout."
function layout_edges(ev, T, duty, dpr, dpf, dnr, dnf)
    on = Tuple{Float64,Float64}[]                     # the key: from the first edge after a gap to the last before one
    for (i, e) in enumerate(ev)
        (e[2] || e[3]) || continue
        (i == 1 || !(ev[i-1][2] || ev[i-1][3])) && push!(on, (e[1], Inf))
        i < length(ev) && !(ev[i+1][2] || ev[i+1][3]) && (on[end] = (on[end][1], ev[i+1][1]))
    end
    out = Tuple{Float64,Bool,Bool}[]
    for (a, b) in on
        pts = Set{Float64}([a, b])
        for n in floor(Int, a / T)-1:ceil(Int, b / T)+1, x in (n * T + dpr, n * T + duty * T + dpf, n * T + duty * T + dnr, (n + 1) * T + dnf); a < x < b && push!(pts, x); end
        hi(t, r, f) = mod(t - r, T) < f - r
        for t in sort!(collect(pts)); push!(out, t == b ? (b, false, false) : (t, hi(t + 1e-6, dpr, duty * T + dpf), hi(t + 1e-6, duty * T + dnr, T + dnf))); end
    end
    return out
end

function netlist(k, f, ev, t0; corner="tt")
    io = IOBuffer(); T = 1 / f; vdd, vio, temp, vth = LINK_PVT[corner]; f0 = 13.56e6         # the loops' frequency
    print(io, replace(header(corner, temp), "vdd vdd 0 $VDD" => "vdd vdd 0 $vdd"))
    tx = replace(tx_lines(vio, 30, f0, 100.0, true), "ven en 0 $VDD" => "ven en 0 $vdd")
    tx = replace(tx, r"^vcp .*$"m => "", r"^\s*vcn .*$"m => "")          # the recorded pad edges instead of a square wave
    println(io, tx); pwl(io, "cp", "c2pp", ev, t0, 2, vdd); pwl(io, "cn", "c2pn", ev, t0, 3, vdd)
    print(io, """
    vb nbq 0 $(vth - OFF)
    vnoise nb nbq dc 0 trnoise($NOISE 10n 0 0)
    lrx rxa nb $L_LOOP
    rrx rxa pad $(rloss(f0))
    crx pad nb $(cres(f0) - C_BOARD - 1e-12)
    cbr pad 0 $C_BOARD
    kc ltx lrx $k
    xrx pad p2c vdd 0 iovdd 0 sg13cmos5l_IOPadIn
    cl p2c 0 20f
    .option method=gear maxord=2 reltol=2e-3 abstol=1e-10 vntol=1e-5 itl4=100
    .save v(c2pp) v(padp) v(pad) v(p2c) i(vsense)
    .tran $(T / 40) $(FRAME * 1e-9) 0 $(T / 40)
    .end
    """)
    return String(take!(io))
end

function gen_link(dir, timing=nothing)
    mkpath(dir); a, tune, f, ev, starts = transmit()
    @printf("chip A: TUNE %d, carrier %.3f MHz; %d pad edges\n", tune, 1000 / (2 * ro_half(a, tune)), length(ev))
    if timing !== nothing
        open(joinpath(dir, "cases.tsv"), "w") do io
            for l in eachline(timing)
                q = split(l, '\t'); startswith(q[1], "post_") || continue
                T, duty, d... = parse.(Float64, q[6:11]); e2 = layout_edges(ev, T, duty, d...)
                for (i, t0) in enumerate(starts)
                    nm = "$(q[1])_b$i"; write(joinpath(dir, nm * ".spice"), "* $nm: byte $i, carrier edges as measured after layout\n" * netlist(1e-3, 1e9 / T, e2, t0; corner=q[2]))
                    println(io, join((nm, q[1], i, t0), '\t'))
                end
            end
        end
        return
    end
    open(joinpath(dir, "cases.tsv"), "w") do io
        for (cn, k) in CASES, (i, t0) in enumerate(starts)
            cn == "k1e-04" && i > 1 && continue
            nm = "$(cn)_b$i"; write(joinpath(dir, nm * ".spice"), "* $nm: byte $i of the message\n" * netlist(k, 13.56e6, ev, t0))
            println(io, join((nm, cn, i, t0), '\t'))
        end
    end
end

"ngspice binary raw file: names and a matrix (variables x points)."
function readraw(path)
    open(path) do io
        nv = np = 0; names = String[]
        while true
            l = readline(io)
            startswith(l, "No. Variables:") && (nv = parse(Int, split(l, ':')[2]))
            startswith(l, "No. Points:") && (np = parse(Int, split(l, ':')[2]))
            startswith(l, "Variables:") && for _ in 1:nv; push!(names, split(readline(io))[2]); end
            startswith(l, "Binary:") && break
            eof(io) && error("no data in $path")
        end
        d = Vector{Float64}(undef, nv * np); read!(io, d)
        return names, reshape(d, nv, np)
    end
end
column(names, d, n) = d[findfirst(==(n), names), :]

"Crossing times (ns) of half the core supply by the input pad's output."
function crossings(t, v, vdd=VDD)
    out = Float64[]; h = vdd / 2
    for i in 2:length(t)
        (v[i-1] < h) != (v[i] < h) && push!(out, 1e9 * (t[i-1] + (h - v[i-1]) / (v[i] - v[i-1]) * (t[i] - t[i-1])))
    end
    return out
end

"Chip B with its ui0 driven by the SPICE output; returns the bytes it received and its simulator."
function receive(dir, cn)
    rows = [split(l, '\t') for l in eachline(joinpath(dir, "cases.tsv"))]
    rows = [r for r in rows if r[2] == cn]
    x = Float64[]
    for r in rows
        nm, d = readraw(joinpath(dir, r[1] * ".raw")); t = column(nm, d, "time")
        t[end] * 1e9 > FRAME - 1 || error("$(r[1]): the run stopped at $(t[end]) s")
        c = crossings(t, column(nm, d, "v(p2c)"), LINK_PVT[startswith(cn, "post_") ? cn[6:7] : "tt"][1]); iseven(length(c)) || push!(c, FRAME)
        append!(x, c .+ parse(Float64, r[4]))
    end
    b, tune, f = uart_chip(speed=1.25, tclk=20.003, t0=7.3)
    t1 = parse(Float64, rows[1][4]); b.t < t1 || error("chip B is not ready before the first byte")
    lev(t) = isodd(searchsortedlast(x, t)); det = Tuple{Float64,Bool,Bool}[]
    push!(b.peers, sim -> begin
        le, ls = lev(sim.t - sim.tclk / 2), lev(sim.t)
        sim.peer_ui = ls ? sim.peer_ui | 0x01 : sim.peer_ui & 0xfe
        sim.emask |= 0x0100; sim.eval = le ? sim.eval | 0x0100 : sim.eval & 0xfeff
        push!(det, (sim.t, sim.s.radio.det, a_line(sim)))
    end)
    got = UInt8[]; tend = parse(Float64, rows[end][4]) + FRAME + 20_000
    while b.t < tend
        run!(b, 1000); n = fstat(b, 1).rx
        n > 0 && append!(got, UInt8.(hpop!(b, 1, n) .>> 8))
    end
    ferr = (hread!(b, G_PINOUT)[1] >> 24) & 1 == 1
    return got, ferr, b, tune, f, det, length(x)
end
a_line(sim) = radio_vpin(sim.s.radio)[2] != 0                            # the detector's result on its virtual pin

function decode_link(dir)
    ok = true
    for cn in unique(split(l, '\t')[2] for l in eachline(joinpath(dir, "cases.tsv")))
        got, ferr, b, tune, f, _, nx = receive(dir, cn)
        want = cn == "k1e-04" ? MSG[1:0] : MSG
        good = got == want && !ferr; ok &= good
        @printf("%s: chip B (TUNE %d, clock %+.0f ppm) received %s %s, %d input edges, framing error: %s -> %s\n", cn, tune,
                1e6 * (20.0 / b.tclk - 1), repr(String(copy(got))), bytes2hex(got), nx, ferr, good ? "as expected" : "NOT as expected")
    end
    return ok
end

if abspath(PROGRAM_FILE) == @__FILE__
    ARGS[1] == "gen" ? gen_link(ARGS[2:end]...) : ARGS[1] == "decode" ? exit(decode_link(ARGS[2]) ? 0 : 1) : error("gen | decode")
elseif haskey(ENV, "LINK_DIR")                       # jx/trace_equiv.jl with PW_TESTS=analog/link_cosim.jl: both chips'
    transmit(); decode_link(ENV["LINK_DIR"]) || error("the link does not decode")     # traces go to the Verilog
end
