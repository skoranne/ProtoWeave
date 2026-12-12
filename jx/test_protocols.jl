# Golden-model protocol tests (barrel build: every SM steps once per TS = NSM clocks, so all peer bit periods and
# waits are TS times the single-SM numbers): the JuliaXLS source (pw_step) runs the assembled programs against independent
# protocol peers (peers.jl). Every host access goes through the bit-level host SPI port.
#   julia --project=<JuliaXLS> jx/test_protocols.jl [--trace DIR]
include(joinpath(@__DIR__, "pw_sim.jl"))
include(joinpath(@__DIR__, "peers.jl"))
using Test, Random

const PROG = joinpath(@__DIR__, "..", "programs")
prog(name; kw...) = assemble(joinpath(PROG, name * ".pws"); kw...)
setdiv!(p, d) = (p["regs"]["clkdiv"] = round(Int, d * 256) << 8; p)
const TS = NSM

# Keep the TX FIFO topped up from `words` and drain the RX FIFO, until all words are sent and `nrx` words came back.
function stream!(sim, sm, words, nrx; maxc=8_000_000, step=200)
    q = collect(words); got = UInt32[]
    c0 = sim.cyc
    while (!isempty(q) || length(got) < nrx) && sim.cyc - c0 < maxc
        st = fstat(sim, sm)
        k = min(4 - st.tx, length(q))
        k > 0 && (hpush!(sim, sm, q[1:k]); deleteat!(q, 1:k))
        st.rx > 0 && append!(got, hpop!(sim, sm, st.rx))
        run!(sim, step)
    end
    return got
end

results = Dict{String,Any}()

@testset "ProtoWeave golden model" begin
    @testset "host interface" begin
        sim = PWSim(); run!(sim, 8)
        @test hread!(sim, G_ID)[1] == 0x4A585057
        hwrite!(sim, sm_addr(1, R_X), [0x1234, 0x5678, 0x9abc]; inc=true)
        @test hread!(sim, sm_addr(1, R_X), 3) == UInt32[0x1234, 0x5678, 0x9abc]
        words = rand(MersenneTwister(1), UInt32, 256)
        hwrite!(sim, 1 << 8, words)
        @test hread!(sim, 1 << 8, 256) == words
        @test sim.mem[257:512] == words
        hwrite!(sim, 3 << 8, reverse(words))                       # SM3's program store is the top quarter
        @test hread!(sim, 3 << 8, 256) == reverse(words) && sim.mem[769:1024] == reverse(words)
        for k in 0:3                                               # four independent register files
            hwrite!(sim, sm_addr(k, R_Y), [0x100 + k])
        end
        @test [hread!(sim, sm_addr(k, R_Y))[1] for k in 0:3] == UInt32[0x100, 0x101, 0x102, 0x103]
        @test hread!(sim, G_SMEN)[1] == 0
        hwrite!(sim, G_PINOUT, [0x0000_5a00]); run!(sim, TS * (4))
        @test uo(sim) & 0x7f == 0x5a
    end

    @testset "UART TX 8N1" begin
        sim = PWSim(); run!(sim, 8)
        p = setdiv!(prog("uart_tx"), 2)                          # 16 clocks per bit
        load!(sim, p, 0)
        rx = UartRx(8, TS * 16.0); push!(sim.peers, rx)
        msg = collect(codeunits("ProtoWeave UART 8N1 \x00\xff\x55\xaa"))
        stream!(sim, 0, msg, 0); run!(sim, TS * (400))
        @test rx.bytes == msg
        @test isempty(rx.errors)
        results["uart_tx"] = (bytes=length(rx.bytes), errors=length(rx.errors))
    end

    @testset "UART RX 8N1 (baud mismatch +-2%)" begin
        for (per, div) in ((160.0, 20), (163.2, 20), (156.8, 20), (400.0, 50))
            sim = PWSim(); run!(sim, 8)
            load!(sim, setdiv!(prog("uart_rx"), div), 0)
            data = rand(MersenneTwister(7), UInt8, 24)
            tx = UartTx(16, TS * per, data; gap=1); push!(sim.peers, tx)
            got = stream!(sim, 0, UInt32[], length(data))
            @test UInt8.((got .>> 8) .& 0xff) == data
            @test (sim.s.pout >> 24) & 1 == 0                    # no framing error flag
        end
        # framing error / break: the line held low for 12 bit times -> flag on v0, no byte pushed
        sim = PWSim(); run!(sim, 8)
        load!(sim, setdiv!(prog("uart_rx"), 2), 0)
        drive!(sim, 16, false); run!(sim, TS * (16 * 12)); drive!(sim, 16, true); run!(sim, TS * (300))
        @test (sim.s.pout >> 24) & 1 == 1
        @test fstat(sim, 0).rx == 0
    end

    @testset "SPI controller mode $mode" for mode in 0:3
        cpol, cpha = mode >> 1, mode & 1
        sim = PWSim(); run!(sim, 8)
        p = setdiv!(prog("spi_ctrl"; defs=Dict("CPOL" => cpol, "CPHA" => cpha)), 2)
        load!(sim, p, 1)
        reply = rand(MersenneTwister(mode), UInt8, 10)
        t = SpiTarget(9, 10, 17, 11; mode=mode, reply=reply); push!(sim.peers, t)
        data = rand(MersenneTwister(100 + mode), UInt8, 10)
        got = stream!(sim, 1, vcat(UInt32(length(data) - 1), UInt32.(data)), length(data))
        run!(sim, TS * (200))
        @test t.got == data
        @test UInt8.(got .& 0xff) == reply
        @test t.frames == 1
        @test pin_level(sim, 9) == (cpol == 1)                  # SCK back at its idle level
        results["spi_mode$mode"] = (sent=length(t.got), received=length(got))
    end

    @testset "I2C controller (stretch=$stretch)" for stretch in (0, 40)
        sim = PWSim(); run!(sim, 8)
        load!(sim, setdiv!(prog("i2c_ctrl"), 4), 1)
        t = I2cTarget(1, 0, 0x50; stretch=stretch); push!(sim.peers, t)
        S, P, R, N = 1, 2, 4, 8
        # write 0xAB, 0xCD at register 0x10, then read them back with a repeated START
        cmds = UInt32[(UInt32(0xA0) << 8) | S, UInt32(0x10) << 8, UInt32(0xAB) << 8, (UInt32(0xCD) << 8) | P,
                      (UInt32(0xA0) << 8) | S, UInt32(0x10) << 8, (UInt32(0xA1) << 8) | S, R, R | N | P]
        got = stream!(sim, 1, cmds, length(cmds))
        run!(sim, TS * (400))
        @test t.mem[0x11] == 0xAB && t.mem[0x12] == 0xCD
        @test got[1:7] == zeros(UInt32, 7)                      # all bytes ACKed
        @test UInt8.(got[8:9] .& 0xff) == UInt8[0xAB, 0xCD]
        @test sim.contention == 0
        # NACK from an absent address
        hpush!(sim, 1, UInt32[(UInt32(0x42) << 8) | S | P]); run!(sim, TS * (3000))
        @test hpop!(sim, 1, 1)[1] & 1 == 1
        results["i2c_stretch$stretch"] = (log=join(t.log, " "),)
    end

    @testset "two protocols concurrently + live reprogramming" begin
        sim = PWSim(); run!(sim, 8)
        load!(sim, setdiv!(prog("uart_tx"), 2), 0)
        load!(sim, setdiv!(prog("spi_ctrl"), 2), 1)
        urx = UartRx(8, TS * 16.0); spi = SpiTarget(9, 10, 17, 11; reply=UInt8[1, 2, 3, 4, 5, 6])
        append!(sim.peers, [urx, spi])
        hpush!(sim, 0, codeunits("xyz")); hpush!(sim, 1, UInt32[2, 0x11, 0x22, 0x33])
        run!(sim, TS * (6000))
        @test urx.bytes == codeunits("xyz")
        @test spi.got == UInt8[0x11, 0x22, 0x33]
        @test UInt8.(hpop!(sim, 1, 3) .& 0xff) == UInt8[1, 2, 3]
        # SM0 becomes a UART receiver while SM1 keeps running SPI ...
        load!(sim, setdiv!(prog("uart_rx"), 2), 0)
        utx = UartTx(16, TS * 16.0, codeunits("abc"); gap=2); push!(sim.peers, utx)
        hpush!(sim, 1, UInt32[2, 0x44, 0x55, 0x66])
        run!(sim, TS * (6000))
        @test UInt8.((hpop!(sim, 0, 3) .>> 8) .& 0xff) == codeunits("abc")
        @test spi.got == UInt8[0x11, 0x22, 0x33, 0x44, 0x55, 0x66]
        @test UInt8.(hpop!(sim, 1, 3) .& 0xff) == UInt8[4, 5, 6]
        # ... then SM1 becomes an I2C controller while SM0 keeps receiving UART
        load!(sim, setdiv!(prog("i2c_ctrl"), 4), 1)
        i2c = I2cTarget(1, 0, 0x50); push!(sim.peers, i2c)
        utx2 = UartTx(16, TS * 16.0, codeunits("de"); gap=2); push!(sim.peers, utx2)
        hpush!(sim, 1, UInt32[(UInt32(0xA0) << 8) | 1, UInt32(0x05) << 8, (UInt32(0x99) << 8) | 2])
        run!(sim, TS * (6000))
        @test i2c.mem[6] == 0x99
        @test hpop!(sim, 1, 3) == zeros(UInt32, 3)                # three I2C ACKs
        @test UInt8.((hpop!(sim, 0, 2) .>> 8) .& 0xff) == codeunits("de")
        @test sim.contention == 0
    end
    @testset "four protocols concurrently" begin
        sim = PWSim(); run!(sim, 8)
        load!(sim, setdiv!(prog("uart_tx"), 2), 0)
        load!(sim, setdiv!(prog("spi_ctrl"), 2), 1)
        load!(sim, setdiv!(prog("i2c_ctrl"), 4), 2)
        load!(sim, setdiv!(prog("uart_rx"), 2), 3)
        urx = UartRx(8, TS * 16.0); spi = SpiTarget(9, 10, 17, 11; reply=UInt8[7, 8, 9])
        i2c = I2cTarget(1, 0, 0x50); utx = UartTx(16, TS * 16.0, codeunits("RX!"); gap=2)
        append!(sim.peers, [urx, spi, i2c, utx])
        hpush!(sim, 0, codeunits("TX4")); hpush!(sim, 1, UInt32[2, 0xA1, 0xB2, 0xC3])
        hpush!(sim, 2, UInt32[(UInt32(0xA0) << 8) | 1, UInt32(0x09) << 8, (UInt32(0x5C) << 8) | 2])
        run!(sim, TS * 6000)
        @test urx.bytes == codeunits("TX4") && isempty(urx.errors)
        @test spi.got == UInt8[0xA1, 0xB2, 0xC3]
        @test UInt8.(hpop!(sim, 1, 3) .& 0xff) == UInt8[7, 8, 9]
        @test i2c.mem[10] == 0x5C
        @test hpop!(sim, 2, 3) == zeros(UInt32, 3)
        @test UInt8.((hpop!(sim, 3, 3) .>> 8) .& 0xff) == codeunits("RX!")
        @test sim.contention == 0
        @test hread!(sim, G_SMEN)[1] == 0x0f
    end
end

@testset "stretch examples" begin
    @testset "UART TX 8E1 / 8O1 (ALU parity)" for odd in (0, 1)
        sim = PWSim(); run!(sim, 8)
        load!(sim, setdiv!(prog("uart_tx_8e1"; defs=Dict("ODD" => odd)), 2), 0)
        # 11-bit frames: sample start, 8 data, parity, stop with an independent receiver model
        rx = UartRx(8, TS * 16.0; parity=odd == 1 ? :odd : :even); push!(sim.peers, rx)   # checks the parity bit
        msg = UInt8[0x00, 0x01, 0x7f, 0x80, 0xa5, 0xff, 0x3c]
        stream!(sim, 0, msg, 0); run!(sim, TS * (600))
        @test rx.bytes == msg
        @test isempty(rx.errors)
    end
    @testset "CRC-32 engine" begin
        sim = PWSim(); run!(sim, 8)
        load!(sim, prog("crc32"), 1)
        msg = collect(codeunits("123456789"))
        stream!(sim, 1, msg, 0); run!(sim, TS * (100))
        crc = ~hread!(sim, sm_addr(1, R_CRC))[1]
        @test crc == 0xCBF43926                                   # the CRC-32 check value
        @test (sim.s.pout >> 25) & 1 == 0
        stream!(sim, 1, [UInt8((crc >> (8k)) & 0xff) for k in 0:3], 0); run!(sim, TS * (100))
        @test hread!(sim, sm_addr(1, R_CRC))[1] == 0xDEBB20E3     # residue
        @test (sim.s.pout >> 25) & 1 == 1                         # jmp crcok fired -> v1
    end
end
