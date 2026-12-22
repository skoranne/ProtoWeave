# Golden-model tests of what silicon 4.7 adds to 4.6: the XCHG instruction (an OUT that also shifts the pins in, in
# the same step), the RX FIFO level in the RX read word, and the version register. Every program of 4.6 is unchanged:
# the other test files are the regression for that.
#   julia --project=<env with JSON> jx/test_v47.jl
include(joinpath(@__DIR__, "pw_sim.jl"))
include(joinpath(@__DIR__, "peers.jl"))
include(joinpath(@__DIR__, "pwc", "ProtoWeaveCompiler.jl"))
using .PWC
include(joinpath(@__DIR__, "peers_serial2.jl"))
include(joinpath(@__DIR__, "peers_targets.jl"))       # BoardWires
include(joinpath(@__DIR__, "peers_debug.jl"))         # JtagChain
include(joinpath(@__DIR__, "peers_generic.jl"))       # GSpiTarget
using Test, Random

const CLK = 50e6
"Assemble .pws text and load it into SM `sm` of a fresh chip (stopped unless `start`)."
function chip_with(text; sm=0, start=true, wires=nothing)
    sim = PWSim(); run!(sim, 8)
    wires === nothing || push!(sim.peers, wires)
    load!(sim, assemble_text(text), sm; start=start)
    return sim
end
pop_all!(sim, sm) = (st = fstat(sim, sm); st.rx > 0 ? hpop!(sim, sm, st.rx) : UInt32[])
function fifo_io(sim, sm; step=60, maxc=4_000_000)
    return function (tx, nrx)
        q = collect(UInt32, tx); got = UInt32[]; c0 = sim.cyc
        while !isempty(q) || length(got) < nrx
            sim.cyc - c0 < maxc || error("fifo_io: no answer")
            st = fstat(sim, sm)
            k = min(4 - st.tx, length(q)); k > 0 && (hpush!(sim, sm, q[1:k]); deleteat!(q, 1:k))
            m = min(st.rx, nrx - length(got)); m > 0 && append!(got, hpop!(sim, sm, m))
            run!(sim, step)
        end
        return got
    end
end

# uo0 -> ui0 (and uo1..3 -> ui1..3): what a step writes is what a later step reads
const LOOP = BoardWires(Tuple{Int,Int}[], [(8, 16), (9, 17), (10, 18), (11, 19)])
xchg_prog(n, k; shift="right", instr="xchg") = """
.clkdiv 2
.out 8 $n
.in 16
.shift out=$shift in=$shift
.init_pins 0xf00 0
    pull block
    set x, $(k - 1)
l:  $instr pins, $n
    jmp x--, l
    push block
    halt
"""

# ------------------------------------------------------------------------------------- JTAG at 2 ticks per bit
const JP = Dict("tck" => "uo0", "tms" => "uo1", "tdi" => "uo2", "tdo" => "ui0")
const SPIP = Dict("sck" => "uo1", "mosi" => "uo2", "miso" => "ui1", "cs" => "uo3")
spec(chans...; clk=CLK) = Dict("clock_hz" => clk, "channels" => collect(chans))
ch(name, proto, pins; kw...) = merge(Dict{String,Any}("name" => name, "protocol" => proto, "pins" => pins),
                                     Dict{String,Any}(string(k) => v for (k, v) in kw))
function jtag_fast(hz, taps; tdo_delay=2, clk=CLK)
    img = compile_spec(spec(ch("dbg", "jtag_ctrl", JP; tck_hz=hz, fast=true); clk=clk))
    sim = PWSim(); run!(sim, 8)
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    c = JtagChain(8, 9, 10, 16, taps; tdo_delay=tdo_delay); push!(sim.peers, c)
    return sim, c, JtagHost(fifo_io(sim, 0)), img
end

@testset "silicon 4.7" begin

@testset "version register" begin
    sim = PWSim(); run!(sim, 8)
    @test hread!(sim, 0x487)[1] == PW_VERSION && hread!(sim, G_ID)[1] == 0x4A585057
end

@testset "XCHG: the pins are sampled as they were before the step's own write" begin
    # 8 one-bit exchanges through a wire from the output pin to the input pin: sample k is output bit k - 1, and
    # the first sample is the level the pin had before (0). LSB first, so the RX word is the TX byte shifted up by 1
    for tx in (0xa7, 0x01, 0x80, 0xff, 0x5c)
        sim = chip_with(xchg_prog(1, 8); wires=LOOP)
        hpush!(sim, 0, [tx]); run!(sim, 600)
        @test hpop!(sim, 0, 1)[1] >> 8 == (tx << 1) & 0xff
    end
    # MSB first: the same, mirrored
    sim = chip_with(xchg_prog(1, 8; shift="left"); wires=LOOP)
    hpush!(sim, 0, [0xa700]); run!(sim, 600)
    @test hpop!(sim, 0, 1)[1] & 0xff == 0xa7 >> 1
    # 4 bits a step on four pins: four nibbles out, the nibble before each one comes back
    sim = chip_with(xchg_prog(4, 4); wires=LOOP)
    hpush!(sim, 0, [0x4321]); run!(sim, 600)
    @test hpop!(sim, 0, 1)[1] == 0x3210
    # a plain OUT (bit 11 clear) leaves ISR alone, as on 4.6
    sim = chip_with(xchg_prog(1, 8; instr="out"); wires=LOOP)
    hpush!(sim, 0, [0xa7]); run!(sim, 600)
    @test hpop!(sim, 0, 1)[1] == 0
    # the input shift counter counts the exchanged bits: `push iffull` fires after 16 of them, not before
    sim = chip_with("""
    .clkdiv 2
    .out 8 1
    .in 16
        pull block
        set x, 15
    l:  xchg pins, 1
        push iffull noblock
        jmp x--, l
        halt
    """; wires=LOOP)
    hpush!(sim, 0, [0xbeef]); run!(sim, 1200)
    @test fstat(sim, 0).rx == 1 && hpop!(sim, 0, 1)[1] == (0xbeef << 1) & 0xffff
end

@testset "XCHG: encoding, and a stalled XCHG does nothing" begin
    p = assemble_text(".out 8 1\n.in 16\n    xchg pins, 3\n    out pins, 3\n    xchg x, 16 crc\n")
    @test p["words"][1] == p["words"][2] | 0x800                     # OUT with bit 11
    @test p["words"][3] & 0xffff == (1 << 13) | (1 << 12) | (1 << 11)  # dst x, CRC, exchange, count 16 as 0
    # with autopull and an empty TX FIFO an XCHG stalls like an OUT: ISR and the pins are untouched until data comes
    sim = chip_with("""
    .clkdiv 2
    .out 8 1
    .in 16
    .shift out=right in=right autopull=8
    .init_pins 0x100 0x100
        set x, 7
    l:  xchg pins, 1
        jmp x--, l
        push block
        halt
    """; wires=LOOP)
    run!(sim, 400)
    @test fstat(sim, 0).rx == 0 && uo(sim) & 1 == 1 && hread!(sim, sm_addr(0, R_CTRL))[1] & 0x4 != 0    # stalled
    hpush!(sim, 0, [0x00]); run!(sim, 600)
    @test hpop!(sim, 0, 1)[1] >> 8 == 0x01                           # only the first sample saw the old level (1)
end

@testset "RX read word: data in [15:0], the FIFO level before the pop in [18:16]" begin
    prog = """
    .clkdiv 2
        set x, 0x111
        mov isr, x
        push block
        set x, 0x222
        mov isr, x
        push block
        set x, 0x333
        mov isr, x
        push block
        halt
    """
    sim = chip_with(prog); run!(sim, 300)
    @test fstat(sim, 0).rx == 3
    # one streaming transfer of five words: three valid ones with levels 3, 2, 1, then level 0
    w = hread!(sim, sm_addr(0, R_RX), 5; inc=false)
    @test [(x >> 16) & 7 for x in w] == [3, 2, 1, 0, 0]
    @test [x & 0xffff for x in w[1:3]] == [0x111, 0x222, 0x333] && all(x -> x & 0xffff == 0, w[4:5])
    @test fstat(sim, 0).rx == 0
    # hdrain!: the same without looking at the level first; hpop! masks the level away
    sim = chip_with(prog); run!(sim, 300)
    @test hdrain!(sim, 0) == [0x111, 0x222, 0x333] && hdrain!(sim, 0) == UInt32[]
    sim = chip_with(prog); run!(sim, 300)
    @test hpop!(sim, 0, 2) == UInt32[0x111, 0x222] && fstat(sim, 0).rx == 1
    # a full FIFO reads level 4; the status register is unchanged
    sim = chip_with(prog * "\n"); run!(sim, 300)
    hwrite!(sim, sm_addr(0, R_CTRL), [0x102]); hwrite!(sim, sm_addr(0, R_CTRL), [0x101])   # run it again from pc 1
    run!(sim, 300)
    @test fstat(sim, 0).rx == 4
    @test (hread!(sim, sm_addr(0, R_RX), 1; inc=false)[1] >> 16) & 7 == 4
end

@testset "RX level: a host that drains by level loses nothing while the SM keeps pushing" begin
    # a counter pushed as fast as the FIFO takes it; the host reads with streaming transfers only (no status read)
    sim = chip_with("""
    .clkdiv 1
        set x, 0
    l:  mov isr, x
        push block
        add x, 1
        jmp l
    """)
    got = UInt32[]
    while length(got) < 300
        append!(got, hdrain!(sim, 0, 6))
    end
    @test got[1:300] == UInt32.(0:299)
end

@testset "SPI controller with XCHG: mode $mode, $n bits, $(msb ? "MSB" : "LSB") first, SCK $(hz / 1e6) MHz" for
        mode in 0:3, (n, msb) in ((8, true), (16, true), (8, false), (12, false), (5, true)), hz in (CLK / 8, 1e6)
    rng = MersenneTwister(100mode + n)
    tx = [rand(rng, 0:(1 << n) - 1) for _ in 1:6]; back = [rand(rng, 0:(1 << n) - 1) for _ in 1:6]
    img = compile_spec(spec(ch("s", "spi_ctrl", SPIP; sck_hz=hz, mode=mode, bits=n, bit_order=msb ? "msb" : "lsb", fast=true)))
    sim = PWSim(); run!(sim, 8)
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    t = GSpiTarget(9, 10, 17, 11; mode=mode, n=n, msb=msb, reply=back); push!(sim.peers, t)
    got = fifo_io(sim, 0)(vcat(UInt32[5], UInt32.(tx)), 6)   # one frame of six words, CS held
    run!(sim, 400)
    @test Int.(got) == back                                  # MISO -> RX FIFO, exactly n bits a word
    @test t.got == tx                                        # TX FIFO -> MOSI
    hz == CLK / 8 && @test img.channels[1]["rates"][1][3] == CLK / 8
end

@testset "SPI controller with XCHG: limits" begin
    @test_throws ErrorException compile_spec(spec(ch("s", "spi_ctrl", SPIP; sck_hz=7e6, fast=true)))     # > clock / 8
    @test_throws ErrorException compile_spec(spec(ch("s", "spi_ctrl", SPIP; sck_hz=4e6)))                # 4.6 loop: clock / 32
    old = compile_spec(spec(ch("s", "spi_ctrl", SPIP; sck_hz=1e6)))
    @test !any(w -> (w >> 27) == 3 && (w >> 11) & 1 == 1, old.programs[1]["words"])
end

@testset "JTAG with XCHG: 2 ticks per bit, TCK = clock / 8 ($(CLK / 8 / 1e6) MHz), TDO delay $dly clocks" for dly in (0, 2, 5)
    t1 = Tap(4, 0x4ba00477; state=:pausedr); t2 = Tap(5, nothing; user=0x5aa5, state=:shir); t3 = Tap(8, 0x16400fdd)
    sim, c, h, img = jtag_fast(CLK / 8, [t1, t2, t3]; tdo_delay=dly)
    @test jtag_chain!(h) == Any[0x16400fdd, nothing, 0x4ba00477]
    @test jtag_ir!(h, 0xff | (2 << 8) | (15 << 13), 17) == 1 | (1 << 8) | (1 << 13)
    @test jtag_dr!(h, Int(0xc3d2) << 1, 18) == Int(0x5aa5) << 1
    @test jtag_dr!(h, 0, 18) == Int(0xc3d2) << 1
    run!(sim, 4000)
    @test c.violations == 0                                # TMS / TDI stable 2 clocks either side of rising TCK
    @test minimum(c.periods) == 8 && c.min_high == 4 && c.min_low == 4
    @test length(img.programs[1]["words"]) == 35               # the same size as the 4-tick program
end

@testset "JTAG with XCHG: beyond the bound, other rates, and the 4.6 program beside it" begin
    sim, c, h, _ = jtag_fast(CLK / 8, [Tap(6, 0x0ba02477)]; tdo_delay=6)       # one clock too late
    jtag_reset!(h)
    @test jtag_dr!(h, 0, 32) != 0x0ba02477
    for (hz, clk, per) in ((1e6, CLK, 50), (3.125e6, CLK, 16), (6e6, 48e6, 8))
        tap = Tap(4, 0x4ba00477; user=0x1234)
        sim, c, h, _ = jtag_fast(hz, [tap]; clk=clk)
        jtag_reset!(h)
        @test jtag_dr!(h, 0, 32) == 0x4ba00477 && jtag_ir!(h, 2, 4) == 1
        @test jtag_dr!(h, 0xbeef, 16) == 0x1234 && jtag_dr!(h, 0, 16) == 0xbeef
        run!(sim, 4000)
        @test c.violations == 0 && per - 4 <= minimum(c.periods) <= per
    end
    @test_throws ErrorException compile_spec(spec(ch("d", "jtag_ctrl", JP; tck_hz=7e6, fast=true)))          # > clock / 8
    @test_throws ErrorException compile_spec(spec(ch("d", "jtag_ctrl", merge(JP, Dict("rtck" => "ui1")); tck_hz=1e6, fast=true)))
    # without fast the program is the 4.6 one, word for word free of XCHG
    old = compile_spec(spec(ch("d", "jtag_ctrl", JP; tck_hz=1e6)))
    @test !any(w -> (w >> 27) == 3 && (w >> 11) & 1 == 1, old.programs[1]["words"])
end

end
