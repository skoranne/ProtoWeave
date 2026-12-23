# Golden-model tests of the radio mode (silicon 4.8, docs/RADIO.md): the ring-oscillator carrier on the pads, tuning
# against the clock, the carrier detector, and two chips with different oscillators and clocks exchanging UART bytes
# over a modelled air.
#   julia --project=<env with JSON> jx/test_radio.jl
include(joinpath(@__DIR__, "pw_sim.jl"))
include(joinpath(@__DIR__, "peers_radio.jl"))
include(joinpath(@__DIR__, "pwc", "ProtoWeaveCompiler.jl"))
using .PWC
using Test, Random

"programs/<name>.pws with text replacements, assembled."
function rprog(name, subs::Pair...)
    text = read(joinpath(@__DIR__, "..", "programs", name * ".pws"), String)
    for s in subs
        occursin(s[1], text) || error("$name.pws has no $(repr(s[1]))")
        text = replace(text, s)
    end
    src = tempname() * ".pws"; write(src, text)
    p = assemble(src); rm(src)
    return p
end
ro_mhz(sim) = 1000.0 / (2 * ro_half(sim, sim.s.radio.tune))        # what the model's oscillator really does
chip(; speed=1.0, tclk=20.0, t0=0.0) = (sim = PWSim(); sim.ro_speed = speed; sim.tclk = tclk; sim.t = t0; run!(sim, 8); sim)

"""A chip with the UART transmitter on SM0 (its line, pin 8, keys the carrier on pads uio0 / uio1) and the receiver on
SM1 (virtual pin 25, from the detector on ui0). The link is set up before the receiver starts: its virtual pin is low
until then, which a UART reads as a start bit."""
function radio_uart_chip(; f=13.56, kw...)
    sim = chip(; kw...)
    tune, fm = rf_tune!(sim, f)
    rf_link!(sim; f=f, p=0, n=1, key=8, rx=8, v=1, wexp=1)
    load!(sim, rprog("uart_tx"), 0)
    load!(sim, rprog("uart_rx", ".define RX ui0" => ".define RX v1"), 1)
    return sim, tune, fm
end
"Send `bytes` from chip a; returns what chip b's receiver got."
function air_send!(a, b, bytes; maxc=20_000_000)
    q = collect(UInt32, bytes); got = UInt32[]; c0 = a.cyc
    while length(got) < length(bytes) && a.cyc - c0 < maxc
        st = fstat(a, 0)
        k = min(4 - st.tx, length(q)); k > 0 && (hpush!(a, 0, q[1:k]); deleteat!(q, 1:k))
        sr = fstat(b, 1); sr.rx > 0 && append!(got, hpop!(b, 1, sr.rx) .>> 8)
        isempty(q) && st.tx == 0 && length(got) < length(bytes) && run!(a, 2000)
    end
    return UInt8.(got)
end
framing_error(sim) = (hread!(sim, G_PINOUT)[1] >> 24) & 1 == 1          # uart_rx.pws sets virtual pin 24

@testset "radio mode" begin
    @testset "registers" begin
        sim = chip()
        @test hread!(sim, 0x487)[1] == 0x00040800
        @test all(==(0), hread!(sim, RF_CTRL, 6))
        hwrite!(sim, RF_CTRL, [0x3ff, 0xa5, 0x0075_1e_c3, 0x35, 0x1234_0abc])
        @test hread!(sim, RF_CTRL, 5) == [0x3ff, 0xa5, 0x0075_1e_c3, 0x35, 0x1234_0abc]
        hwrite!(sim, RF_CTRL, [0])
        # the radio's addresses do not go to the pending slot of the state-machine registers
        hwrite!(sim, sm_addr(2, R_X), [0x1234]); @test hread!(sim, sm_addr(2, R_X))[1] == 0x1234
        # off: the pads are what they were, whatever the oscillator input is
        @test pad_out(sim.s, true) == pad_out(sim.s, false)
    end

    @testset "oscillator: hold-off, tuning against the clock" begin
        sim = chip()
        hwrite!(sim, RF_CTRL, [RF_OSC])
        @test !sim.s.radio.run                              # the write just ended: the ring is still held off
        run!(sim, 40); @test sim.s.radio.run && rf_stat(sim).run
        hwrite!(sim, RF_TUNE, [100]); @test !sim.s.radio.run
        # the three library corners (cell delay relative to typical) and a slow and a fast clock
        for speed in (0.68, 1.0, 1.6), f in (6.78, 13.56)
            sim = chip(speed=speed)
            tune, fm = rf_tune!(sim, f)
            step = RO_UNIT * speed / ro_half(sim, tune)     # one TUNE step, relative
            @test abs(ro_mhz(sim) / f - 1) < 0.6 * step + 0.003
            @test abs(fm / ro_mhz(sim) - 1) < 0.003          # the count is the frequency
            @test hread!(sim, RF_CTRL)[1] == 0               # what it was before
        end
        sim = chip(speed=1.0, tclk=25.0)                    # a 40 MHz clock: counts scale with it
        tune, fm = rf_tune!(sim, 13.56; clk=40.0)
        @test abs(ro_mhz(sim) / 13.56 - 1) < 0.012
    end

    @testset "carrier on the pads" begin
        sim = chip()
        rf_tune!(sim, 5.0)
        hwrite!(sim, G_PINOUT, [0x0000_2a55]); hwrite!(sim, G_PINOE, [0xf0])
        base = pads(sim.s)
        # P = uio2, N = uio3, key = virtual pin 26
        hwrite!(sim, RF_PINS, [0x2 | (0x3 << 4) | (26 << 8)])
        hwrite!(sim, RF_CTRL, [RF_OSC | RF_TX | RF_NEN]); run!(sim, 40)
        uo_, o, oe = pads(sim)
        @test oe == base[3] | 0x0c && o & 0x0c == 0x00 && o & 0xf3 == base[2] & 0xf3 && uo_ == base[1]   # key off: low
        hwrite!(sim, G_PINOUT, [0x0400_2a55]); run!(sim, 4)                    # key on
        @test rf_stat(sim).key
        lv = Tuple{Bool,Bool,Bool}[]
        for _ in 1:4000
            _, o, _ = pads(sim); push!(lv, (ro_at(sim, sim.t), o & 0x04 != 0, o & 0x08 != 0)); cycle!(sim)
        end
        @test all(x -> x[2] == x[1] && x[3] == !x[1], lv)                      # P is the oscillator, N its complement
        @test abs(count(k -> lv[k][2] != lv[k-1][2], 2:4000) - 2 * ro_mhz(sim) / 50 * 4000) <= 2
        @test pad_out(sim.s, true)[2] & 0x0c == 0x04 && pad_out(sim.s, false)[2] & 0x0c == 0x08
        # carrier regardless of the key; key inverted
        hwrite!(sim, G_PINOUT, [0x0000_2a55]); run!(sim, 4); @test !rf_stat(sim).key
        hwrite!(sim, RF_CTRL, [RF_OSC | RF_TX | RF_CW]); run!(sim, 40); @test rf_stat(sim).key
        @test pads(sim)[3] == base[3] | 0x04                                   # N is off: only P is driven
        hwrite!(sim, RF_CTRL, [RF_OSC | RF_TX | RF_KINV]); run!(sim, 40); @test rf_stat(sim).key
        # the oscillator off: no level on the pad even with the key on
        hwrite!(sim, RF_CTRL, [RF_TX | RF_CW]); run!(sim, 40)
        @test pad_out(sim.s, true)[2] & 0x04 == 0 && pad_out(sim.s, false)[2] & 0x04 == 0
        # pad 15 is the host's MISO: the carrier cannot take it
        hwrite!(sim, RF_PINS, [0xf | (0xf << 4)]); hwrite!(sim, RF_CTRL, [RF_OSC | RF_TX | RF_CW | RF_NEN]); run!(sim, 40)
        @test pad_out(sim.s, true) == pad_out(sim.s, false)
    end

    @testset "detector: band, filter, carrier sense" begin
        tx = chip(speed=1.1); rx = chip(speed=0.9, tclk=20.004, t0=3.7); pair!(tx, rx)
        rf_tune!(tx, 13.56)
        hwrite!(tx, RF_PINS, [0x0]); hwrite!(tx, RF_CTRL, [RF_OSC | RF_TX]); run!(tx, 40)
        air = RfAir(8, [(tx, 1.0)]; sigma=0.05); push!(rx.peers, air)
        rf_link!(rx; f=13.56, rx=8, v=3, rinv=false, wexp=2, tx=false)
        run!(rx, 400); st = rf_stat(rx)
        @test !st.det && !st.seen && st.cnt == 0 && (hread!(rx, G_PINOUT)[1] >> 27) & 1 == 0
        hwrite!(tx, RF_CTRL, [RF_OSC | RF_TX | RF_CW]); run!(rx, 400); st = rf_stat(rx)
        @test st.det && st.seen && abs(st.cnt - rf_count(13.56, 2)) <= 2 && (hread!(rx, G_PINOUT)[1] >> 27) & 1 == 1
        hwrite!(tx, RF_CTRL, [RF_OSC | RF_TX]); run!(rx, 400); st = rf_stat(rx)
        @test !st.det && st.seen
        hwrite!(rx, RF_STAT, [0]); @test !rf_stat(rx).seen
        # another carrier, in the same air, at 60 % and at 150 % of the frequency: activity, but not in the band
        for k in (0.6, 1.5)
            air.interf = [(1.0, 13.56 * k)]; run!(rx, 200); hwrite!(rx, RF_STAT, [0])      # (a window that holds the
            run!(rx, 2000); st = rf_stat(rx)                                              #  change can be in the band)
            @test !st.det && !st.seen && abs(st.cnt - rf_count(13.56 * k, 2)) <= 3
        end
        air.interf = Tuple{Float64,Float64}[]
        # an input at its threshold: noise alone toggles it (more often than the carrier would), and is not a carrier
        air.offset = 0.0; air.sigma = 1.0; run!(rx, 200); hwrite!(rx, RF_STAT, [0]); run!(rx, 4000); st = rf_stat(rx)
        @test st.cnt > rf_count(13.56, 2) * 1.5 && !st.seen
        # filter: one window in the band is not a carrier, two are
        air.offset = 0.3; air.sigma = 0.05; run!(rx, 400)
        hwrite!(rx, RF_CTRL, [RF_OSC | RF_RX | RF_FILT]); hwrite!(rx, RF_STAT, [0])
        w = 16 << 2
        hwrite!(tx, RF_CTRL, [RF_OSC | RF_TX | RF_CW]); run!(tx, 40); air.tau = 0.0
        seen = Bool[]; for _ in 1:6 * w; cycle!(rx); push!(seen, rx.s.radio.det); end
        k1 = findfirst(seen)
        @test k1 !== nothing && k1 > w                          # not before two whole windows
    end

    @testset "two chips, UART over the air (115200 baud, 13.56 MHz, shared antenna)" begin
        rng = MersenneTwister(7)
        a, ta, fa = radio_uart_chip(speed=0.85)
        b, tb, fb = radio_uart_chip(speed=1.25, tclk=20.003, t0=7.3)      # +150 ppm clock, another phase
        @test ta != tb && abs(fa / fb - 1) < 0.02                         # different rings, the same frequency
        pair!(a, b)
        # each chip hears both transmitters on its ui0 (its own much louder); MUTE keeps its own out of its receiver
        push!(a.peers, RfAir(8, [(a, 3.0), (b, 1.0)]; sigma=0.08, seed=11))
        push!(b.peers, RfAir(8, [(b, 3.0), (a, 1.0)]; sigma=0.08, seed=12))
        run!(a, 2000)
        msg = rand(rng, UInt8, 48)
        @test air_send!(a, b, msg) == msg
        @test fstat(a, 1).rx == 0 && !framing_error(a)                    # a did not receive itself
        rep = rand(rng, UInt8, 48)
        @test air_send!(b, a, rep) == rep
        @test fstat(b, 1).rx == 0 && !framing_error(a) && !framing_error(b)
        @test a.contention == 0 && b.contention == 0
        # without MUTE a chip receives its own transmission (a self-test of the whole path)
        hwrite!(a, RF_CTRL, [hread!(a, RF_CTRL)[1] & ~UInt32(RF_MUTE)])
        @test air_send!(a, a, msg[1:8]) == msg[1:8]
    end

    @testset "what goes wrong: detuned transmitter, weak signal" begin
        rng = MersenneTwister(9)
        a, _, _ = radio_uart_chip(speed=1.0)
        b, _, _ = radio_uart_chip(speed=1.0, tclk=20.002, t0=11.0)
        pair!(a, b)
        air = RfAir(8, [(a, 1.0)]; sigma=0.05, seed=5); push!(b.peers, air)
        # the receiver with FILT (two equal windows): a single window that holds the start or the end of a carrier can
        # have any count, also one in the band
        hwrite!(b, RF_CTRL, [hread!(b, RF_CTRL)[1] | RF_FILT])
        msg = rand(rng, UInt8, 12)
        @test air_send!(a, b, msg) == msg
        # the transmitter 34 % low (not tuned): outside the receiver's band, nothing arrives
        hwrite!(a, RF_TUNE, [a.s.radio.tune + 40]); run!(a, 100)
        hwrite!(b, RF_STAT, [0])
        @test isempty(air_send!(a, b, msg[1:4]; maxc=200_000)) && !rf_stat(b).seen
        hwrite!(a, RF_TUNE, [a.s.radio.tune - 40]); run!(a, 100)
        # a signal below the input's offset does not reach the detector at all
        air.tx[1] = (a, 0.2)
        @test isempty(air_send!(a, b, msg[1:4]; maxc=200_000)) && rf_stat(b).cnt == 0
    end

    @testset "from the protocol compiler: 9-bit odd-parity UART at 57600 baud on 6.78 MHz" begin
        spec = Dict("clock_hz" => 50e6, "channels" => [
            Dict("name" => "air", "protocol" => "radio", "pins" => Dict("p" => "uio4", "key" => "v6", "rx" => "uio5", "out" => "v2"),
                 "carrier_hz" => 6.78e6, "window_clocks" => 64),
            Dict("name" => "t", "protocol" => "uart_tx", "pins" => Dict("tx" => "v6"), "baud" => 57600, "data_bits" => 9, "parity" => "odd"),
            Dict("name" => "r", "protocol" => "uart_rx", "pins" => Dict("rx" => "v2"), "baud" => 57600, "data_bits" => 9, "parity" => "odd",
                 "error_flag" => "v7")])
        img = compile_spec(spec)
        @test isempty(img.warnings)
        st, sr = sm_of(img, "t", "tx"), sm_of(img, "r", "rx")
        chips = PWSim[]
        for (speed, tclk, t0) in ((1.4, 20.0, 0.0), (0.75, 19.998, 4.1))
            c = chip(speed=speed, tclk=tclk, t0=t0)
            rf_tune!(c, 6.78)                                         # the host tunes, then loads the image
            apply_image((a, w) -> hwrite!(c, a, w), img)
            push!(chips, c)
        end
        a, b = chips; pair!(a, b)
        push!(a.peers, RfAir(5, [(a, 2.0), (b, 0.8)]; sigma=0.08, seed=21))        # the transmit pad is not the antenna
        push!(b.peers, RfAir(5, [(b, 2.0), (a, 0.8)]; sigma=0.08, seed=22))        # input here: uio5 hears both
        @test a.s.radio.tune != b.s.radio.tune
        data = rand(MersenneTwister(3), 0:511, 24)
        for (x, y) in ((a, b), (b, a))
            q = collect(UInt32, data); got = UInt32[]; c0 = x.cyc
            while length(got) < length(data) && x.cyc - c0 < 20_000_000
                k = min(4 - fstat(x, st).tx, length(q)); k > 0 && (hpush!(x, st, q[1:k]); deleteat!(q, 1:k))
                n = fstat(y, sr).rx; n > 0 && append!(got, hpop!(y, sr, n))
            end
            chk = [PWC.uart_check(w, 9, :odd) for w in got]
            @test [c[1] for c in chk] == data && all(c -> c[2], chk)
            @test fstat(x, sr).rx == 0 && (hread!(y, G_PINOUT)[1] >> 31) & 1 == 0
        end
        @test a.contention == 0 && b.contention == 0
    end
end
