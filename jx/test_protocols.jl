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

# USB low-speed device on one state machine (programs/usb_ls_dev.pws) against the USB host model in peers.jl.
# 8 SM ticks per bit (TS * 8 clocks); the host SPI runs at clk/8 so that it can drain the RX FIFO in real time.
@testset "USB low-speed device" begin
    half0 = HALF[]; HALF[] = 4
    P = TS * 8.0
    function usb_dev(; period=P)
        sim = PWSim(); sim.pull = 0xfe; run!(sim, 8)            # D+ pull-down at the host, D- pull-up at the device
        load!(sim, prog("usb_ls_dev"), 0)
        h = UsbHost(0, 1, period); push!(sim.peers, h)
        run!(sim, 1000)
        return sim, h
    end
    function stage!(sim, pid, payload)                          # IN reply: header, then the data words
        n = length(payload)
        hpush!(sim, 0, UInt32[pid | (n == 0 ? 0 : (8n - 1) << 8)])
        run_until!(s -> fstat(s, 0).tx == 0, sim, 20_000)          # the idle loop moved the header into OSR
        w = [UInt32(payload[2k+1]) | (2k + 2 <= n ? UInt32(payload[2k+2]) << 8 : 0x0) for k in 0:cld(n, 2)-1]
        isempty(w) || hpush!(sim, 0, w)
    end
    function drain!(sim, h, got; ndev=0, maxc=200_000)            # run, draining the RX FIFO like a real host
        c0 = sim.cyc
        while sim.cyc - c0 < maxc
            st = fstat(sim, 0)
            st.rx > 0 && append!(got, hpop!(sim, 0, st.rx))
            idle = !h.busy && !h.rbusy && isempty(h.queue) && length(h.rx) >= ndev
            idle && st.rx == 0 && sim.cyc - h.free_at > 40 * P && break
            run!(sim, 40)
        end
        return usb_rx_packets(got)
    end
    good_turnaround(p) = 2 <= p.turnaround <= 7.5

    @testset "IN -> staged DATA1 (8 bytes, bit stuffing), host ACK" begin
        sim, h = usb_dev(); got = UInt32[]
        payload = UInt8[0xff, 0xff, 0x01, 0x80, 0x00, 0x3f, 0xfe, 0x55]
        stage!(sim, 0x4b, payload)
        usb_send!(h, usb_token(0x69, 0, 0))
        pk = drain!(sim, h, got; ndev=1)
        @test length(h.rx) == 1
        d = h.rx[1]
        @test d.err == "" && d.bytes == usb_data(0x4b, payload)
        @test good_turnaround(d) && d.jitter == 0
        usb_send!(h, UInt8[0xd2])                               # the host's ACK
        pk = drain!(sim, h, got; ndev=1)
        @test [p.bytes for p in pk] == [usb_token(0x69, 0, 0), UInt8[0xd2]]
        @test sim.contention == 0
    end

    @testset "IN with nothing staged -> NAK, then odd-length DATA0" begin
        sim, h = usb_dev(); got = UInt32[]
        usb_send!(h, usb_token(0x69, 3, 1))
        drain!(sim, h, got; ndev=1)
        @test h.rx[1].bytes == UInt8[0x5a] && good_turnaround(h.rx[1])
        stage!(sim, 0xc3, UInt8[0x12, 0x34, 0x56])
        usb_send!(h, usb_token(0x69, 3, 1))
        drain!(sim, h, got; ndev=2)
        @test h.rx[2].bytes == usb_data(0xc3, UInt8[0x12, 0x34, 0x56]) && good_turnaround(h.rx[2])
        @test sim.contention == 0
    end

    @testset "IN -> zero-length DATA1" begin
        sim, h = usb_dev(); got = UInt32[]
        stage!(sim, 0x4b, UInt8[])
        usb_send!(h, usb_token(0x69, 5, 0))
        drain!(sim, h, got; ndev=1)
        @test h.rx[1].bytes == UInt8[0x4b, 0x00, 0x00] && good_turnaround(h.rx[1])
    end

    @testset "SETUP + DATA0 (GET_DESCRIPTOR) -> ACK, RX FIFO drained over SPI" begin
        sim, h = usb_dev(); got = UInt32[]
        req = UInt8[0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00]
        usb_send!(h, usb_token(0x2d, 0, 0)); usb_send!(h, usb_data(0xc3, req); gap=3)
        pk = drain!(sim, h, got; ndev=1)
        @test h.rx[1].bytes == UInt8[0xd2] && good_turnaround(h.rx[1])
        @test [p.bytes for p in pk] == [usb_token(0x2d, 0, 0), usb_data(0xc3, req)]
        @test pk[2].crcok && !pk[2].err
        @test sim.contention == 0
    end

    @testset "corrupted DATA0 -> no handshake" begin
        sim, h = usb_dev(); got = UInt32[]
        bad = usb_data(0xc3, UInt8[1, 2, 3, 4]); bad[end] ⊻= 0x40
        usb_send!(h, usb_token(0xe1, 0, 2)); usb_send!(h, bad; gap=3)
        pk = drain!(sim, h, got; maxc=60_000)
        @test isempty(h.rx)
        @test length(pk) == 2 && pk[2].bytes == bad && !pk[2].crcok
    end

    # USB 1.1: a host's low-speed bit rate is within +-0.05 %; the device does not resynchronise after SYNC
    @testset "host bit rate $(ppm) ppm: OUT + DATA1 with stuffing -> ACK" for ppm in (-2500, 2500)
        sim, h = usb_dev(; period=P * (1 + ppm / 1e6)); got = UInt32[]
        data = UInt8[0xff, 0xff, 0xff, 0x00, 0x7e, 0xff, 0x81, 0xff]
        usb_send!(h, usb_token(0xe1, 9, 1)); usb_send!(h, usb_data(0x4b, data); gap=3)
        pk = drain!(sim, h, got; ndev=1)
        @test length(h.rx) == 1 && h.rx[1].bytes == UInt8[0xd2]
        @test [p.bytes for p in pk] == [usb_token(0xe1, 9, 1), usb_data(0x4b, data)] && pk[2].crcok
    end
    HALF[] = half0
end

# 10BASE-T link pulses and auto-negotiation (programs/eth10_flp_tx.pws on uo0/uo1, eth10_flp_rx.pws on ui0) against
# the 802.3 link-partner model in peers.jl. 50 MHz clock: 50 clocks per microsecond, nominal timing throughout.
@testset "10BASE-T link pulses and auto-negotiation" begin
    US = 50.0
    function eth_dev(; partner=nothing, rx=true)
        sim = PWSim(); run!(sim, 8)
        m = FlpMonitor(8, 9); push!(sim.peers, m)
        partner === nothing || push!(sim.peers, partner)
        load!(sim, prog("eth10_flp_tx"), 0)
        rx && load!(sim, prog("eth10_flp_rx"), 1)
        return sim, m
    end
    function rx_words!(sim, got, ms)                            # run `ms` milliseconds, draining SM1's RX FIFO
        for _ in 1:ms
            run!(sim, round(Int, 1000US))
            st = fstat(sim, 1); st.rx > 0 && append!(got, hpop!(sim, 1, st.rx))
        end
        return got
    end
    within(v, lo, hi) = lo <= v <= hi

    @testset "TX: NLPs while the FIFO is empty, then a repeating FLP burst" begin
        sim, m = eth_dev(rx=false)
        run!(sim, round(Int, 40_000US))
        hpush!(sim, 0, UInt32[0x0061])                           # 802.3 selector, 10BASE-T half and full duplex
        run!(sim, round(Int, 60_000US))
        d = flp_decode([p[1] for p in m.pulses], US)
        @test all(e == "" for (_, _, e) in d)
        ws = [w for (_, w, _) in d]
        k = findfirst(!=(-1), ws)
        @test k !== nothing && k >= 3 && all(==(-1), ws[1:k-1]) && all(==(0x0061), ws[k:end]) && length(ws) - k >= 2
        gaps = diff([t for (t, _, _) in d]) ./ (1000US)
        @test all(within.(gaps, 8, 24))                          # NLP / burst interval 16 +- 8 ms
        b = [p[1] for p in m.pulses if d[k][1] <= p[1] < d[k][1] + 3000US]
        @test length(b) == 17 + count_ones(0x0061)
        @test within((b[end] - b[1]) / US, 1900, 2100)           # burst length 2 +- 0.1 ms
        @test all(p[2] == 4 && !p[3] for p in m.pulses)          # one tick (80 ns), TD- low
    end

    @testset "RX: NLP and FLP bursts at the 802.3 timing limits (clock $tc us, data $td us, width $wd)" for
            (tc, td, wd) in ((125.0, 62.5, 5), (111.0, 55.5, 4), (139.0, 69.5, 4), (111.0, 69.5, 5), (139.0, 55.5, 5))
        pa = FlpPartner(16, US, [-1, 0x01e1, 0x41e1, 0x8000 | 0x0021]; t_clk=tc, t_data=td, width=wd,
                        interval=9000.0, first=round(Int, 1000US))
        sim, _ = eth_dev(partner=pa)
        got = rx_words!(sim, UInt32[], 45)
        @test got == UInt32[0, 0x01e1, 0x41e1, 0x8021, 0x8021]
    end

    @testset "RX: a burst cut short is dropped, the next burst decodes" begin
        pa = FlpPartner(16, US, [0x01e1]; interval=10000.0, first=round(Int, 1000US))
        sim, _ = eth_dev(partner=pa)
        run!(sim, round(Int, 1500US))                            # half way through the first burst: stop it
        pa.k = length(pa.pulses) + 1
        got = rx_words!(sim, UInt32[], 25)
        @test got == UInt32[0x01e1, 0x01e1]
    end

    @testset "auto-negotiation with an 802.3 link partner (host arbitration as in tools/pweth10.py)" begin
        mine = 0x0001 | 1 << 5 | 1 << 6                          # 10BASE-T, 10BASE-T full duplex
        pa = FlpPartner(16, US, [0x01e1]; first=round(Int, 3000US), neg=true)   # 10/100, half/full
        sim, m = eth_dev(partner=pa)
        pa.mon = m
        hpush!(sim, 0, UInt32[mine])
        got = UInt32[]; acked = 0; done = false; t = 0
        while !done && t < 600
            rx_words!(sim, got, 10); t += 10
            n = length(got)
            if acked == 0 && n >= 3 && length(unique(w & ~0x4000 for w in got[n-2:n])) == 1
                hpush!(sim, 0, UInt32[mine | 0x4000]); acked = n
            end
            done = acked > 0 && n - acked >= 7 && count(w -> w & 0x4000 != 0, got) >= 3
        end
        @test done && pa.complete
        common = mine & got[end] & 0x1fe0
        @test common & (1 << 6) != 0                             # highest common ability: 10BASE-T full duplex
        @test all(e == "" for (_, _, e) in flp_decode([p[1] for p in m.pulses], US))
        hpush!(sim, 0, UInt32[0])                                # link up: back to NLPs
        run!(sim, round(Int, 40_000US))
        d = flp_decode([p[1] for p in m.pulses], US)
        @test d[end][2] == -1 && d[end-1][2] == -1
    end
end

# The fast serial lane (pw_core.jl `loom_step`): 10BASE-T Manchester frames at 40 MHz (25 ns clocks) against the
# 802.3 transmitter / receiver models in peers.jl, and a USB full-speed style NRZI loopback for generality.
# Frame buffers are the program-SRAM quarters of stopped state machines (SM2: 0x200, SM3: 0x300).
@testset "fast serial lane" begin
    TCLK = 25.0
    w4(b) = (b = vcat(b, zeros(UInt8, (4 - length(b) % 4) % 4));
             UInt32[UInt32(b[i]) | UInt32(b[i+1]) << 8 | UInt32(b[i+2]) << 16 | UInt32(b[i+3]) << 24 for i in 1:4:length(b)])
    b4(w) = reduce(vcat, [UInt8[(x >> (8k)) & 0xff for k in 0:3] for x in w])
    # 10BASE-T: Manchester, half-bit 2 clocks, TX appends the FCS (not over the 8 preamble/SFD bytes), RX accepts a
    # mid-bit edge 6 half-clocks after the predicted one, sync on 0x55 0xD5, end of frame after 7 clocks without an
    # edge, TP_IDL: TD+ high for 6 half-bits (300 ns). TD+ / TD- on uo0 / uo1, RD on ui0.
    eth_mode = UInt32(0x2 | (1 << 4) | (4 << 5) | (8 << 8) | (1 << 16) | (6 << 24))
    function lane_eth!(sim)
        hwrite!(sim, L_MODE, UInt32[eth_mode, 8 | (9 << 5) | (1 << 10) | (16 << 16)])
        hwrite!(sim, L_SYNC, UInt32[0xd5550000, 0xffff0000, 0x1 | (6 << 2) | (7 << 16)])
    end
    function eth_rx_trial(; len=64, jit=0.0, ppm=0.0, seed=1, bad=false)
        rng = MersenneTwister(seed)
        sim = PWSim(); run!(sim, 8); lane_eth!(sim)
        tx = EthTx(16, TCLK; ppm=ppm, jitter=jit, rng=rng); push!(sim.peers, tx)
        hwrite!(sim, L_RX, UInt32[(UInt32(1) << 31) | (UInt32(0x400) << 16) | 0x300])
        fr = eth_fcs(rand(rng, UInt8, len))
        bad && (fr[end÷2] ⊻= 0x10)
        eth_send!(tx, sim.cyc * TCLK + 1000.0 + TCLK * rand(rng), vcat(ETH_PREAMBLE, fr))
        run!(sim, round(Int, (len + 24) * 800 / TCLK) + 400)
        st = hread!(sim, L_STAT)[1]
        nb = Int(st >> 16)
        got = nb > 0 ? b4(hread!(sim, 0x300, min(cld(nb, 32), 256)))[1:min(nb ÷ 8, 1024)] : UInt8[]
        return (done=st & 0x08 != 0, crcok=st & 0x10 != 0, ovf=st & 0x20 != 0, bits=nb, data=got, fr=fr)
    end

    @testset "TX: 10BASE-T frame with FCS and TP_IDL, during link pulses" begin
        sim = PWSim(); run!(sim, 8); lane_eth!(sim)
        load!(sim, prog("eth10_flp_tx"; defs=Dict("GAP" => 1, "MHZ" => 40)), 0)  # NLPs every ~1.3 ms on the same pins
        frame = UInt8[0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02, 0, 0, 0, 0, 1, 0x08, 0x06, (1:46)...]
        pk = vcat(ETH_PREAMBLE, frame)
        hwrite!(sim, 0x200, w4(pk))
        rx = EthRx(8, 9, 2, TCLK); push!(sim.peers, rx)
        for k in 1:2
            hwrite!(sim, L_TX, UInt32[(UInt32(1) << 31) | (UInt32(0x200) << 16) | length(pk)])
            run!(sim, 80_000)
        end
        fs = [f for f in rx.frames if length(f[1]) > 8]
        @test length(fs) == 2
        @test all(f[1] == vcat(ETH_PREAMBLE, eth_fcs(frame)) && isempty(f[2]) for f in fs)
        @test count(f -> length(f[1]) <= 1, rx.frames) >= 2          # the NLPs carried on around the frames
        @test hread!(sim, L_STAT)[1] & 1 == 0
    end

    @testset "RX: $(len)-byte frame, jitter +-$(jit) ns, $(ppm) ppm" for (len, jit, ppm) in
            ((64, 0.0, 0.0), (64, 10.0, 100.0), (64, 10.0, -100.0), (1000, 10.0, 100.0), (1000, 10.0, -100.0),
             (300, 6.0, 0.0))
        r = eth_rx_trial(len=len, jit=jit, ppm=ppm, seed=len + round(Int, ppm))
        @test r.done && r.crcok && !r.ovf
        @test r.bits == 8 * (len + 4) && r.data == r.fr
    end

    @testset "RX: bad FCS, oversized frame" begin
        r = eth_rx_trial(len=100, jit=6.0, bad=true)
        @test r.done && !r.crcok && r.bits == 8 * 104
        r = eth_rx_trial(len=1100, jit=6.0)
        @test r.done && r.ovf && r.data == r.fr[1:1024]              # the buffer holds the first 1024 bytes
    end

    @testset "RX queue: SM1 (eth10_rxq) re-arms the lane per frame, SM0 sends link pulses" begin
        sim = PWSim(); run!(sim, 8); lane_eth!(sim)
        tx = EthTx(16, TCLK; jitter=6.0); push!(sim.peers, tx)
        load!(sim, prog("eth10_flp_tx"; defs=Dict("GAP" => 1, "MHZ" => 40)), 0)
        load!(sim, prog("eth10_rxq"), 1)
        rng = MersenneTwister(5)
        frames = [eth_fcs(rand(rng, UInt8, n)) for n in (60, 333, 90)]
        t = sim.cyc * TCLK + 2000.0
        for f in frames
            eth_send!(tx, t, vcat(ETH_PREAMBLE, f)); t += (length(f) + 8) * 800.0 + 2_000_000.0   # host reads in between
        end
        got = Vector{UInt8}[]; st = UInt32[]
        for _ in 1:400
            run!(sim, 1000)
            if fstat(sim, 1).rx >= 2
                nb, s = hpop!(sim, 1, 2)
                push!(st, s)
                push!(got, b4(hread!(sim, 0x300, cld(nb, 32)))[1:nb ÷ 8])
                hpush!(sim, 1, [1])                                   # done with the buffer: re-arm
            end
            length(got) == 3 && break
        end
        @test got == frames
        @test all(s -> s & 0x18 == 0x18, st)
    end

    @testset "NRZI + bit stuffing + CRC16 (USB full-speed framing), loopback at 4 clocks per bit" begin
        sim = PWSim(); run!(sim, 8)
        loop = sim -> begin                                           # D+ uo2 -> ui1, D- uo3 -> ui2
            p = pin_level(sim, 10); n = pin_level(sim, 11)
            drive_ui!(sim, 17, p); drive_ui!(sim, 18, n)
        end
        push!(sim.peers, loop)
        hwrite!(sim, G_PINOUT, UInt32[1 << 10])                       # idle J: D+ high, D- low
        mode = 0x1 | (1 << 3) | (1 << 4) | (2 << 5) | (2 << 8) | (1 << 12) | (3 << 16) | (4 << 24)  # CRC skips SYNC, PID
        hwrite!(sim, L_MODE, UInt32[mode, 10 | (11 << 5) | (1 << 10) | (17 << 16) | (18 << 24) | (1 << 29)])
        hwrite!(sim, L_SYNC, UInt32[0x80000000, 0xff000000, 0x0 | (2 << 2) | (0x1 << 8) | (1 << 10) | (64 << 16)])
        hwrite!(sim, L_CRCPOLY, UInt32[0xa001, 0xffff, 0xb001])
        data = UInt8[0xff, 0xff, 0xff, 0x00, 0x7e, 0xff, 0x80, 0x06]
        pk = vcat(UInt8[0x80, 0xc3], data)                           # SYNC, PID DATA0, data; the lane adds CRC16
        hwrite!(sim, 0x200, w4(pk))
        hwrite!(sim, L_RX, UInt32[(UInt32(1) << 31) | (UInt32(0x400) << 16) | 0x300])
        hwrite!(sim, L_TX, UInt32[(UInt32(1) << 31) | (UInt32(0x200) << 16) | length(pk)])
        run!(sim, 2000)
        st = hread!(sim, L_STAT)[1]
        nb = Int(st >> 16)
        @test st & 0x58 == 0x18                                       # done, CRC good, no stuffing error
        @test nb == 8 * (1 + length(data) + 2)
        got = b4(hread!(sim, 0x300, cld(nb, 32)))[1:nb ÷ 8]
        c = usb_crc16(data)
        @test got == vcat(UInt8[0xc3], data, UInt8[c & 0xff, c >> 8])
    end
end

# coprocessor (vector multiply-accumulate mod 2^32)
include(joinpath(@__DIR__, "test_cop.jl"))

# learned protocol engine in the core
include(joinpath(@__DIR__, "test_lpe_core.jl"))

# built-in self-test and repair
include(joinpath(@__DIR__, "test_bist.jl"))
