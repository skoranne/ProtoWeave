# Time code and link supervision on ProtoWeave, in software: irig_b_tx, irig_b_rx, heartbeat_tx, heartbeat_rx.
# Compiled from a spec, loaded through the bit-level host SPI port of the golden model, checked against the peers of
# jx/peers_time.jl. The real IRIG-B element is 10 ms; the golden model runs about a million clocks per second, so the
# tests use a shorter element (`element_us`): the programs are the same, only the clock divider changes. One test
# compiles the 10 ms configuration and checks its divider.
#   julia --project=<env with JSON> jx/test_time.jl
include(joinpath(@__DIR__, "pw_sim.jl"))
include(joinpath(@__DIR__, "peers.jl"))
include(joinpath(@__DIR__, "pwc", "ProtoWeaveCompiler.jl"))
using .PWC
include(joinpath(@__DIR__, "peers_time.jl"))
using Test, Random

const CLK = 50e6
spec(chans...) = Dict("clock_hz" => CLK, "channels" => collect(chans))
ch(name, proto, pins; kw...) = merge(Dict{String,Any}("name" => name, "protocol" => proto, "pins" => pins),
                                     Dict{String,Any}(string(k) => v for (k, v) in kw))
function chip(sp; peers=())
    img = compile_spec(sp)
    sim = PWSim()
    for p in peers; push!(sim.peers, p); end
    run!(sim, 8)
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    return sim, img
end
pop_all!(sim, sm) = (st = fstat(sim, sm); st.rx > 0 ? hpop!(sim, sm, st.rx) : UInt32[])
"Run for `n` clocks, emptying the RX FIFO of `sm` on the way."
function collect!(sim, sm, n; step=2000)
    got = UInt32[]; c0 = sim.cyc
    while sim.cyc - c0 < n
        run!(sim, step); append!(got, pop_all!(sim, sm))
    end
    return got
end
const EL_US = 40.0                 # test element: 2000 clocks (the real one is 10 ms = 500 000 clocks)
const EL = 2000
const TIMES = [(second=59, minute=59, hour=23, day=366, year=28), (second=0, minute=0, hour=0, day=1, year=27),
               (second=37, minute=48, hour=19, day=254, year=99), (second=8, minute=15, hour=7, day=100, year=0)]

@testset "time code and heartbeat" begin
    @testset "the example spec compiles (examples/protocols/timecode.json)" begin
        g = compile_spec(load_spec(joinpath(@__DIR__, "..", "examples", "protocols", "timecode.json")))
        @test isempty(g.warnings) && length(g.programs) == 4
    end
    @testset "the two frame builders agree (host helper and the peer's table)" begin
        rng = MersenneTwister(1)
        for _ in 1:500
            t = (second=rand(rng, 0:59), minute=rand(rng, 0:59), hour=rand(rng, 0:23), day=rand(rng, 1:366), year=rand(rng, 0:99))
            a = PWC.irig_b_frame(; t...); b = irigp_frame(; t...)
            @test [x == 2 ? :P : x for x in a] == b
        end
        @test count(==(:P), irigp_frame(; TIMES[1]...)) == 11
        q = compile_spec(spec(ch("t", "irig_b_tx", Dict("line" => "uo4"))))                 # the real rate
        @test occursin(".clkdiv 1250", q.programs[1]["pws"])                             # tick = 100 us at 50 MHz
    end

    @testset "irig_b_tx: element period and pulse widths from the chip clock" begin
        sim, img = chip(spec(ch("t", "irig_b_tx", Dict("line" => "uo4"); element_us=EL_US)))
        m = PulseMeter(12); push!(sim.peers, m)
        el = reduce(vcat, [PWC.irig_b_frame(; t...) for t in TIMES])                        # 400 elements = 50 words
        words, rest = PWC.irig_b_words(el); @test isempty(rest)
        q = copy(words)
        while !isempty(q) || fstat(sim, 0).tx > 0
            k = min(4 - fstat(sim, 0).tx, length(q)); k > 0 && (hpush!(sim, 0, q[1:k]); deleteat!(q, 1:k))
            run!(sim, 1000)
        end
        run!(sim, 12 * EL)
        @test length(m.widths) == 400 && all(==(EL), diff(m.rises))                         # no element early or late
        @test Set(m.widths) == Set([EL ÷ 5, EL ÷ 2, 4EL ÷ 5])                                # exactly 2, 5, 8 tenths... of 10
        want = reduce(vcat, [irigp_frame(; t...) for t in TIMES])
        @test [irigp_classify(w / EL) for w in m.widths] == want
    end

    @testset "irig_b_tx: a late host pauses the code between elements, no malformed pulse" begin
        sim, img = chip(spec(ch("t", "irig_b_tx", Dict("line" => "uo4"); element_us=EL_US)))
        m = PulseMeter(12); push!(sim.peers, m)
        words, _ = PWC.irig_b_words(PWC.irig_b_frame(; TIMES[3]...)[1:96])
        hpush!(sim, 0, words[1:2]); run!(sim, 40 * EL)                                       # 16 elements, then nothing
        @test length(m.widths) == 16 && !pin_level(sim, 12)
        hpush!(sim, 0, words[3:6]); run!(sim, 40 * EL)
        @test length(m.widths) == 48 && all(w -> w in (EL ÷ 5, EL ÷ 2, 4EL ÷ 5), m.widths)
        d = diff(m.rises); @test count(!=(EL), d) == 1 && d[16] > EL
        @test [irigp_classify(w / EL) for w in m.widths] == irigp_frame(; TIMES[3]...)[1:48]
    end

    @testset "irig_b_rx: frames from a source with its own clock and edge jitter" begin
        rng = MersenneTwister(2)
        for (ppm, jit) in ((0, 0), (20_000, 30), (-20_000, 30))                              # the source is 2 % fast / slow
            src = PulseSource(18)
            sim, img = chip(spec(ch("r", "irig_b_rx", Dict("line" => "ui2"); element_us=EL_US)); peers=(src,))
            e = round(Int, EL * (1 + ppm / 1e6)); t = sim.cyc + 5000
            t = pulses!(src, t, [(round(Int, 0.8e), e) for _ in 1:3])                        # the tail of a frame in progress
            for tm in TIMES
                t = pulses!(src, t, [(round(Int, irigp_width(x) * e), e) for x in irigp_frame(; tm...)]; jitter=jit, rng=rng)
            end
            t = pulses!(src, t, [(round(Int, 0.8e), e)])                                     # Pr of the next frame
            words = collect!(sim, 0, t - sim.cyc + 5 * EL)
            frames, rest = PWC.irig_b_decode(words)
            @test length(frames) == length(TIMES) && all(f -> f.ok, frames)
            for (f, tm) in zip(frames, TIMES)
                @test (f.second, f.minute, f.hour, f.day, f.year) == (tm.second, tm.minute, tm.hour, tm.day, tm.year)
                @test f.sbs == 3600tm.hour + 60tm.minute + tm.second
            end
            @test count(w -> w & 0x8000 != 0, words) == length(TIMES)                        # one frame-start flag per frame
            @test words[end] == 0x4000 || any(==(0x4000), collect!(sim, 0, 4 * EL))          # then the signal is gone
        end
    end

    @testset "irig_b_rx: a damaged frame is marked, the next one is good" begin
        src = PulseSource(18)
        sim, img = chip(spec(ch("r", "irig_b_rx", Dict("line" => "ui2"); element_us=EL_US)); peers=(src,))
        t = pulses!(src, sim.cyc + 5000, [(1600, EL)])
        bad = irigp_frame(; TIMES[3]...); bad[30] = 1                                         # P3 arrives as a '1'
        for fr in (bad, irigp_frame(; TIMES[4]...))
            t = pulses!(src, t, [(round(Int, irigp_width(x) * EL), EL) for x in fr])
        end
        t = pulses!(src, t, [(1600, EL)])
        frames, _ = PWC.irig_b_decode(collect!(sim, 0, t - sim.cyc + 5 * EL))
        @test [f.ok for f in frames] == [false, true]
        @test (frames[2].second, frames[2].minute, frames[2].hour, frames[2].day) == (8, 15, 7, 100)
    end

    @testset "irig_b_tx -> irig_b_rx on one chip" begin
        w = Wire(12, 18)
        sim, img = chip(spec(ch("t", "irig_b_tx", Dict("line" => "uo4"); element_us=EL_US),
                             ch("r", "irig_b_rx", Dict("line" => "ui2"); element_us=EL_US)); peers=(w,))
        tx, rx = sm_of(img, "t", "tx"), sm_of(img, "r", "rx")
        el = vcat([2, 2, 2], reduce(vcat, [PWC.irig_b_frame(; t...) for t in TIMES]), [2, 0, 0, 0, 0])   # 408 elements
        q, rest = PWC.irig_b_words(el); @test isempty(rest)
        got = UInt32[]
        while !isempty(q) || fstat(sim, tx).tx > 0
            k = min(4 - fstat(sim, tx).tx, length(q)); k > 0 && (hpush!(sim, tx, q[1:k]); deleteat!(q, 1:k))
            append!(got, pop_all!(sim, rx)); run!(sim, 1000)
        end
        append!(got, collect!(sim, rx, 50 * EL))
        frames, _ = PWC.irig_b_decode(got)
        @test [(f.second, f.minute, f.hour, f.day, f.year, f.ok) for f in frames] ==
              [(t.second, t.minute, t.hour, t.day, t.year, true) for t in TIMES]
    end

    @testset "heartbeat_tx: period and pulse; host_kick stops the beat when the host stops" begin
        sim, img = chip(spec(ch("h", "heartbeat_tx", Dict("beat" => "uo5"); period_ms=0.2, pulse_ms=0.02)))
        m = PulseMeter(13); push!(sim.peers, m); run!(sim, 205_000)
        @test length(m.rises) in 20:21 && all(==(10_000), diff(m.rises)) && all(==(1000), m.widths)
        for (per, pul) in ((1000.0, 100.0), (0.5, 0.01), (30_000.0, 5.0), (2.0, 1.9))          # the real rates: compile only
            g = compile_spec(spec(ch("h", "heartbeat_tx", Dict("beat" => "uo5"); period_ms=per, pulse_ms=pul)))
            @test isempty(g.warnings)
        end
        sim, img = chip(spec(ch("h", "heartbeat_tx", Dict("beat" => "uo5"); period_ms=0.2, host_kick=true)))
        m = PulseMeter(13); push!(sim.peers, m); run!(sim, 50_000)
        @test isempty(m.rises)                                                                # no word, no beat
        hpush!(sim, 0, UInt32[1, 1, 1]); run!(sim, 80_000)
        @test length(m.rises) == 3 && !pin_level(sim, 13)
        hpush!(sim, 0, UInt32[1, 1]); run!(sim, 60_000)
        @test length(m.rises) == 5 && length(m.widths) == 5 && all(==(1000), m.widths)
    end

    @testset "heartbeat_rx: alive, lost, alive again; the interval is measured" begin
        src = PulseSource(19)
        sim, img = chip(spec(ch("w", "heartbeat_rx", Dict("beat" => "ui3", "alive" => "uo3"); timeout_ms=0.4, report="all"));
                        peers=(src,))
        @test !pin_level(sim, 11)
        t = pulses!(src, sim.cyc + 3000, [(800, 8000) for _ in 1:12])
        words = collect!(sim, 0, t - sim.cyc - 4000; step=500)
        @test pin_level(sim, 11) && words[1] == 0x8002 && length(words) == 12
        iv = [PWC.heartbeat_interval(x, CLK, 0.4) * CLK for x in words[2:end]]               # in clocks
        @test all(x -> abs(x - 8000) <= 4, iv)                                               # one tick is 4 clocks here
        words = collect!(sim, 0, 40_000; step=500)                                           # the source has stopped
        @test words == [0x8001] && !pin_level(sim, 11)
        t = pulses!(src, sim.cyc + 1000, [(800, 9000) for _ in 1:4])
        words = collect!(sim, 0, t - sim.cyc - 4000; step=500)
        @test words[1] == 0x8002 && pin_level(sim, 11)
        @test all(x -> abs(PWC.heartbeat_interval(x, CLK, 0.4) * CLK - 9000) <= 4, words[2:end]) && length(words) == 4
        push!(src.edges, (sim.cyc + 9000, true))                                             # the line sticks high
        words = collect!(sim, 0, 60_000; step=500)
        @test 0x8001 in words && !pin_level(sim, 11)
    end

    @testset "heartbeat_tx -> heartbeat_rx: a host that stops kicking is seen on the other side" begin
        w = Wire(13, 19)
        sim, img = chip(spec(ch("h", "heartbeat_tx", Dict("beat" => "uo5"); period_ms=0.2, host_kick=true),
                             ch("w", "heartbeat_rx", Dict("beat" => "ui3", "alive" => "uo3"); timeout_ms=0.5)); peers=(w,))
        tx, rx = sm_of(img, "h", "tx"), sm_of(img, "w", "rx")
        ev = UInt32[]
        for _ in 1:12
            hpush!(sim, tx, UInt32[0]); run!(sim, 10_000); append!(ev, pop_all!(sim, rx))
        end
        @test ev == [0x8002] && pin_level(sim, 11)
        append!(ev, collect!(sim, rx, 60_000))                                               # the host stops
        @test ev == [0x8002, 0x8001] && !pin_level(sim, 11)
    end
end
