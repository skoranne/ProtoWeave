# Version 4.9: the four defects of 4.8 that the review and the third-party models found, each with the test that would
# have found it; directed tests of instructions and registers whose deliberate faults no suite caught (jx/mutate.jl);
# and the protocol compiler's checks of its input.
#   julia --project=. jx/test_v49.jl
include(joinpath(@__DIR__, "pw_sim.jl"))
include(joinpath(@__DIR__, "peers_radio.jl"))
include(joinpath(@__DIR__, "pwc", "ProtoWeaveCompiler.jl"))
using .PWC
using Test

fresh() = (s = PWSim(); run!(s, 8); s)
"Assemble `text`, run it on SM0 of a fresh chip for `n` clocks."
function sm_run(text, n=400; push=UInt32[], sim=fresh())
    p = assemble_text(text); load!(sim, p, 0; start=false)
    isempty(push) || hpush!(sim, 0, push)
    hwrite!(sim, sm_addr(0, R_CTRL), [0x1]); run!(sim, n)
    return sim
end
reg(sim, r; sm=0) = hread!(sim, sm_addr(sm, r))[1]
ch(n, p, pins; kw...) = merge(Dict{String,Any}("name" => n, "protocol" => p, "pins" => pins), Dict{String,Any}(string(k) => v for (k, v) in kw))
spec(cs...; clk=50e6) = Dict("clock_hz" => clk, "channels" => collect(cs))
apply!(sim, img) = apply_image((a, w) -> hwrite!(sim, a, w), img)
loop!(sim) = push!(sim.peers, s -> (s.peer_ui = (s.peer_ui & 0x1e) | (uo(s) & 0x01)))     # uo0 -> ui0

@testset "version 4.9: the four defects of 4.8" begin
    @testset "RX FIFO: a word that arrives while the empty FIFO is read is not lost" begin
        lost = 0
        for delay in 0:16:1500
            sim = sm_run(".clkdiv 1\n pull block\n mov x, osr\nl: jmp x--, l\n set y, 5\n mov isr, y\n push block\n halt", 0; push=[delay])
            got = UInt32[]
            for _ in 1:8; append!(got, hdrain!(sim, 0, 1)); end
            lost += got != [5]
        end
        @test lost == 0
        for period in (4, 16)                                        # a counter, drained in streaming transfers
            sim = sm_run(".clkdiv $period\n set x, 0\nl: mov isr, x\n push block\n add x, 1 [31]\n jmp l", 0)
            got = UInt32[]
            for _ in 1:25; append!(got, hdrain!(sim, 0, 5)); end
            @test got == 0:length(got)-1 && length(got) > 20
        end
    end
    @testset "a write to an unmapped address does not hold up register reads" begin
        for a in (0x440, 0x47f, 0x4d0, 0x4ff, 0x500, 0x8000)
            sim = fresh(); hwrite!(sim, sm_addr(2, R_X), [0x5678]); hwrite!(sim, a, [0xdead])
            @test reg(sim, R_X; sm=2) == 0x5678
        end
    end
    @testset "lane: a frame longer than the buffer sets the overflow flag, also when the next quarter's SM runs" begin
        function frame(n, busy)
            sim = fresh(); loop!(sim)
            apply!(sim, compile_spec(spec(ch("l", "lane", Dict("tx_p" => "uo0", "rx_p" => "ui0"); code="manchester", bit_rate=10e6, rx_timing=6,
                sync=0xD5550000, sync_mask=0xffff0000, rx_idle_clocks=7, tx_end=[1, 6, 0, 0], crc=Dict("bytes" => 4, "tx_skip_bytes" => 8)); clk=40e6)))
            busy && load!(sim, assemble_text(".clkdiv 1\nl: jmp l"), 0)
            d = vcat(fill(0x55, 7), 0xd5, UInt8.((1:n-4) .* 37 .% 251)); while length(d) % 4 != 0; push!(d, 0); end
            hwrite!(sim, 0x200, collect(reinterpret(UInt32, d)))
            hwrite!(sim, L_RX, [0x80000000 | UInt32(0x400) << 16 | UInt32(0x3fc)])                  # 16-byte buffer
            hwrite!(sim, L_TX, [0x80000000 | UInt32(0x200) << 16 | UInt32(n + 4)]); run!(sim, (n + 20) * 32 + 2000)
            st = hread!(sim, L_STAT)[1]
            return st >> 16 == 8n && (st >> 3) & 3 == 3, (st >> 5) & 1 == 1
        end
        for busy in (false, true), n in (12, 15, 16, 17, 19, 20, 23, 24, 28)
            @test frame(n, busy) == (true, n > 16)
        end
    end
    @testset "restart clears ISR: no old bits in the first word" begin
        sim = sm_run(".shift in=left\n set x, 0x1fff\n in x, 7\nh: jmp h")
        @test reg(sim, R_W) >> 16 == 0x7f
        hwrite!(sim, sm_addr(0, R_CTRL), [0x2]); @test reg(sim, R_W) >> 16 == 0
    end
end

@testset "instructions and registers (faults no other suite caught)" begin
    @testset "ALU: shifts and their carry" begin
        for (op, a, b) in (("shl", 0x1801, 4), ("shl", 0x0801, 4), ("shr", 0x0018, 4), ("shr", 0x0017, 4), ("shl", 0x1fff, 0), ("shr", 0x1fff, 0))
            sim = sm_run(" set x, $a\n $op x, $b\n mov y, status\n halt")
            r = op == "shl" ? (a << b) & 0xffff : a >> b
            c = b != 0 && (op == "shl" ? (a >> (16 - b)) & 1 : (a >> (b - 1)) & 1) == 1
            @test reg(sim, R_X) == r && (reg(sim, R_Y) >> 9) & 1 == c
        end
    end
    @testset "MOV: byte swap, time" begin
        @test reg(sm_run(" set x, 0x1234\n mov y, bswap x\n halt"), R_Y) == 0x3412
        sim = sm_run(".clkdiv 1\n mov x, time\n mov y, time\n halt")
        @test (reg(sim, R_Y) - reg(sim, R_X)) & 0xffff == 4 && reg(sim, R_X) != 0
    end
    @testset "PULL ifempty, restart empties OSR" begin
        for (n, want) in ((4, 0x0123), (16, 0xbeef))                 # OSR 0x1234 with 4 bits taken stays; empty: refilled
            sim = sm_run(".shift out=right\n pull block\n out null, $n\n pull ifempty block\n mov y, osr\n halt"; push=[0x1234, 0xbeef])
            @test reg(sim, R_Y) == want
        end
        sim = sm_run("t: jmp !osre, full\n set x, 1\n halt\nfull: set x, 2\n halt\ngo: pull block\n out null, 4\n halt", 0; push=[0x1234])
        hwrite!(sim, sm_addr(0, R_CTRL), [5 << 8 | 0x3]); run!(sim, 200)
        hwrite!(sim, sm_addr(0, R_CTRL), [0x3]); run!(sim, 200)
        @test reg(sim, R_X) == 1
    end
    @testset "CRC unit: MSB first; a stalled autopush IN counts its bit once" begin
        ref(bits, poly, crc, msb) = (for b in bits
            fb = (msb ? (crc >> 31) & 1 : crc & 1) ⊻ b; crc = msb ? (crc << 1) & 0xffffffff : crc >> 1; fb == 1 && (crc ⊻= poly)
        end; crc)
        bits = [1, 0, 1, 1, 0, 0, 1, 1, 1, 0]
        feed = join([" set x, $b\n crc x\n" for b in bits])
        @test reg(sm_run(".crc poly=0x04C11DB7 width=32 msb init=0xFFFFFFFF\n$feed halt", 1200), R_CRC) == ref(bits, 0x04C11DB7, 0xffffffff, true)
        sim = sm_run(".shift in=left autopush=1\n.crc poly=0xEDB88320 width=32 init=0xFFFFFFFF\n set x, 1\n" * " in x, 1, crc\n"^5 * " halt", 600)
        @test fstat(sim, 0).rx == 4 && reg(sim, R_CRC) == ref(ones(Int, 4), 0xEDB88320, 0xffffffff, false)
        hpop!(sim, 0, 1); run!(sim, 200)
        @test reg(sim, R_CRC) == ref(ones(Int, 5), 0xEDB88320, 0xffffffff, false)
    end
    @testset "side-set to directions; open drain releases a pin that drives 1" begin
        sim = sm_run(".sideset uio2 1 pindirs\n set x, 0 side 1\n halt")
        @test hread!(sim, G_PINOE)[1] & 0x04 == 0x04 && hread!(sim, G_PINOUT)[1] & 0x04 == 0
        sim = fresh(); hwrite!(sim, G_OD, [0x01]); hwrite!(sim, G_PINOUT, [0x01, 0x03]); run!(sim, 4)
        @test pads(sim)[3] & 0x03 == 0x02
        hwrite!(sim, G_PINOUT, [0x00]); run!(sim, 4); @test pads(sim)[3] & 0x03 == 0x03
    end
    @testset "a push to a full TX FIFO is dropped; a running program cannot be overwritten; FENCE" begin
        sim = sm_run(" halt", 0); hwrite!(sim, sm_addr(0, R_CTRL), [0]); hpush!(sim, 0, UInt32[1, 2, 3, 4, 5])
        @test fstat(sim, 0).tx == 4
        p = assemble_text("l: pull block\n mov isr, osr\n push block\n jmp l"); load!(sim, p, 0; start=false)
        hpush!(sim, 0, UInt32[1, 2, 3, 4, 5]); hwrite!(sim, sm_addr(0, R_CTRL), [1]); run!(sim, 400)
        @test hpop!(sim, 0, 4) == 1:4
        w = UInt32(p["words"][2]); hwrite!(sim, 1, [~w]); run!(sim, 40); hwrite!(sim, G_SMEN, [0]); run!(sim, 40)
        @test hread!(sim, 1)[1] == w
        hwrite!(sim, 0x4b7, [0x1]); hwrite!(sim, G_SMEN, [0x3]); @test hread!(sim, G_SMEN)[1] == 0x2
    end
    @testset "a pin write of an SM beats a host PINOUT write of the same clock" begin
        prog(n) = ".clkdiv 1\n set x, $n\nl: jmp x--, l\n setp uo0, 1\n halt"; hits = 0
        function race(n, phase)                                      # clocks at which each write shows, the final level
            sim = sm_run(prog(n), phase); th = Ref(-1); tsm = Ref(-1)
            push!(sim.peers, s -> ((uo(s) & 2 == 2) && th[] < 0 && (th[] = s.cyc); (uo(s) & 1 == 1) && tsm[] < 0 && (tsm[] = s.cyc)))
            hwrite!(sim, G_PINOUT, [0x0200]); run!(sim, 400)
            return tsm[], th[], uo(sim) & 1
        end
        a, h, _ = race(100, 0); n0 = 100 + (h - a) ÷ 4               # the SM's write moves 4 clocks per count
        for n in n0-2:n0+2, phase in 0:3
            a, h, v = race(n, phase)
            a == h && (hits += 1); a >= h && @test v == 1
        end
        @test hits > 0
    end
    @testset "SMEN phase reset of a running machine never executes a skipped fetch" begin
        old = MEN_X[]; MEN_X[] = true                                 # a disabled SRAM returns garbage
        function after(garbage, div, d)
            MEN_X[] = garbage
            sim = sm_run(".clkdiv $div\n set x, 0\nl: add x, 1\n add y, 3\n add z, 5\n jmp l", 100)
            run!(sim, d); hwrite!(sim, G_SMEN, [0x101]); run!(sim, 8 * 4 * div + 13); s = sim.s; k = findfirst(m -> m.en, s.sm)
            return [(m.pc, m.x, m.y, m.z, m.en) for m in s.sm], s.slot, k
        end
        for div in (2, 3, 7), d in 0:4div; @test after(true, div, d) == after(false, div, d); end
        MEN_X[] = old
    end
    @testset "lane: invert, stuffing error, aborts" begin
        wave(m) = (sim = fresh(); hwrite!(sim, L_MODE, UInt32[UInt32(7) << 16 | m, 8]); hwrite!(sim, 0x200, [0x5a3c96f1]);
                   hwrite!(sim, L_TX, [0x80000000 | UInt32(0x200) << 16 | 4]); w = Int[]; for _ in 1:330; cycle!(sim); push!(w, uo(sim) & 1); end; w)
        a, b = wave(0x0), wave(0x4); k = findfirst(==(1), a[1:end])
        @test any(==(1), a) && count(i -> a[i] != b[i], eachindex(a)) >= 200
        for ones_ in (6, 7)
            sim = fresh(); hwrite!(sim, L_MODE, UInt32[UInt32(8) << 24 | UInt32(7) << 16 | 0x8, UInt32(16) << 16])
            hwrite!(sim, L_SYNC, UInt32[0x80000000, 0xff000000, UInt32(60) << 16])
            hwrite!(sim, L_RX, [0x80000000 | UInt32(0x400) << 16 | 0x300])
            seq = vcat(zeros(Int, 9), 1, 0, ones(Int, ones_), 0, 1, 0, 0); c0 = sim.cyc
            push!(sim.peers, s -> (i = (s.cyc - c0) ÷ 8 + 1; s.peer_ui = (s.peer_ui & 0x1e) | UInt8(i <= length(seq) ? seq[i] : 0)))
            run!(sim, 8 * 40); @test (hread!(sim, L_STAT)[1] >> 6) & 1 == (ones_ == 7)
        end
        sim = fresh(); hwrite!(sim, L_SYNC, UInt32[0xa5a5a5a5, 0xffffffff]); hwrite!(sim, L_MODE, UInt32[UInt32(255) << 16, 8]); hwrite!(sim, L_TX, [0x80000000 | UInt32(0x200) << 16 | 0xfff])
        hwrite!(sim, L_RX, [0x80000000 | UInt32(0x400) << 16 | 0x300]); @test hread!(sim, L_STAT)[1] & 3 == 3
        hwrite!(sim, L_STAT, [0x40000000]); @test hread!(sim, L_STAT)[1] & 3 == 1
        hwrite!(sim, L_STAT, [0x80000000]); @test hread!(sim, L_STAT)[1] & 3 == 0
    end
end

@testset "protocol compiler: input checks, clean start" begin
    u(; kw...) = ch("u", "uart_tx", Dict("tx" => "uo0"); kw...)
    for sm in (-1, 4, 7); @test_throws "0..3" compile_spec(spec(u(baud=9600, sm=sm))); end
    @test_throws "partiy" compile_spec(spec(u(baud=9600, partiy="even")))
    rad(t) = ch("r", "radio", Dict("p" => "uo0", "key" => "v0"); carrier_hz=13.56e6, tune=t)
    @test_throws "tune" compile_spec(spec(rad(300)))
    spi = Dict("sck" => "uo1", "mosi" => "uo1", "miso" => "ui1", "cs" => "uo3")
    @test any(w -> occursin("uo1", w), compile_spec(spec(ch("s", "spi_ctrl", spi; sck_hz=1e6))).warnings)
    # the lane's receive timing field is 8 bits: clamped where that works, refused where it does not
    lane(code, units) = compile_spec(spec(ch("l", "lane", Dict("tx_p" => "uo0", "rx_p" => "ui0"); code=code, bit_rate=50e6 / (code == "manchester" ? 2units : units),
        sync=0xD5550000, sync_mask=0xffff0000, rx_idle_clocks=12units, tx_end=[1, 40, 0, 0], crc=Dict("bytes" => 4, "tx_skip_bytes" => 8))))
    for (code, units) in (("manchester", 85), ("manchester", 86), ("manchester", 127), ("nrz", 255), ("nrz", 256), ("nrzi", 256))
        sim = fresh(); loop!(sim); apply!(sim, lane(code, units))
        d = vcat(fill(0x55, 7), 0xd5, UInt8.((1:16) .* 37 .% 251))
        hwrite!(sim, 0x200, collect(reinterpret(UInt32, d))); hwrite!(sim, L_RX, [0x80000000 | UInt32(0x400) << 16 | 0x300])
        hwrite!(sim, L_TX, [0x80000000 | UInt32(0x200) << 16 | 24]); run!(sim, 30 * 8 * 2 * units + 20units + 3000)
        @test hread!(sim, 0x300, 4) == collect(reinterpret(UInt32, d))[3:6]              # (NRZ counts idle bits, so no CRC verdict)
    end
    @test_throws "127" lane("manchester", 128)
    # an image stops what the one before it left running: radio, lane, learned engine
    sim = fresh(); apply!(sim, compile_spec(spec(ch("c", "uart_tx", Dict("tx" => "v0"); baud=9600), rad(40)))); @test sim.s.radio.txen
    hwrite!(sim, L_MODE, UInt32[UInt32(249) << 16, 8]); hwrite!(sim, L_TX, [0x80000000 | UInt32(0x200) << 16 | 0xfff]); hwrite!(sim, 0x4a0, [2])
    apply!(sim, compile_spec(spec(u(baud=115200)))); run!(sim, 3000)
    @test all(_ -> (run!(sim, 7); uo(sim) & 1 == 1), 1:40) && hread!(sim, L_STAT)[1] & 1 == 0 && hread!(sim, 0x4a0)[1] & 7 == 0
end
