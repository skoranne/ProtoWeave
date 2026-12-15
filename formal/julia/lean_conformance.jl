# Lean model <-> Julia golden model conformance, and the Lean theorems' trace predicates on the golden model.
#
#   (cd formal/lean && lake exe pwtrace > /tmp/lean_traces.txt)
#   julia --project=<env with JSON> formal/julia/lean_conformance.jl /tmp/lean_traces.txt
#
# Part 1 (tick-exact conformance): the same assembled programs (tools/pwasm.py) and inputs run in jx/pw_sim.jl with
#   CLKDIV = 1.0 (the Lean abstraction: one SM tick per barrel slot, 4 clocks). The SM is loaded, the TX FIFO filled
#   and then the SM started, as Lean's `initState`. After every SM0 step the pads / uio lines are sampled and
#   compared with the Lean trace, tick by tick (the first SM0 slot after the start is the fetch of pc 0; Lean's tick
#   0 is the step after it).
# Part 2 (properties at the real clock dividers, random inputs): the predicates of ProtoWeave/Props.lean, written on
#   clock-level traces, on the programs as shipped (uart_tx clkdiv 13.5625, spi_ctrl 2, i2c_ctrl 17.86), with random
#   bytes and multi-byte transfers. With PW_RECORD=1 every run is also recorded for formal/julia/replay_rtl.jl, which
#   replays the traces on the RTL (and optionally a gate-level netlist).
using Test, Random
include(joinpath(@__DIR__, "..", "..", "jx", "pw_sim.jl"))

const ROOT = joinpath(@__DIR__, "..", "..")
prog(name; defs=Dict{String,Int}()) = assemble(joinpath(ROOT, "programs", name * ".pws"); defs=defs)

bitv(x, k) = ((x >> k) & 1) == 1
s01(v) = join(b ? '1' : '0' for b in v)

# ------------------------------------------------------------------------------------------------ peers (as in Lean)
"SPI mode-0 target: MISO = ui1, MSB first, next bit after each falling SCK while CS (uo3) is low."
mutable struct SpiT; m::Int; k::Int; sck0::Bool; end
function (p::SpiT)(sim)
    u = Int(uo(sim))
    sck = bitv(u, 1); cs = bitv(u, 3)
    if cs
        p.k = 0
    elseif p.sck0 && !sck
        p.k += 1
    end
    p.sck0 = sck
    v = bitv(p.m, 7 - p.k % 8)
    sim.peer_ui = (sim.peer_ui & ~0x02) | (v ? 0x02 : 0x00)
end

"I2C target: pulls SDA (uio0) low after the 9k-th falling SCL edge since START (the ACK clock); no stretching.
Like the Lean peer it watches the resolved lines, its own pull-down included."
mutable struct I2cT; k::Int; scl0::Bool; sda0::Bool; end
function (p::I2cT)(sim)
    line = Int(sim.line)
    scl = bitv(line, 1); sda = bitv(line, 0)
    if p.scl0 && scl && p.sda0 && !sda
        p.k = 0
    elseif p.scl0 && !scl
        p.k += 1
    end
    p.scl0 = scl; p.sda0 = sda
    sim.peer_drv = (sim.peer_drv & ~0x01) | ((p.k > 0 && p.k % 9 == 0) ? 0x01 : 0x00)
end

# ------------------------------------------------------------------------------------------------ tick sampling
"""Tick recorder, run as the last peer in every clock: in a clock where SM0 is at the head and running, it steps;
in the next clock (after the other peers have reacted to the new pins) the recorder stores the uo pads and the
resolved uio lines, which is Lean's observation after that tick. The SM starts while the host's CTRL write is still
being clocked in, so the recorder must run during that write too. `skip` drops the first head slot after the start
(the instruction fetch of pc 0; see docs/FORMAL.md)."""
mutable struct TickRec; obs::Vector{Tuple{Int,Int}}; pend::Bool; skip::Int; end
function (r::TickRec)(sim)
    if r.pend
        push!(r.obs, (Int(uo(sim)) & 0x7f, Int(resolve!(sim))))
        r.pend = false
    end
    if sim.s.slot == 0x00 && sim.s.sm[1].en
        r.skip > 0 ? (r.skip -= 1) : (r.pend = true)
    end
end
const SKIP_FIRST = Ref(1)

"Load `p` on SM0 with CLKDIV 1.0, push `tx`, start it; return the observations after each of `n` SM0 steps."
function run_ticks(p, tx, n; peers=Any[])
    sim = PWSim()
    q = deepcopy(p); q["regs"]["clkdiv"] = 1 << 16
    load!(sim, q, 0; start=false)
    hpush!(sim, 0, tx)
    rec = TickRec(Tuple{Int,Int}[], false, SKIP_FIRST[])
    append!(sim.peers, peers); push!(sim.peers, rec)
    hwrite!(sim, sm_addr(0, R_CTRL), [UInt32(0x1)])
    while length(rec.obs) < n
        cycle!(sim)
    end
    return rec.obs[1:n], sim
end

# ------------------------------------------------------------------------------------------------ part 1
function conformance(path; limit=typemax(Int))
    lines = readlines(path)
    if limit < typemax(Int)                         # the first `limit` cases of each protocol
        lines = vcat([filter(l -> startswith(l, k * " "), lines)[1:limit] for k in ("uart", "spi", "i2c")]...)
    end
    up = prog("uart_tx"); sp = prog("spi_ctrl"; defs=Dict("CPOL" => 0, "CPHA" => 0)); ip = prog("i2c_ctrl")
    nu = ns = ni = 0
    bad = String[]
    for l in lines
        f = split(l)
        if f[1] == "uart"
            b = parse(Int, f[2]); want = f[3]
            obs, _ = run_ticks(up, [b], length(want))
            got = s01(bitv(o[1], 0) for o in obs)
            got == want ? (nu += 1) : push!(bad, "uart $b\n  lean  $want\n  julia $got")
        elseif f[1] == "spi"
            b = parse(Int, f[2]); m = parse(Int, f[3]); rx = parse(Int, f[7])
            obs, sim = run_ticks(sp, [0, b], length(f[4]); peers=Any[SpiT(m, 0, false)])
            got = (s01(bitv(o[1], 1) for o in obs), s01(bitv(o[1], 2) for o in obs), s01(bitv(o[1], 3) for o in obs))
            jrx = fstat(sim, 0).rx == 1 ? Int(hpop!(sim, 0, 1)[1]) : 65535
            (got == (f[4], f[5], f[6]) && jrx == rx) ? (ns += 1) :
                push!(bad, "spi $b $m\n  lean  $(f[4]) $(f[5]) $(f[6]) $rx\n  julia $(got[1]) $(got[2]) $(got[3]) $jrx")
        elseif f[1] == "i2c"
            b = parse(Int, f[2]); rx = parse(Int, f[5])
            obs, sim = run_ticks(ip, [(b << 8) | 3], length(f[3]); peers=Any[I2cT(0, true, true)])
            got = (s01(bitv(o[2], 0) for o in obs), s01(bitv(o[2], 1) for o in obs))
            jrx = fstat(sim, 0).rx == 1 ? Int(hpop!(sim, 0, 1)[1]) : 65535
            (got == (f[3], f[4]) && jrx == rx) ? (ni += 1) :
                push!(bad, "i2c $b\n  lean  $(f[3]) $(f[4]) $rx\n  julia $(got[1]) $(got[2]) $jrx")
        end
    end
    return nu, ns, ni, bad
end

# ------------------------------------------------------------------------------------------------ part 2 predicates
"Records the pads and uio lines every clock, host SPI transactions included (a peer runs in every clock)."
struct Rec; tr::Vector{Tuple{Int,Int}}; end
(r::Rec)(sim) = push!(r.tr, (Int(uo(sim)) & 0x7f, Int(sim.line)))

"UART decode on a clock-level trace, bit period T clocks: all frames (start low mid-bit, stop high mid-bit)."
function uart_decode_all(w::Vector{Bool}, T)
    out = Int[]; t = 2
    while t <= length(w)
        if w[t-1] && !w[t]
            s = t
            at(k) = w[min(length(w), s + round(Int, k * T + T / 2))]
            at(0) && return nothing
            at(9) || return nothing
            push!(out, sum(at(k + 1) ? 1 << k : 0 for k in 0:7))
            t = s + round(Int, 9.5 * T)
        else
            t += 1
        end
    end
    return out
end

rising(v) = [t for t in 2:length(v) if v[t] && !v[t-1]]

"spiMode0Ok on a clock-level trace for a multi-byte transaction (bytes `bs` out, `ms` in)."
function spi_ok(tr, rxw, bs, ms)
    sck = [bitv(o[1], 1) for o in tr]; mosi = [bitv(o[1], 2) for o in tr]; cs = [bitv(o[1], 3) for o in tr]
    n = length(tr)
    falls = count(t -> cs[t-1] && !cs[t], 2:n)
    ok = cs[1] && cs[end] && falls == 1
    ok &= all(t -> !cs[t] || !sck[t], 1:n)
    e = rising(sck)
    ok &= length(e) == 8 * length(bs)
    ok &= all(t -> mosi[t] == mosi[t+1] || !sck[t+1], 1:n-1)
    ok &= all(k -> mosi[e[k+1]] == bitv(bs[k ÷ 8 + 1], 7 - k % 8), 0:8*length(bs)-1)
    ok &= rxw == ms
    return ok
end

"i2cWriteOk on a clock-level trace, one write of byte b with START and STOP."
function i2c_ok(tr, rxw, b)
    sda = [bitv(o[2], 0) for o in tr]; scl = [bitv(o[2], 1) for o in tr]
    n = length(tr)
    chg = [t for t in 1:n-1 if scl[t] && scl[t+1] && sda[t] != sda[t+1]]
    e = rising(scl)
    return length(chg) == 2 && sda[chg[1]] && !sda[chg[2]] && length(e) == 10 &&
           all(k -> sda[e[k+1]] == bitv(b, 7 - k), 0:7) && rxw == [0] && sda[end] && scl[end]
end

function properties(; seed=7, nuart=40, nspi=24, ni2c=6)
    rng = MersenneTwister(seed)
    res = Dict{String,Tuple{Int,Int}}()
    # UART at the shipped divider (13.5625 -> 8 ticks x 13.5625 x 4 clocks = 434 clocks per bit): a stream of bytes
    up = prog("uart_tx")
    bs = rand(rng, 0:255, nuart)
    sim = PWSim(); r = Rec(Tuple{Int,Int}[]); push!(sim.peers, r)
    load!(sim, up, 0); hpush!(sim, 0, bs[1:4]); k = 5
    while k <= length(bs)
        run!(sim, 4000)
        if fstat(sim, 0).tx < 4
            hpush!(sim, 0, [bs[k]]); k += 1
        end
    end
    run!(sim, 100_000)
    w = [bitv(o[1], 0) for o in r.tr]
    res["uart_tx stream"] = (uart_decode_all(w, 434) == bs ? 1 : 0, 1)
    # SPI mode 0 at clkdiv 2, random 1-4 byte transactions against the target model
    sp = prog("spi_ctrl"; defs=Dict("CPOL" => 0, "CPHA" => 0))
    good = 0
    for _ in 1:nspi
        nb = rand(rng, 1:4); bs = rand(rng, 0:255, nb); ms = rand(rng, 0:255, nb)
        sim = PWSim(); r = Rec(Tuple{Int,Int}[])
        load!(sim, sp, 0; start=false); hpush!(sim, 0, [nb - 1; bs[1:min(3, nb)]])
        push!(sim.peers, r); push!(sim.peers, SpiTm(ms, 0, false))     # record from the loaded pin state on
        hwrite!(sim, sm_addr(0, R_CTRL), [UInt32(1)])
        rxw = Int[]; sent = min(3, nb)
        for _ in 1:40
            run!(sim, 200)
            st = fstat(sim, 0)
            st.rx > 0 && append!(rxw, Int.(hpop!(sim, 0, st.rx)) .& 0xff)
            if sent < nb && st.tx < 4
                hpush!(sim, 0, [bs[sent+1]]); sent += 1
            end
        end
        good += spi_ok(r.tr, rxw, bs, ms)
    end
    res["spi mode 0, 1-4 bytes"] = (good, nspi)
    # I2C write with START and STOP at the shipped clkdiv 17.86, random bytes
    ip = prog("i2c_ctrl")
    good = 0
    for _ in 1:ni2c
        b = rand(rng, 0:255)
        sim = PWSim(); r = Rec(Tuple{Int,Int}[])
        load!(sim, ip, 0; start=false)
        push!(sim.peers, r); push!(sim.peers, I2cT(0, true, true))
        hwrite!(sim, sm_addr(0, R_CTRL), [UInt32(1)])
        hpush!(sim, 0, [(b << 8) | 3])
        run!(sim, 30000)
        st = fstat(sim, 0)
        rxw = st.rx > 0 ? Int.(hpop!(sim, 0, st.rx)) : Int[]
        good += i2c_ok(r.tr, rxw, b)
    end
    res["i2c write + ack"] = (good, ni2c)
    return res
end

"SPI target for several bytes: byte j of `ms` for the j-th group of 8 SCK falls."
mutable struct SpiTm; ms::Vector{Int}; k::Int; sck0::Bool; end
function (p::SpiTm)(sim)
    u = Int(uo(sim)); sck = bitv(u, 1); cs = bitv(u, 3)
    if cs
        p.k = 0
    elseif p.sck0 && !sck
        p.k += 1
    end
    p.sck0 = sck
    j = min(p.k ÷ 8 + 1, length(p.ms))
    v = bitv(p.ms[j], 7 - p.k % 8)
    sim.peer_ui = (sim.peer_ui & ~0x02) | (v ? 0x02 : 0x00)
end

if abspath(PROGRAM_FILE) == abspath(@__FILE__)
    path = length(ARGS) > 0 ? ARGS[1] : joinpath(ROOT, "formal", "lean_traces.txt")
    @testset "Lean model vs golden model" begin
        t = @elapsed (nu, ns, ni, bad) = conformance(path)
        for b in bad[1:min(3, end)]; println(b); end
        println("conformance: uart $nu/256  spi $ns/256  i2c $ni/256  ($(round(t, digits=1)) s)")
        @test isempty(bad)
        @test (nu, ns, ni) == (256, 256, 256)
    end
    @testset "Lean properties on the golden model (real dividers, random inputs)" begin
        t = @elapsed res = properties()
        for (k, (g, n)) in sort(collect(res)); println("  $k: $g/$n"); @test g == n; end
        println("properties: $(round(t, digits=1)) s")
    end
end
