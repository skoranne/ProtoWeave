# Financial protocols on ProtoWeave: ITCH 5.0 over MoldUDP64 (receive, filter, sequence check) and OUCH 4.2 over
# SoupBinTCP (transmit with a pre-trade risk gate). Every channel is compiled from a spec by the protocol compiler,
# loaded through the bit-level host SPI port of the golden model, and checked against independent peers written
# from the NASDAQ specifications (jx/peers_finance.jl).
#   julia --project=<env with JSON> jx/test_finance.jl
include(joinpath(@__DIR__, "pw_sim.jl"))
include(joinpath(@__DIR__, "peers.jl"))
include(joinpath(@__DIR__, "pwc", "ProtoWeaveCompiler.jl"))
using .PWC
include(joinpath(@__DIR__, "peers_generic.jl"))
include(joinpath(@__DIR__, "peers_finance.jl"))
using Test, Random, JSON

const CLK = 50e6
const ROOT = normpath(joinpath(@__DIR__, ".."))
spec(chans...) = Dict("clock_hz" => CLK, "channels" => collect(chans))
ch(name, proto, pins; kw...) = merge(Dict{String,Any}("name" => name, "protocol" => proto, "pins" => pins),
                                     Dict{String,Any}(string(k) => v for (k, v) in kw))
const FEED = Dict("data" => "uio0", "req" => "ui0", "ack" => "uo0", "sop" => "ui1", "gap" => "v0")
const D0, REQ, ACK, SOP, GAPPIN = 0, 16, 8, 17, 24

"Program a fresh chip; the peers are attached before the image is loaded (REQ low from the start)."
function chip(sp; peers=())
    img = compile_spec(sp)
    sim = PWSim()
    for p in peers; push!(sim.peers, p); end
    run!(sim, 8)
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    return sim, img
end
itch(; feedkw=(), kw...) = begin
    f = MoldFeed(D0, REQ, ACK, SOP; feedkw...)
    sim, img = chip(spec(ch("feed", "itch_moldudp64_rx", FEED; kw...)); peers=(f,))
    sim, img, f
end

"Let the feed run; the host pops the RX FIFO at random times (each poll is an SPI FSTAT read and an RX read). Stops
when the feed is idle and the FIFO stays empty. `hold`: no host reads before this cycle (back-pressure)."
function itch_run!(sim, f, rng; hold=0, step=(100, 1500), maxc=20_000_000)
    got = UInt32[]; quiet = 0
    while sim.cyc < maxc
        if sim.cyc >= hold
            st = fstat(sim, 0); st.rx > 0 && append!(got, hpop!(sim, 0, st.rx))
            quiet = (feed_idle(f) && st.rx == 0) ? quiet + 1 : 0
            quiet >= 3 && break
        end
        run!(sim, rand(rng, step[1]:step[2]))
    end
    return got
end
evs(words) = (e = PWC.itch_decode(words); @test isempty(e[2]); e[1])

"Realistic traffic: every ITCH message type, several Stock Locates (below and above 8192), odd and even lengths."
function traffic(rng, npk; seq=1, locs=[1, 2, 13, 300, 8000, 8191, 8192, 8200, 9000, 0xfffe], maxn=6)
    types = sort(collect(keys(ITCH_LEN)))
    pk = Any[]
    for _ in 1:npk
        n = rand(rng, 1:maxn)
        msgs = [itch_msg(rng, rand(rng, types); locate=rand(rng, locs)) for _ in 1:n]
        push!(pk, (seq, n, msgs)); seq += n
    end
    return pk, seq
end
send!(f, pk; session="NASDAQ0001") = for (s, c, m) in pk; mold_send!(f, mold_packet(session, s, m; count=c)); end

# ------------------------------------------------------------------------------------------------- OUCH helpers
const OP = Dict("clk" => "uo1", "data" => "uo2", "frame" => "uo6")
"Push the orders (25 words each) and collect one result per order; the host serves both FIFOs."
function orders!(sim, sm, orders; maxc=4_000_000)
    q = reduce(vcat, [PWC.ouch_order_words(o) for o in orders]); res = UInt32[]; c0 = sim.cyc
    while (length(res) < length(orders)) && sim.cyc - c0 < maxc
        k = min(4 - fstat(sim, sm).tx, length(q)); k > 0 && (hpush!(sim, sm, q[1:k]); deleteat!(q, 1:k))
        (st = fstat(sim, sm)).rx > 0 && append!(res, hpop!(sim, sm, st.rx))
        run!(sim, 200)
    end
    return Int.(res)
end
function ouch(pins=OP; w=1, active=0, kw...)
    sim, img = chip(spec(ch("orders", "ouch_soupbin_tx", pins; width=w, frame_active=active, kw...)))
    rx = SoupRx(pin_number(pins["clk"]), pin_number(pins["data"]), w, pin_number(pins["frame"]); active=active)
    push!(sim.peers, rx)
    return sim, img, rx
end
"Every byte of each frame on the line: SoupBinTCP length and type, then the 49-byte Enter Order as built."
function check_frames(rx, sent)
    @test length(rx.frames) == length(sent)
    for (fr, o) in zip(rx.frames, sent)
        s = soup_parse(fr)
        @test s !== nothing && s[1] == 'U'
        @test fr == vcat(UInt8[0x00, 0x32, UInt8('U')], o)
        s !== nothing && @test ouch_fields(s[2]) == ouch_fields(o)
    end
end
rand_order(rng, k; shares=rand(rng, 1:999_999)) =
    ouch_enter(token="PW$(lpad(k, 6, '0'))", side=rand(rng, ['B', 'S', 'T', 'E']), shares=shares,
               stock=rand(rng, ["AAPL", "MSFT", "NVDA", "QQQ", "ZVZZT"]), price=rand(rng, 1:2_000_000_000),
               tif=rand(rng, [0, 99_998, 99_999]), firm=rand(rng, ["PWVE", "ABCD"]), display=rand(rng, ['Y', 'N', 'A']),
               capacity=rand(rng, ['A', 'P', 'R']), minqty=rand(rng, 0:100), customer=rand(rng, ['R', 'N']))

@testset "finance protocols" begin

@testset "ITCH 5.0 layouts match the specification's message lengths" begin
    @test all(itch_layout_len(t) == n for (t, n) in ITCH_LEN)
    @test minimum(values(ITCH_LEN)) == 12 && maximum(values(ITCH_LEN)) == 50
    @test length(mold_packet("NASDAQ0001", 1, [zeros(UInt8, 12)])) == 20 + 2 + 12
    @test length(ouch_enter()) == 49 && ouch_fields(ouch_enter(shares=77)).shares == 77
end

@testset "compiler checks" begin
    bad(c) = @test_throws ErrorException compile_spec(spec(c))
    bad(ch("f", "itch_moldudp64_rx", merge(FEED, Dict("data" => "ui0"))))          # ui5-7 are the host port
    bad(ch("f", "itch_moldudp64_rx", FEED; locate_min=5))                          # range needs both ends
    bad(ch("f", "itch_moldudp64_rx", FEED; locates=[70000]))
    bad(ch("f", "itch_moldudp64_rx", merge(FEED, Dict("ack" => "uio3"))))          # ack on a data pin
    O = Dict("clk" => "uo1", "data" => "uo2", "frame" => "uo6")
    bad(ch("o", "ouch_soupbin_tx", O; width=3))
    bad(ch("o", "ouch_soupbin_tx", O; clk_hz=10e6))                                 # at most clock / 8
    bad(ch("o", "ouch_soupbin_tx", O; throttle_orders=3, throttle_window_us=100))   # needs tok / take pins
    img = compile_spec(spec(ch("f", "itch_moldudp64_rx", FEED; types="AFEXP", locates=[1, 300, 9000, 0xfffe]),
                            ch("o", "ouch_soupbin_tx", merge(O, Dict("tok" => "v2", "take" => "v3"));
                               width=4, throttle_orders=10, throttle_window_us=1000)))
    @test [(p["channel"], p["role"], p["sm"]) for p in img.programs] == [("f", "rx", 0), ("o", "tx", 1), ("o", "throttle", 2)]
    @test all(length(p["words"]) <= 256 for p in img.programs)
    ex = joinpath(ROOT, "examples", "protocols")
    @test compile_spec(load_spec(joinpath(ex, "finance.md"))).writes == compile_spec(load_spec(joinpath(ex, "finance.json"))).writes
    println("program sizes: ", join(["$(p["channel"])/$(p["role"]) $(length(p["words"]))" for p in img.programs], ", "))
end

# ------------------------------------------------------------------------------------------------- ITCH feed
@testset "ITCH feed: mixed traffic, filter on types and locates, sequence gap, min / max messages" begin
    rng = MersenneTwister(11)
    first = 0x1_FFFF_FFF0                                  # the low 32 bits wrap inside the session
    pk1, seq = traffic(rng, 6; seq=first)
    edge = (seq, 4, [itch_msg(rng, 'S'; locate=1), itch_msg(rng, 'I'; locate=1),     # 12 and 50 bytes
                     itch_msg(rng, 'W'; locate=9000), itch_msg(rng, 'O'; locate=300)])
    seq += 4
    odd = (seq, 4, [UInt8[], UInt8['A'], UInt8['A', 0x00], vcat(UInt8['A', 0x00, 0x01], rand(rng, UInt8, 97))])
    seq += 4                                                # MoldUDP64 blocks shorter than type + locate, and long
    hb = (seq, 0, Vector{UInt8}[])                          # heartbeat
    pk2, seq2 = traffic(rng, 5; seq=seq + 7)                # 7 messages lost upstream
    rew = (seq2 - 3, 2, [itch_msg(rng, 'A'; locate=300), itch_msg(rng, 'E'; locate=300)])   # a retransmission
    pk3, seq3 = traffic(rng, 3; seq=seq2 - 1)
    eos = (seq3, 0xffff, Vector{UInt8}[])
    pk = vcat(pk1, [edge, odd, hb], pk2, [rew], pk3, [eos])
    flt = (types="AFEXPCUDSIW", locates=[1, 300, 9000, 0xfffe], locate_min=8000, locate_max=8191)
    sim, img, f = itch(; feedkw=(react=1, rng=MersenneTwister(3)), first_seq=first & 0xffffffff, flt...)
    send!(f, pk)
    got = itch_run!(sim, f, rng)
    ref = itch_reference(pk; types=collect(flt.types), locates=flt.locates, range=(8000, 8191), first=first & 0xffffffff)
    ev = evs(got)
    @test ev == ref
    @test count(e -> e[1] == :gap, ev) == 2                 # the upstream loss and the rewind
    @test (:gap, UInt32((seq + 0) & 0xffffffff), UInt32((seq + 7) & 0xffffffff)) in ev
    @test ev[end] == (:eos, UInt32(seq3 & 0xffffffff))
    @test any(e -> e[1] == :msg && length(e[2]) == 50, ev) && any(e -> e[1] == :msg && length(e[2]) == 12, ev)
    @test any(e -> e[1] == :msg && length(e[2]) == 100, ev)
    @test pin_level(sim, GAPPIN)                            # sticky gap flag
    @test f.violations == 0
    nmsg = sum(p[2] == 0xffff ? 0 : length(p[3]) for p in pk)
    println("ITCH mixed: $(length(pk)) packets, $nmsg messages, $(f.sent) bytes, $(count(e -> e[1] == :msg, ev)) forwarded")
    # the host tool decodes the same words the same way
    tmp = tempname() * ".json"; write(tmp, JSON.json(Int.(got)))
    py = JSON.parse(read(`python3 $(joinpath(ROOT, "tools", "pwfin.py")) decode $tmp`, String))
    jl = [Any[string(e[1]), (x isa AbstractVector ? bytes2hex(x) : Int(x) for x in e[2:end])...] for e in ev]
    @test py == jl
end

@testset "ITCH filter all / none, no SOP pin, no flag pin" begin
    rng = MersenneTwister(5)
    pk, _ = traffic(rng, 6)
    pk[4] = (pk[4][1] + 2, pk[4][2], pk[4][3])              # a gap
    for (types, name) in (("all", "all"), ("Z", "none"))     # 'Z' is not an ITCH message type
        f = MoldFeed(D0, REQ, ACK, SOP)
        sim, img = chip(spec(ch("feed", "itch_moldudp64_rx", Dict("data" => "uio0", "req" => "ui0", "ack" => "uo0");
                                types=types)); peers=(f,))
        send!(f, pk)
        ev = evs(itch_run!(sim, f, rng))
        ref = itch_reference(pk; types=types == "all" ? Char[] : ['Z'])
        @test ev == ref
        name == "none" && @test all(e -> e[1] != :msg, ev) && count(e -> e[1] == :gap, ev) == 2
        name == "all" && @test count(e -> e[1] == :msg, ev) == sum(p[2] for p in pk)
        @test f.violations == 0
    end
end

@testset "ITCH back-pressure: the host does not read for 1.5 ms, nothing is lost" begin
    rng = MersenneTwister(7)
    pk, _ = traffic(rng, 8; maxn=8)
    sim, img, f = itch()                                    # everything forwarded
    send!(f, pk)
    total = sum(length(mold_packet("NASDAQ0001", p[1], p[3])) for p in pk)
    run!(sim, 75_000)
    @test f.sent < total                                    # the feed is held by the handshake ...
    @test fstat(sim, 0).rx == 4                             # ... while the RX FIFO is full
    stalled = f.sent; run!(sim, 20_000); @test f.sent == stalled
    ev = evs(itch_run!(sim, f, rng))
    @test ev == itch_reference(pk)
    @test f.sent == total && f.violations == 0
end

@testset "ITCH resynchronisation on SOP" begin
    rng = MersenneTwister(9)
    pk, seq = traffic(rng, 2)
    sim, img, f = itch(; types="all")
    send!(f, pk[1:1])
    mold_send!(f, rand(rng, UInt8, 37); sop=false)          # stray bytes between packets
    send!(f, pk[2:2])
    ev = evs(itch_run!(sim, f, rng))
    ref = itch_reference(pk)
    @test ev == vcat(ref[1:pk[1][2]], [(:framing,)], ref[pk[1][2]+1:end])
    @test f.violations == 0
end

@testset "ITCH throughput at 50 MHz" begin
    rng = MersenneTwister(13)
    pk, _ = traffic(rng, 40; maxn=10)
    nmsg = sum(p[2] for p in pk)
    res = Dict{String,Any}()
    for (types, label) in (("Z", "parse only (nothing forwarded)"), ("AE", "A and E forwarded"))
        sim, img, f = itch(; types=types)
        send!(f, pk)
        ev = evs(itch_run!(sim, f, rng; step=(100, 400)))
        @test ev == itch_reference(pk; types=collect(types))
        cyc = f.t_last - f.t_first
        cpb = cyc / (f.sent - 1)
        res[label] = (cpb, f.sent / cyc * CLK, nmsg / cyc * CLK, minimum(diff(f.bytecyc)))
        println("ITCH $label: $(f.sent) bytes, $nmsg messages in $cyc clocks: $(round(cpb, digits=2)) clocks/byte, ",
                "$(round(f.sent / cyc * CLK / 1e6, digits=3)) MB/s, $(round(nmsg / cyc * CLK / 1e3, digits=1)) k messages/s, ",
                "fastest byte $(minimum(diff(f.bytecyc))) clocks")
    end
    # a byte costs two handshake legs (ACK out, the source's REQ through the 2-FF synchroniser): at least 20 clocks
    @test res["parse only (nothing forwarded)"][4] >= 20
    @test res["parse only (nothing forwarded)"][1] < 28
    @test res["parse only (nothing forwarded)"][2] > 1.8e6
end

# ------------------------------------------------------------------------------------------------- OUCH
@testset "OUCH Enter Order on the line, width $w, frame active $a, $(f / 1e6) MHz" for (w, a, f) in
        ((1, 0, 6.25e6), (2, 0, 2.5e6), (4, 1, 6.25e6), (1, 0, 781_250))
    rng = MersenneTwister(w + a)
    sim, img, rx = ouch(merge(OP, Dict("data" => "uo2")); w=w, active=a, clk_hz=f)
    mon = PinMonitor([9]); push!(sim.peers, mon)
    os = [rand_order(rng, k) for k in 1:3]
    @test orders!(sim, 0, os) == [1, 1, 1]
    run!(sim, 2000)
    check_frames(rx, os)
    @test rx.rises_outside == 0
    rises = [c for (c, v) in mon.log if v == 1]
    @test minimum(diff(rises)) == round(Int, CLK / f)        # the beat period
    @test all(length(fr) == 52 for fr in rx.frames)
    println("OUCH width $w at $(f / 1e6) MHz: frames of $(join(rx.t_end .- rx.t_start, ", ")) clocks (paced by the host's SPI pushes)")
end

@testset "OUCH risk: max shares at and over the limit (16- and 32-bit limits), not an Enter Order" begin
    for lim in (1000, 100_000, 0xFFFF_FFFE)
        rng = MersenneTwister(lim % 97)
        sim, img, rx = ouch(merge(OP, Dict("flag" => "v1")); max_shares=lim)
        os = [rand_order(rng, 1; shares=lim), rand_order(rng, 2; shares=lim + 1), rand_order(rng, 3; shares=1),
              rand_order(rng, 4; shares=lim - 1), rand_order(rng, 5; shares=lim + 65536)]
        bad = copy(rand_order(rng, 6; shares=1)); bad[1] = UInt8('X')
        res = orders!(sim, 0, vcat(os, [bad]))
        @test res == [1, 2, 1, 1, lim + 65536 > 0xffffffff ? 1 : 2, 5]
        run!(sim, 2000)
        sent = [o for (o, r) in zip(os, res) if r == 1]
        check_frames(rx, sent)                              # rejected orders never reach the wire
        @test pin_level(sim, 25)                            # risk flag
    end
end

@testset "OUCH kill switch: latched by a risk reject (kill = flag)" begin
    rng = MersenneTwister(21)
    sim, img, rx = ouch(merge(OP, Dict("flag" => "v1", "kill" => "v1")); max_shares=500)
    os = [rand_order(rng, 1; shares=500), rand_order(rng, 2; shares=501), rand_order(rng, 3; shares=10)]
    @test orders!(sim, 0, os) == [1, 2, 4]
    run!(sim, 2000); check_frames(rx, os[1:1])
    # the host's own kill switch: a virtual pin written through PINOUT (read-modify-write)
    sim, img, rx = ouch(merge(OP, Dict("kill" => "v4")))
    hk!(on) = (v = hread!(sim, G_PINOUT)[1]; hwrite!(sim, G_PINOUT, [on ? v | (UInt32(1) << 28) : v & ~(UInt32(1) << 28)]))
    hk!(true);  @test orders!(sim, 0, os[3:3]) == [4]
    hk!(false); @test orders!(sim, 0, os[3:3]) == [1]
    run!(sim, 2000); check_frames(rx, os[3:3])
end

@testset "OUCH throttle: 2 orders per 4 ms window" begin
    rng = MersenneTwister(23)
    sim, img, rx = ouch(merge(OP, Dict("flag" => "v5", "tok" => "v2", "take" => "v3")); w=4,
                        throttle_orders=2, throttle_window_us=4000)
    t0 = sim.cyc                                            # the SMs started with the last image write
    mon = PinMonitor([26]); push!(sim.peers, mon)
    os = [rand_order(rng, k) for k in 1:5]
    @test orders!(sim, 0, os[1:3]) == [1, 1, 3]            # the third in the same window: rejected
    @test sim.cyc - t0 < 190_000
    @test pin_level(sim, 29)                                # risk flag
    run_until!(s -> pin_level(s, 26), sim, 400_000)         # TOK comes back at the next window
    tw = sim.cyc - t0
    println("throttle window: TOK back after $tw clocks (window 200000 clocks)")
    @test abs(tw - 200_000) < 1_500                         # within the SPI time of the last image write
    @test orders!(sim, 0, os[4:5]) == [1, 1]
    run!(sim, 2000)
    check_frames(rx, os[[1, 2, 4, 5]])
end

@testset "feed and orders on one chip: a sequence gap on the feed kills order entry" begin
    rng = MersenneTwister(31)
    f = MoldFeed(D0, REQ, ACK, SOP)
    sp = spec(ch("feed", "itch_moldudp64_rx", FEED; types="P"),
              ch("orders", "ouch_soupbin_tx", merge(OP, Dict("kill" => "v0")); width=4))
    sim, img = chip(sp; peers=(f,))
    rx = SoupRx(9, 10, 4, 14); push!(sim.peers, rx)
    fsm, osm = sm_of(img, "feed", "rx"), sm_of(img, "orders", "tx")
    pk, seq = traffic(rng, 2)
    send!(f, pk)
    @test evs(itch_run!(sim, f, rng)) == itch_reference(pk; types=['P'])
    @test !pin_level(sim, GAPPIN)
    o1 = rand_order(rng, 1)
    @test orders!(sim, osm, [o1]) == [1]
    send!(f, [(seq + 3, 1, [itch_msg(rng, 'P'; locate=7)])])    # 3 messages lost upstream
    ev = evs(itch_run!(sim, f, rng))
    @test ev[1] == (:gap, UInt32(seq), UInt32(seq + 3))
    @test pin_level(sim, GAPPIN)
    @test orders!(sim, osm, [rand_order(rng, 2)]) == [4]       # trading stops
    run!(sim, 2000); check_frames(rx, [o1])
end

@testset "host tool: tools/pwfin.py" begin
    @test success(`python3 $(joinpath(ROOT, "tools", "pwfin.py")) selftest`)
    o = ouch_enter(token="X1", side='S', shares=123456, stock="MSFT", price=4_200_000, tif=0, firm="ABCD", minqty=7)
    py = JSON.parse(read(`python3 $(joinpath(ROOT, "tools", "pwfin.py")) order --token X1 --side S --shares 123456 --stock MSFT --price 4200000 --tif 0 --firm ABCD --minqty 7`, String))
    @test UInt32.(py) == PWC.ouch_order_words(o)
end

end
