# FIX tag=value on ProtoWeave, in software: the receive gate (fix_rx), the transmit stamper (fix_tx) and the host
# session layer (PWC.FixSession). Compiled from a spec, loaded through the bit-level host SPI port of the golden
# model, checked against the independent wire-format model of jx/peers_fix.jl.
#   julia --project=<env with JSON> jx/test_fix.jl
include(joinpath(@__DIR__, "pw_sim.jl"))
include(joinpath(@__DIR__, "peers.jl"))
include(joinpath(@__DIR__, "pwc", "ProtoWeaveCompiler.jl"))
using .PWC
include(joinpath(@__DIR__, "peers_generic.jl"))
include(joinpath(@__DIR__, "peers_finance.jl"))       # MoldFeed (4-phase byte source), SoupRx (line receiver)
include(joinpath(@__DIR__, "peers_fix.jl"))
using Test, Random

const CLK = 50e6
spec(chans...) = Dict("clock_hz" => CLK, "channels" => collect(chans))
ch(name, proto, pins; kw...) = merge(Dict{String,Any}("name" => name, "protocol" => proto, "pins" => pins),
                                     Dict{String,Any}(string(k) => v for (k, v) in kw))
const RXP = Dict("data" => "uio0", "req" => "ui0", "ack" => "uo0", "sop" => "ui1")
const TXP = Dict("clk" => "uo1", "data" => "uo2", "frame" => "uo6")
const D0, REQ, ACK, SOP = 0, 16, 8, 17

function chip(sp; peers=())
    img = compile_spec(sp)
    sim = PWSim()
    for p in peers; push!(sim.peers, p); end
    run!(sim, 8)
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    return sim, img
end
"Let the feed run; the host pops the RX FIFO of `sm` at random times. `hold`: no host reads before this cycle."
function drain!(sim, f, sm, rng; hold=0, step=(100, 1500), maxc=30_000_000)
    got = UInt32[]; quiet = 0
    while sim.cyc < maxc
        if sim.cyc >= hold
            st = fstat(sim, sm); st.rx > 0 && append!(got, hpop!(sim, sm, st.rx))
            quiet = (feed_idle(f) && st.rx == 0) ? quiet + 1 : 0
            quiet >= 3 && break
        end
        run!(sim, rand(rng, step[1]:step[2]))
    end
    return got
end
"Send frames through fix_tx on `sm`; returns the result words (bytes sent per message)."
function send_frames!(sim, sm, frames; maxc=8_000_000)
    q = reduce(vcat, [PWC.fix_tx_words(f) for f in frames]; init=UInt32[]); res = UInt32[]; c0 = sim.cyc
    while length(res) < length(frames) && sim.cyc - c0 < maxc
        k = min(4 - fstat(sim, sm).tx, length(q)); k > 0 && (hpush!(sim, sm, q[1:k]); deleteat!(q, 1:k))
        (st = fstat(sim, sm)).rx > 0 && append!(res, hpop!(sim, sm, st.rx))
        run!(sim, 200)
    end
    return res
end
hdr(t, seq; snd="BROKER", tgt="PWEAVE") = Pair{Int,Any}[35 => t, 49 => snd, 56 => tgt, 34 => seq, 52 => "20270104-09:30:00.000"]
nos(seq; kw...) = fixp_build(vcat(hdr("D", seq), Pair{Int,Any}[11 => "ORD$(seq)", 55 => "IHP", 54 => 1, 38 => 1500, 40 => 2, 44 => "12.50"]); kw...)

@testset "FIX in software" begin
    @testset "the example spec compiles (examples/protocols/fix.json)" begin
        g = compile_spec(load_spec(joinpath(@__DIR__, "..", "examples", "protocols", "fix.json")))
        @test isempty(g.warnings) && length(g.programs) == 2
    end
    @testset "the peer's own format (specification example values)" begin
        m = fixp_build(Pair{Int,Any}[35 => "0", 49 => "A", 56 => "B", 34 => 1, 52 => "20270104-09:30:00.000"])
        wf, lok, cok, fs = fixp_check(m)
        @test wf && lok && cok && fixp_get(fs, 9) == string(length(m) - findfirst(==(0x01), m) - 4 - 3 - findnext(==(0x01), m, findfirst(==(0x01), m) + 1) + findfirst(==(0x01), m))
        @test !fixp_check(fixp_build(hdr("0", 1); ck_delta=1))[3] && !fixp_check(fixp_build(hdr("0", 1); len_delta=1))[2]
    end

    @testset "fix_rx: every message checked, type / sequence / chosen tags reported" begin
        rng = MersenneTwister(1)
        f = MoldFeed(D0, REQ, ACK, SOP; rng=rng)
        sim, img = chip(spec(ch("in", "fix_rx", RXP; extract=[112, 7, 16])); peers=(f,))
        msgs = Any[
            (fixp_build(vcat(hdr("A", 1), Pair{Int,Any}[98 => 0, 108 => 30])), (type="A", seq=1, ck=true, len=true)),
            (nos(2), (type="D", seq=2, ck=true, len=true)),
            (fixp_build(vcat(hdr("1", 3), Pair{Int,Any}[112 => "TEST-42"])), (type="1", seq=3, ck=true, len=true)),
            (nos(4; ck_delta=1), (type="D", seq=4, ck=false, len=true)),
            (nos(5; len_delta=-1), (type="D", seq=5, ck=true, len=false)),           # the sum covers the digits sent
            (nos(6; len_delta=2, ck_delta=-2), (type="D", seq=6, ck=false, len=false)),
            (fixp_build(vcat(hdr("AE", 70000), Pair{Int,Any}[571 => "TR1"])), (type="AE", seq=70000 % 65536, ck=true, len=true)),
            (fixp_build(vcat(hdr("2", 8), Pair{Int,Any}[7 => 5, 16 => 0])), (type="2", seq=8, ck=true, len=true)),
            (fixp_build(vcat(hdr("0", 9), Pair{Int,Any}[112 => ""])), (type="0", seq=9, ck=true, len=true)),
            (fixp_build(vcat(hdr("D", 65535), Pair{Int,Any}[58 => "x"^200])), (type="D", seq=65535, ck=true, len=true))]
        for (m, _) in msgs; mold_send!(f, m); end
        ev, rest = PWC.fix_rx_decode(drain!(sim, f, 0, rng))
        @test isempty(rest) && length(ev) == length(msgs) && f.violations == 0
        for ((m, want), e) in zip(msgs, ev)
            wf, lok, cok, fs = fixp_check(m)
            @test (e.msgtype, e.seq, e.checksum_ok, e.bodylength_ok) == (want.type, want.seq, want.ck, want.len)
            @test wf && (e.checksum_ok, e.bodylength_ok) == (cok, lok)         # the peer's checker agrees
            for t in (112, 7, 16)
                @test get(e.tags, t, nothing) == fixp_get(fs, t)
            end
        end
        @test ev[3].tags[112] == "TEST-42" && ev[8].tags == Dict(7 => "5", 16 => "0") && ev[9].tags[112] == ""
    end

    @testset "fix_rx: back-pressure loses nothing; random messages" begin
        rng = MersenneTwister(2)
        f = MoldFeed(D0, REQ, ACK, SOP; rng=rng)
        sim, img = chip(spec(ch("in", "fix_rx", RXP)); peers=(f,))
        types = ["0", "1", "2", "4", "5", "8", "A", "D", "F", "G", "AB", "BE"]
        msgs = Vector{UInt8}[]; want = Any[]
        for k in 1:60
            t = rand(rng, types); seq = rand(rng, 1:200_000)
            flds = vcat(hdr(t, seq), Pair{Int,Any}[rand(rng, 11:999) => String(rand(rng, UInt8.(collect('0':'z')), rand(rng, 0:24))) for _ in 1:rand(rng, 0:6)])
            bad = rand(rng, 0:5)
            m = fixp_build(flds; ck_delta=bad == 1 ? rand(rng, 1:255) : 0, len_delta=bad == 2 ? rand(rng, 1:9) : 0)
            push!(msgs, m); mold_send!(f, m); push!(want, (t, seq % 65536, bad != 1, bad != 2))
        end
        ev, rest = PWC.fix_rx_decode(drain!(sim, f, 0, rng; hold=600_000))     # the FIFO is full long before the host reads
        @test isempty(rest) && f.violations == 0
        @test [(e.msgtype, e.seq, e.checksum_ok, e.bodylength_ok) for e in ev] == want
        @test f.sent == sum(length, msgs)
    end

    @testset "fix_rx: a message cut short is reported at the next SOP" begin
        rng = MersenneTwister(3)
        f = MoldFeed(D0, REQ, ACK, SOP)
        sim, img = chip(spec(ch("in", "fix_rx", RXP)); peers=(f,))
        mold_send!(f, nos(1)); mold_send!(f, nos(2)[1:40]); mold_send!(f, nos(3)); mold_send!(f, nos(4))
        ev, rest = PWC.fix_rx_decode(drain!(sim, f, 0, rng))
        @test [(e.seq, e.cut, e.checksum_ok && e.bodylength_ok) for e in ev] == [(1, false, true), (3, true, true), (4, false, true)]
    end

    @testset "fix_tx: the trailer the chip appends is the one the specification asks for" begin
        sim, img = chip(spec(ch("out", "fix_tx", TXP)))
        rx = SoupRx(9, 10, 1, 14); push!(sim.peers, rx)        # attached after the pins are initialised
        s = PWC.FixSession("PWEAVE", "BROKER")
        frames = Vector{UInt8}[PWC.fix_send!(s, "0"), PWC.fix_send!(s, "D", [11 => "ORD1", 55 => "IHP", 54 => "1", 38 => "1500"]),
                               PWC.fix_frame([35 => "0", 58 => String(fill(UInt8('~'), 180))])]
        # sums that give each kind of digit: find bodies whose checksum is 0, 7, 99, 100, 255
        for target in (0, 7, 99, 100, 255)
            fr = first(fr for a in 'A':'z', b in 'A':'z' for fr in (PWC.fix_frame([35 => "0", 58 => string(a, b)]),) if mod(sum(Int, fr), 256) == target)
            push!(frames, fr)
        end
        res = send_frames!(sim, 0, frames)
        @test length(rx.frames) == length(frames) && rx.rises_outside == 0
        for (fr, got, r) in zip(frames, rx.frames, res)
            wf, lok, cok, fs = fixp_check(got)
            @test wf && lok && cok && got[1:length(fr)] == fr && length(got) == length(fr) + 7 && r == length(got)
        end
        @test [fixp_get(fixp_check(g)[4], 10) for g in rx.frames[4:8]] == ["000", "007", "099", "100", "255"]
    end

    @testset "session through the chip: Logon, TestRequest, a gap, ResendRequest, Logout" begin
        rng = MersenneTwister(5)
        f = MoldFeed(D0, REQ, ACK, SOP); rx = SoupRx(9, 10, 1, 14)
        sim, img = chip(spec(ch("in", "fix_rx", RXP; extract=[112, 7, 16, 36]), ch("out", "fix_tx", TXP)); peers=(f,))
        push!(sim.peers, rx)
        smi, smo = sm_of(img, "in", "rx"), sm_of(img, "out", "tx")
        s = PWC.FixSession("PWEAVE", "BROKER"; heartbeat_s=30)
        "The counterparty sends `m`; the chip checks it, the host session answers through the chip; returns the answers."
        function exchange(m)
            mold_send!(f, m)
            ev, rest = PWC.fix_rx_decode(drain!(sim, f, smi, rng)); @test isempty(rest)
            n0 = length(rx.frames)
            for e in ev, fr in PWC.fix_receive!(s, e)
                send_frames!(sim, smo, [fr])
            end
            out = [fixp_check(g) for g in rx.frames[n0+1:end]]
            @test all(o -> o[1] && o[2] && o[3], out)                           # every answer is a valid FIX message
            return [(fixp_get(o[4], 35), o[4]) for o in out]
        end
        a = exchange(fixp_build(vcat(hdr("A", 1), Pair{Int,Any}[98 => 0, 108 => 30])))
        @test [x[1] for x in a] == ["A"] && fixp_get(a[1][2], 34) == "1" && fixp_get(a[1][2], 108) == "30" && s.logged_on
        a = exchange(fixp_build(vcat(hdr("1", 2), Pair{Int,Any}[112 => "TEST-42"])))
        @test [x[1] for x in a] == ["0"] && fixp_get(a[1][2], 112) == "TEST-42" && fixp_get(a[1][2], 34) == "2"
        @test isempty(exchange(nos(3))) && length(s.app) == 1                   # an order: no session answer
        @test isempty(exchange(nos(4; ck_delta=9))) && s.expect_in == 4         # garbled: ignored, not counted
        a = exchange(nos(7))                                                    # 4, 5, 6 are missing
        @test [x[1] for x in a] == ["2"] && fixp_get(a[1][2], 7) == "4" && fixp_get(a[1][2], 16) == "0" && length(s.app) == 1
        a = exchange(fixp_build(vcat(hdr("4", 4), Pair{Int,Any}[43 => "Y", 123 => "Y", 36 => 8])))   # gap fill to 8
        @test isempty(a) && s.expect_in == 8
        a = exchange(fixp_build(vcat(hdr("2", 8), Pair{Int,Any}[7 => 2, 16 => 0])))               # they ask us to resend
        @test [x[1] for x in a] == ["4"] && fixp_get(a[1][2], 34) == "2" && fixp_get(a[1][2], 123) == "Y" &&
              fixp_get(a[1][2], 43) == "Y" && fixp_get(a[1][2], 36) == string(s.next_out)
        a = exchange(fixp_build(hdr("5", 9)))
        @test [x[1] for x in a] == ["5"] && !s.logged_on
        @test f.violations == 0 && rx.rises_outside == 0
    end
end
