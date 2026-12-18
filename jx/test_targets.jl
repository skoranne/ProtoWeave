# Golden-model tests of the SPI and I2C target generators (jx/pwc/protocols_targets.jl, programs/i2c_target.pws):
# each spec is compiled, loaded through the host SPI port and driven by independent controller peers written from
# the SPI mode table and NXP UM10204 (jx/peers_targets.jl). The last test runs the chip's own controllers against its
# own targets, all four on different SMs at the same time, with board wires between the pins.
#   julia --project=<env with JSON> jx/test_targets.jl
include(joinpath(@__DIR__, "pw_sim.jl"))
include(joinpath(@__DIR__, "peers.jl"))
include(joinpath(@__DIR__, "pwc", "ProtoWeaveCompiler.jl"))
using .PWC
include(joinpath(@__DIR__, "peers_targets.jl"))
using Test, Random

const CLK = 50e6
const EXT = joinpath(@__DIR__, "..", "examples", "protocols")

function chip(spec; cycles=8)
    img = compile_spec(spec)
    sim = PWSim(); run!(sim, cycles)
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    return sim, img
end
spec(chans...) = Dict("clock_hz" => CLK, "channels" => collect(chans))
ch(name, proto, pins; kw...) = merge(Dict{String,Any}("name" => name, "protocol" => proto, "pins" => pins),
                                     Dict{String,Any}(string(k) => v for (k, v) in kw))
pop_all!(sim, sm) = (st = fstat(sim, sm); st.rx > 0 ? hpop!(sim, sm, st.rx) : UInt32[])

# ================================================================================================= SPI target
const SPIP = Dict("sck" => "ui0", "mosi" => "ui1", "cs" => "ui2", "miso" => "uio2")
const P_SCK, P_MOSI, P_CS, P_MISO = 16, 17, 18, 2

"""A chip with one spi_target and an SpiController on its pins. `frames`: words per CS frame (the controller's
MOSI words are random); `tx`: MISO words the host pushes before the first frame (up to 4) and between frames.
Returns (MOSI words the chip received, MISO words the controller received, the controller, MOSI words sent)."""
function spi_run(; mode=0, n=8, msb=true, csa=0, hi=25, lo=25, frames=[3, 3], tx=nothing, preload=true, phase=0,
                 gap=0, tcss=24, seed=1, fill=0xffff, between=50)
    img = compile_spec(spec(ch("t", "spi_target", SPIP; mode=mode, bits=n, bit_order=msb ? "msb" : "lsb",
                                cs_active=csa, fill=fill)))
    sim = PWSim(); run!(sim, 8)
    drive!(sim, P_CS, csa == 0); drive!(sim, P_SCK, mode >= 2)          # the bus is idle before the chip starts
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    c = SpiController(P_SCK, P_MOSI, P_MISO, P_CS; mode=mode, n=n, msb=msb, cs_active=csa); push!(sim.peers, c)
    rng = MersenneTwister(seed)
    tot = sum(frames)
    txw = tx === nothing ? [rand(rng, 0:(1 << n) - 1) for _ in 1:tot] : tx
    mosi = [rand(rng, 0:(1 << n) - 1) for _ in 1:tot]
    q = UInt32.(txw); got = UInt32[]
    if preload
        k = min(4, length(q)); hpush!(sim, 0, q[1:k]); deleteat!(q, 1:k)
    end
    run!(sim, 200 + phase)
    i = 0
    for f in frames
        tend = spi_transfer!(c, mosi[i+1:i+f], sim.cyc + 5; hi=hi, lo=lo, gap=gap, tcss=tcss)
        i += f
        run!(sim, tend + between - sim.cyc)
        append!(got, pop_all!(sim, 0))                 # the host serves the FIFOs between frames
        k = min(4 - fstat(sim, 0).tx, length(q)); k > 0 && (hpush!(sim, 0, q[1:k]); deleteat!(q, 1:k))
    end
    append!(got, pop_all!(sim, 0))
    return Int.(got), reduce(vcat, c.got; init=Int[]), c, mosi, txw
end
spi_ok(r) = r[1] == r[4] && r[2] == r[5] && r[3].violations == 0 && r[3].drive_inactive == 0

# ================================================================================================= I2C target
const I2CP = Dict("sda" => "uio4", "scl" => "uio5")
const P_SDA, P_SCL = 4, 5

function i2c_chip(hz; addr=0x50, requests=false, hd_dat=0, mode=hz > 100_000 ? :fm : :sm, scl_hz=hz)
    sim, img = chip(spec(ch("t", "i2c_target", I2CP; address=addr, scl_hz=hz, requests=requests)))
    c = I2cController(P_SCL, P_SDA, CLK; mode=mode, scl_hz=scl_hz, hd_dat=hd_dat); push!(sim.peers, c)
    return sim, img, c
end
"""Run until the controller is idle; the host pushes `tx` (when `push_after` cycles have passed) and pops the RX
FIFO every `pop_every` cycles (0: only at the end)."""
function i2c_serve!(sim, c; tx=UInt32[], push_after=0, pop_every=300, maxc=6_000_000)
    got = UInt32[]; q = copy(tx); c0 = sim.cyc
    while !i2c_idle(c) && sim.cyc - c0 < maxc
        run!(sim, 300)
        if sim.cyc - c0 >= push_after && !isempty(q)
            k = min(4 - fstat(sim, 0).tx, length(q)); k > 0 && (hpush!(sim, 0, q[1:k]); deleteat!(q, 1:k))
        end
        pop_every > 0 && (sim.cyc - c0) % pop_every < 300 && append!(got, pop_all!(sim, 0))
    end
    run!(sim, 2000)
    append!(got, pop_all!(sim, 0))
    return Int.(got)
end
"Timing seen by the controller's monitor, against UM10204 for `mode`."
function i2c_timing_ok(c, mode; bound=30)
    T = UM10204[mode]
    return c.max_vd <= T.vd * CLK && c.min_su >= T.su_dat * CLK && c.high_changes == 0 &&
           c.max_vd <= bound                  # and within the worst case of the tick counting (i2c_target_clocks)
end

@testset "SPI and I2C targets" begin

@testset "SPI target mode $mode, $n bits, $(msb ? "MSB" : "LSB") first, CS active $csa" for
        mode in 0:3, (n, msb, csa) in ((8, true, 0), (8, false, 0), (16, true, 0), (16, false, 1), (12, false, 0), (5, true, 1))
    r = spi_run(mode=mode, n=n, msb=msb, csa=csa, seed=10mode + n)       # 1 MHz, two frames of 3 back-to-back words
    @test r[1] == r[4]                          # MOSI -> RX FIFO
    @test r[2] == r[5]                          # TX FIFO -> MISO
    @test r[3].violations == 0                  # MISO stable 2 clocks either side of every sampling edge
    @test r[3].drive_inactive == 0              # MISO released while CS is inactive
end

@testset "SPI target: CS toggles between words (mode $mode)" for mode in 0:3
    r = spi_run(mode=mode, frames=[1, 1, 1, 1, 1, 1], tcss=12, between=30, seed=mode)
    @test spi_ok(r)
end

@testset "SPI target: maximum SCK = clock / 24 (12 + 12 clocks, $(CLK / 24 / 1e6) MHz), mode $mode, $n bits" for
        mode in 0:3, (n, msb) in ((8, true), (16, true), (8, false), (5, false))
    # every phase of the SCK edges against the 4-clock step grid, and a 25-clock period (drifting phase)
    for phase in 0:3
        @test spi_ok(spi_run(mode=mode, n=n, msb=msb, hi=12, lo=12, frames=[4, 4], phase=phase, seed=phase, tcss=12))
    end
    @test spi_ok(spi_run(mode=mode, n=n, msb=msb, hi=12, lo=13, frames=[4, 4], phase=1, seed=7, tcss=12))
end

@testset "SPI target: just above the maximum (11 + 11 clocks) fails in some phase, mode $mode" for mode in 0:3
    ok = [spi_ok(spi_run(mode=mode, n=8, hi=11, lo=11, frames=[4], phase=p, seed=p, tcss=12)) for p in 0:3]
    @test !all(ok)
end

@testset "SPI target: response latency and the fill word" begin
    # a FIFO word pending: MISO is driven with bit 0 within 10 clocks of CS asserting
    for mode in 0:3, p in 0:3          # (+ 2 clocks of setup before the first edge, checked by the controller)
        @test spi_ok(spi_run(mode=mode, hi=12, lo=12, frames=[2], tcss=12, phase=p, seed=p))
    end
    # empty TX FIFO: the fill word; data pushed while CS is inactive replaces it for the next frame
    r = spi_run(mode=0, frames=[2, 2], tx=[0x3c, 0x5a], preload=false, fill=0xa5)
    @test r[2] == [0xa5, 0xa5, 0x3c, 0x5a] && r[1] == r[4]
    # an underrun inside a frame: the missing words are fill words, the RX side is unaffected
    r = spi_run(mode=1, n=16, frames=[3], tx=[0x1234], fill=0xffff)
    @test r[2] == [0x1234, 0xffff, 0xffff] && r[1] == r[4]
    # RX FIFO overflow: a 6-word frame with nobody popping keeps the first 4 (plus the word in flight is dropped),
    # the TX side runs dry into fill words, and the next frame is still aligned
    r = spi_run(mode=2, frames=[6, 2], tx=collect(1:8))
    @test r[1] == vcat(r[4][1:4], r[4][7:8])
    @test r[2] == [1, 2, 3, 4, 0xff, 0xff, 5, 6]
    @test r[3].violations == 0 && r[3].drive_inactive == 0
end

@testset "SPI target: compiler checks" begin
    @test_throws ErrorException compile_spec(spec(ch("t", "spi_target", SPIP; sck_hz=2.2e6)))
    @test length(compile_spec(spec(ch("t", "spi_target", SPIP; sck_hz=CLK / 24))).programs) == 1
    @test_throws ErrorException compile_spec(spec(ch("t", "spi_target", SPIP; bits=1)))
    @test_throws ErrorException compile_spec(spec(ch("t", "spi_target", merge(SPIP, Dict("miso" => "uo7")))))
end

@testset "I2C target $(hz ÷ 1000) kHz, tHD;DAT = $hd clocks" for hz in (100_000, 400_000), hd in (0, 15)
    mode = hz > 100_000 ? :fm : :sm
    @testset "write" begin
        sim, img, c = i2c_chip(hz; hd_dat=hd)
        transaction!(c, :start, (:w, 0xA0), (:w, 0x10), (:w, 0xAB), (:w, 0xCD), :stop)
        @test i2c_serve!(sim, c) == [0x1A0, 0x10, 0xAB, 0xCD]
        @test c.results == [true, true, true, true]
        @test i2c_timing_ok(c, mode) && c.stretch == 0                # stretching is invisible when the host keeps up
    end
    @testset "read, ended by the controller's NACK" begin
        sim, img, c = i2c_chip(hz; hd_dat=hd)
        hpush!(sim, 0, UInt32[0x5A, 0xC3, 0x01, 0x77])
        transaction!(c, :start, (:w, 0xA1), (:r, true), (:r, true), (:r, false), :stop)
        @test i2c_serve!(sim, c) == [0x1A1]
        @test c.results == [true, 0x5A, 0xC3, 0x01]
        @test fstat(sim, 0).tx == 1                                   # nothing prefetched: 0x77 is still queued
        @test i2c_timing_ok(c, mode)
    end
    @testset "combined: write index, repeated START, read" begin
        sim, img, c = i2c_chip(hz; hd_dat=hd)
        hpush!(sim, 0, UInt32[0x11, 0x22])
        transaction!(c, :start, (:w, 0xA0), (:w, 0x42), :rstart, (:w, 0xA1), (:r, true), (:r, false), :stop)
        @test i2c_serve!(sim, c) == [0x1A0, 0x42, 0x1A1]
        @test c.results == [true, true, true, 0x11, 0x22]
        @test i2c_timing_ok(c, mode)
    end
    @testset "wrong address: NACK, the target ignores the transfer" begin
        sim, img, c = i2c_chip(hz; hd_dat=hd)
        transaction!(c, :start, (:w, 0xB0), :stop, :start, (:w, 0x51 << 1), :stop,
                     :start, (:w, 0xA0), (:w, 0x99), :stop)
        @test i2c_serve!(sim, c) == [0x1A0, 0x99]
        @test c.results == [false, false, true, true]
        @test c.high_changes == 0
    end
end

@testset "I2C target: clock stretching under host back-pressure ($(hz ÷ 1000) kHz)" for hz in (100_000, 400_000)
    mode = hz > 100_000 ? :fm : :sm
    # RX FIFO full: 10 bytes written, the host only pops every 400 us; nothing lost, SCL held meanwhile
    sim, img, c = i2c_chip(hz)
    data = collect(0x30:0x39)
    transaction!(c, :start, (:w, 0xA0), ((:w, d) for d in data)..., :stop)
    @test i2c_serve!(sim, c; pop_every=20_000) == vcat(0x1A0, data)
    @test all(c.results) && c.stretch > 0 && i2c_timing_ok(c, mode)
    # TX FIFO empty: the host provides the read bytes 300 us late; SCL held until then
    sim, img, c = i2c_chip(hz)
    transaction!(c, :start, (:w, 0xA1), (:r, true), (:r, true), (:r, true), (:r, false), :stop)
    @test i2c_serve!(sim, c; tx=UInt32[0xDE, 0xAD, 0xBE, 0xEF], push_after=15_000) == [0x1A1]
    @test c.results == [true, 0xDE, 0xAD, 0xBE, 0xEF]
    @test c.max_stretch >= 10_000 && i2c_timing_ok(c, mode)
end

@testset "I2C target at the UM10204 fast-mode minimums (tLOW 1.3 us, tHIGH 0.6 us: 526 kHz)" begin
    sim, img, c = i2c_chip(400_000; scl_hz=1 / 1.9e-6)
    hpush!(sim, 0, UInt32[0x81, 0x7E])
    transaction!(c, :start, (:w, 0xA0), (:w, 0x5A), :rstart, (:w, 0xA1), (:r, true), (:r, false), :stop)
    @test i2c_serve!(sim, c) == [0x1A0, 0x5A, 0x1A1]
    @test c.results == [true, true, true, 0x81, 0x7E]
    @test i2c_timing_ok(c, :fm)
    @test c.max_vd <= 30                                              # the worst case from the tick counting
end

@testset "I2C target: an EEPROM-style register file served by the host (requests=true)" begin
    sim, img, c = i2c_chip(400_000; requests=true)
    rf = PWC.I2cRegisterFile(); rf.mem[0x21:0x24] = [0xCA, 0xFE, 0xF0, 0x0D]
    transaction!(c, :start, (:w, 0xA0), (:w, 0x08), (:w, 0x11), (:w, 0x22), :stop,           # mem[8] = 0x11, mem[9] = 0x22
                 :start, (:w, 0xA0), (:w, 0x20), :rstart, (:w, 0xA1), (:r, true), (:r, true), (:r, true), (:r, false),
                 :stop, :start, (:w, 0xA0), (:w, 0x08), :rstart, (:w, 0xA1), (:r, true), (:r, false), :stop)
    c0 = sim.cyc
    while !i2c_idle(c) && sim.cyc - c0 < 6_000_000
        run!(sim, 300)
        for w in pop_all!(sim, 0), v in PWC.i2c_regfile!(rf, w)
            hpush!(sim, 0, [v])
        end
    end
    @test rf.mem[9:10] == [0x11, 0x22]
    @test c.results == [true, true, true, true, true, true, true, 0xCA, 0xFE, 0xF0, 0x0D, true, true, true, 0x11, 0x22]
    @test fstat(sim, 0).tx == 0 && i2c_timing_ok(c, :fm; bound=34)    # +3 steps for the request word
end

@testset "I2C target: compiler checks" begin
    @test_throws ErrorException compile_spec(spec(ch("t", "i2c_target", Dict("sda" => "uo1", "scl" => "uio5"); address=0x50)))
    @test_throws ErrorException compile_spec(spec(ch("t", "i2c_target", I2CP; address=0x50, scl_hz=1_000_000)))
    @test_throws ErrorException compile_spec(spec(ch("t", "i2c_target", I2CP; address=0x50, scl_hz=400_000)) |>
                                             s -> (s["clock_hz"] = 10e6; s))         # too slow a clock for 400 kHz
    @test_throws ErrorException compile_spec(spec(ch("t", "i2c_target", I2CP; address=0x05)))
end

# ============================================================================ both roles, concurrently, on one chip
@testset "examples/protocols/targets: JSON and Markdown give the same image" begin
    @test compile_spec(load_spec(joinpath(EXT, "targets.json"))).writes == compile_spec(load_spec(joinpath(EXT, "targets.md"))).writes
end

@testset "loopback: spi_ctrl -> spi_target and i2c_ctrl -> i2c_target on four SMs at once" begin
    img = compile_spec(load_spec(joinpath(EXT, "targets.md")))
    sm(name, role) = sm_of(img, name, role)
    @test sort([p["sm"] for p in img.programs]) == [0, 1, 2, 3]
    sim = PWSim(); run!(sim, 8)
    # board wires: the controller's SCK / MOSI / CS (uo1-uo3) to the target's inputs (ui0-ui2); MISO is one uio pin;
    # the two I2C buses (uio0/uio1 and uio4/uio5) joined into one open-drain bus
    push!(sim.peers, BoardWires([(0, 4), (1, 5)], [(9, 16), (10, 17), (11, 18)]))
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    sc, st, ic, it = sm("flash", "spi"), sm("periph", "spi_target"), sm("bus", "i2c"), sm("dev", "i2c_target")
    rng = MersenneTwister(42)
    spi_out = [rand(rng, 0:255) for _ in 1:12]; spi_back = [rand(rng, 0:255) for _ in 1:12]
    S, P, R, N = 1, 2, 4, 8
    B(x) = UInt32(x) << 8
    i2c_cmds = UInt32[B(0xA0) | S, B(0x07), B(0x55), B(0xAA) | P,              # write 3 bytes
                      B(0xA0) | S, B(0x07), B(0xA1) | S, R, R, R | N | P]       # write index, Sr, read 3 bytes
    q = Dict(sc => UInt32.(vcat([3], spi_out[1:4], [3], spi_out[5:8], [3], spi_out[9:12])),   # 3 frames of 4 words
             st => UInt32.(spi_back), ic => i2c_cmds, it => UInt32[0x61, 0x62, 0x63])
    got = Dict(s => UInt32[] for s in 0:3)
    t0 = sim.cyc
    while sim.cyc - t0 < 3_000_000 && !(length(got[sc]) == 12 && length(got[ic]) == 10)
        for s in (st, sc, ic, it)
            w = q[s]; isempty(w) && continue
            k = min(4 - fstat(sim, s).tx, length(w)); k > 0 && (hpush!(sim, s, w[1:k]); deleteat!(w, 1:k))
        end
        for s in 0:3
            append!(got[s], pop_all!(sim, s))
        end
        run!(sim, 200)
    end
    run!(sim, 2000); append!(got[it], pop_all!(sim, it))
    @test Int.(got[sc]) == spi_back                         # controller received the target's MISO words
    @test Int.(got[st]) == spi_out                          # target received the controller's MOSI words
    @test got[it] == UInt32[0x1A0, 0x07, 0x55, 0xAA, 0x1A0, 0x07, 0x1A1]
    @test got[ic][1:7] == zeros(UInt32, 7)                  # every written byte ACKed
    @test UInt8.(got[ic][8:10] .& 0xff) == UInt8[0x61, 0x62, 0x63]
    @test sim.contention == 0
end

end
