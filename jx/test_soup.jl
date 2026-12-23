# SoupBinTCP framing on ProtoWeave, in software: soupbin_rx (framer, heartbeat absorber, silence watchdog) and
# soupbin_tx (packets from the host, client heartbeat from the chip). Compiled from a spec, loaded through the
# bit-level host SPI port of the golden model. The packets here are built byte by byte from the SoupBinTCP 4.x
# specification (soupp below), not with the PWC helpers; the byte source and the line receiver are the transports
# of jx/peers_finance.jl. The real intervals are 1 s and 15 s; the tests use milliseconds (same program, other counts)
# and one test compiles the real values.
#   julia --project=<env with JSON> jx/test_soup.jl
include(joinpath(@__DIR__, "pw_sim.jl"))
include(joinpath(@__DIR__, "peers.jl"))
include(joinpath(@__DIR__, "pwc", "ProtoWeaveCompiler.jl"))
using .PWC
include(joinpath(@__DIR__, "peers_generic.jl"))
include(joinpath(@__DIR__, "peers_finance.jl"))
using Test, Random

const CLK = 50e6
spec(chans...) = Dict("clock_hz" => CLK, "channels" => collect(chans))
ch(name, proto, pins; kw...) = merge(Dict{String,Any}("name" => name, "protocol" => proto, "pins" => pins),
                                     Dict{String,Any}(string(k) => v for (k, v) in kw))
const RXP = Dict("data" => "uio0", "req" => "ui0", "ack" => "uo0", "alive" => "uo3")
const TXP = Dict("clk" => "uo1", "data" => "uo2", "frame" => "uo6")
const D0, REQ, ACK, SOP, ALIVE = 0, 16, 8, 17, 11
function chip(sp; peers=())
    img = compile_spec(sp)
    sim = PWSim()
    for p in peers; push!(sim.peers, p); end
    run!(sim, 8)
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    return sim, img
end
function drain!(sim, f, sm, rng; hold=0, maxc=30_000_000)
    got = UInt32[]; quiet = 0
    while sim.cyc < maxc
        if sim.cyc >= hold
            st = fstat(sim, sm); st.rx > 0 && append!(got, hpop!(sim, sm, st.rx))
            quiet = (feed_idle(f) && st.rx == 0) ? quiet + 1 : 0
            quiet >= 3 && break
        end
        run!(sim, rand(rng, 100:1500))
    end
    return got
end
"SoupBinTCP packet: two-byte big-endian length (type + payload), type, payload."
soupp(t::Char, payload=UInt8[]) = vcat(UInt8[(length(payload) + 1) >> 8, (length(payload) + 1) & 0xff, UInt8(t)], payload)
ascii(s) = collect(codeunits(s))

@testset "SoupBinTCP in software" begin
    @testset "the example spec compiles (examples/protocols/soupbin.json)" begin
        g = compile_spec(load_spec(joinpath(@__DIR__, "..", "examples", "protocols", "soupbin.json")))
        @test isempty(g.warnings) && length(g.programs) == 2
    end
    @testset "soupbin_rx: packets framed, server heartbeats absorbed" begin
        rng = MersenneTwister(1)
        f = MoldFeed(D0, REQ, ACK, SOP; rng=rng)
        sim, img = chip(spec(ch("in", "soupbin_rx", RXP; silence_ms=0)); peers=(f,))
        pk = Any[('A', ascii(lpad("SESS01", 10) * lpad("1", 20)))]
        for k in 1:40
            r = rand(rng, 1:10)
            push!(pk, r <= 3 ? ('H', UInt8[]) : r <= 8 ? ('S', rand(rng, UInt8, rand(rng, (0, 1, 2, 11, 36, 40, 300)))) :
                      r == 9 ? ('U', rand(rng, UInt8, rand(rng, 1:60))) : ('+', ascii("debug text $k")))
        end
        push!(pk, ('Z', UInt8[]))
        for (t, b) in pk; mold_send!(f, soupp(t, b)); end
        ev, rest = PWC.soupbin_rx_decode(drain!(sim, f, 0, rng; hold=300_000))            # the FIFO fills before the host reads
        want = [(t, b) for (t, b) in pk if t != 'H']
        @test isempty(rest) && f.violations == 0 && f.sent == sum(length(b) + 3 for (_, b) in pk)
        @test [(e.kind, e.type, e.length, e.payload) for e in ev] == [(:packet, t, length(b), b) for (t, b) in want]
        acc = PWC.soup_login_accepted(ev[1].payload)
        @test acc.session == "SESS01" && acc.sequence == 1
        @test pin_level(sim, ALIVE)
    end

    @testset "soupbin_rx: type filter, payload head, heartbeats on request, a length of 0" begin
        rng = MersenneTwister(2)
        f = MoldFeed(D0, REQ, ACK, SOP)
        sim, img = chip(spec(ch("in", "soupbin_rx", RXP; silence_ms=0, types=["S", "Z"], head=4)); peers=(f,))
        pk = [('A', rand(rng, UInt8, 30)), ('S', rand(rng, UInt8, 36)), ('H', UInt8[]), ('U', rand(rng, UInt8, 9)),
              ('S', UInt8[1, 2]), ('S', rand(rng, UInt8, 4)), ('Z', UInt8[])]
        for (t, b) in pk; mold_send!(f, soupp(t, b)); end
        ev, rest = PWC.soupbin_rx_decode(drain!(sim, f, 0, rng); head=4)
        @test isempty(rest)
        @test [(e.type, e.length, e.payload) for e in ev] ==
              [(t, length(b), b[1:min(end, 4)]) for (t, b) in pk if t in ('S', 'Z')]

        f = MoldFeed(D0, REQ, ACK, SOP)
        sim, img = chip(spec(ch("in", "soupbin_rx", RXP; silence_ms=0, heartbeats=true)); peers=(f,))
        mold_send!(f, soupp('H')); mold_send!(f, UInt8[0, 0]); mold_send!(f, soupp('S', UInt8[7, 8, 9]))
        ev, rest = PWC.soupbin_rx_decode(drain!(sim, f, 0, rng))
        @test [(e.kind, e.type, e.payload) for e in ev] == [(:packet, 'H', UInt8[]), (:framing, '\0', UInt8[]), (:packet, 'S', UInt8[7, 8, 9])]
    end

    @testset "soupbin_rx: silence is reported, alive follows" begin
        rng = MersenneTwister(3)
        f = MoldFeed(D0, REQ, ACK, SOP)
        sim, img = chip(spec(ch("in", "soupbin_rx", RXP; silence_ms=2.0)); peers=(f,))          # 100 000 clocks
        @test !pin_level(sim, ALIVE)
        mold_send!(f, soupp('S', UInt8[1, 2, 3])); w = drain!(sim, f, 0, rng); t0 = sim.cyc
        @test pin_level(sim, ALIVE) && length(PWC.soupbin_rx_decode(w)[1]) == 1
        for _ in 1:5                                                                          # heartbeats keep it alive
            run!(sim, 60_000); mold_send!(f, soupp('H')); w = drain!(sim, f, 0, rng)
            @test isempty(w) && pin_level(sim, ALIVE)
        end
        t0 = sim.cyc; w = UInt32[]
        while isempty(w) && sim.cyc - t0 < 400_000
            run!(sim, 1000); st = fstat(sim, 0); st.rx > 0 && append!(w, hpop!(sim, 0, st.rx))
        end
        @test w == [0x8006] && !pin_level(sim, ALIVE) && 90_000 <= sim.cyc - t0 <= 115_000
        run!(sim, 210_000); st = fstat(sim, 0)
        @test st.rx == 2 && hpop!(sim, 0, 2) == [0x8006, 0x8006]                                # once per period of silence
        mold_send!(f, soupp('S', UInt8[4])); ev, _ = PWC.soupbin_rx_decode(drain!(sim, f, 0, rng))
        @test pin_level(sim, ALIVE) && [(e.type, e.payload) for e in ev] == [('S', UInt8[4])]
        g = compile_spec(spec(ch("in", "soupbin_rx", RXP)))                                     # the real 15 s
        @test any(n -> occursin("silence after 1500", n), g.channels[1]["notes"])
    end

    @testset "soupbin_tx: host packets on the line; the chip sends the client heartbeat" begin
        sim, img = chip(spec(ch("out", "soupbin_tx", TXP; heartbeat_ms=2.0)))                 # 100 000 clocks
        rx = SoupRx(9, 10, 1, 14); push!(sim.peers, rx)
        login = PWC.soup_login_request("USER01", "secret"; session="", sequence=1)
        @test length(login) == 49 && login[1:3] == UInt8[0, 47, UInt8('L')] &&
              String(login[4:9]) == "USER01" && String(login[10:19]) == "secret    " && String(login[20:29]) == " "^10 &&
              String(login[30:49]) == lpad("1", 20)
        pk = [login, PWC.soup_packet('U', rand(MersenneTwister(4), UInt8, 49)), PWC.soup_packet('O')]
        q = reduce(vcat, [PWC.soup_tx_words(x) for x in pk])
        while !isempty(q)
            k = min(4 - fstat(sim, 0).tx, length(q)); k > 0 && (hpush!(sim, 0, q[1:k]); deleteat!(q, 1:k))
            run!(sim, 300)
        end
        run!(sim, 20_000)
        @test rx.frames == pk && all(x -> soup_parse(x) !== nothing, rx.frames) && rx.rises_outside == 0
        n0 = length(rx.frames); run!(sim, 520_000)                                             # the host is silent
        hb = rx.frames[n0+1:end]
        @test length(hb) == 5 && all(==(UInt8[0, 1, UInt8('R')]), hb)
        d = diff(rx.t_start[n0+1:end]); @test all(x -> abs(x - 100_000) < 2000, d)               # 2 ms apart, within 2 %
        @test abs(rx.t_start[n0+1] - rx.t_end[n0] - 100_000) < 2000                              # counted from the last packet
        # a packet restarts the interval
        run!(sim, 60_000 - (sim.cyc - rx.t_start[end])); hpush!(sim, 0, PWC.soup_tx_words(PWC.soup_packet('U', UInt8[1])))
        n1 = length(rx.frames); run!(sim, 80_000)
        @test length(rx.frames) == n1 + 1 && rx.frames[end] == UInt8[0, 2, UInt8('U'), 1]
        run!(sim, 40_000); @test length(rx.frames) == n1 + 2 && rx.frames[end] == UInt8[0, 1, UInt8('R')]
        g = compile_spec(spec(ch("out", "soupbin_tx", TXP)))                                    # the real 1 s
        @test any(n -> occursin("client heartbeat after 1000", n), g.channels[1]["notes"])
        sim, img = chip(spec(ch("out", "soupbin_tx", TXP; heartbeat_ms=0)))
        rx = SoupRx(9, 10, 1, 14); push!(sim.peers, rx); run!(sim, 300_000)
        @test isempty(rx.frames)
        hpush!(sim, 0, PWC.soup_tx_words(PWC.soup_packet('R'))); run!(sim, 20_000)
        @test rx.frames == [UInt8[0, 1, UInt8('R')]]
    end

    @testset "a session on one chip: login out, accepted and sequenced data in, heartbeats both ways" begin
        rng = MersenneTwister(5)
        f = MoldFeed(D0, REQ, ACK, SOP)
        sim, img = chip(spec(ch("in", "soupbin_rx", RXP; silence_ms=6.0), ch("out", "soupbin_tx", TXP; heartbeat_ms=2.0)); peers=(f,))
        rx = SoupRx(9, 10, 1, 14); push!(sim.peers, rx)
        smi, smo = sm_of(img, "in", "rx"), sm_of(img, "out", "tx")
        q = PWC.soup_tx_words(PWC.soup_login_request("USER01", "secret"))
        while !isempty(q)
            k = min(4 - fstat(sim, smo).tx, length(q)); k > 0 && (hpush!(sim, smo, q[1:k]); deleteat!(q, 1:k)); run!(sim, 300)
        end
        mold_send!(f, soupp('A', ascii(lpad("S1", 10) * lpad("1", 20))))
        msgs = [itch_msg(rng, 'A') for _ in 1:6]
        for m in msgs; mold_send!(f, soupp('S', m)); mold_send!(f, soupp('H')); end
        ev, rest = PWC.soupbin_rx_decode(drain!(sim, f, smi, rng))
        @test isempty(rest) && [e.type for e in ev] == vcat('A', fill('S', 6)) && [e.payload for e in ev[2:end]] == msgs
        run!(sim, 220_000)
        @test soup_parse(rx.frames[1])[1] == 'L'
        @test count(==(UInt8[0, 1, UInt8('R')]), rx.frames) >= 2
        @test pin_level(sim, ALIVE)
        run!(sim, 230_000); st = fstat(sim, smi)
        @test st.rx >= 1 && hpop!(sim, smi, 1) == [0x8006] && !pin_level(sim, ALIVE)             # the server went quiet
    end
end
