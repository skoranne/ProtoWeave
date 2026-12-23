# Protocol compiler tests: every protocol generator in jx/pwc is compiled from a spec, loaded into the golden model
# through the host SPI port (the image's register writes), and run against independent peers (peers.jl,
# peers_generic.jl) or, for the NoC links, against its partner protocol on another SM over the virtual pins.
#   julia --project=<env with JSON> jx/test_compiler.jl
include(joinpath(@__DIR__, "pw_sim.jl"))
include(joinpath(@__DIR__, "peers.jl"))
include(joinpath(@__DIR__, "pwc", "ProtoWeaveCompiler.jl"))
using .PWC
include(joinpath(@__DIR__, "peers_generic.jl"))
using Test, Random

const EX = joinpath(@__DIR__, "..", "examples", "protocols")

"Compile a spec (Dict) and program a fresh simulated chip with it."
function chip(spec; cycles=8)
    img = compile_spec(spec)
    sim = PWSim(); run!(sim, cycles)
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    return sim, img
end
spec(clk, chans...) = Dict("clock_hz" => clk, "channels" => collect(chans))
ch(name, proto, pins; kw...) = merge(Dict{String,Any}("name" => name, "protocol" => proto, "pins" => pins),
                                     Dict{String,Any}(string(k) => v for (k, v) in kw))
function drain!(sim, sm, n; maxc=2_000_000, step=500)
    got = UInt32[]; c0 = sim.cyc
    while length(got) < n && sim.cyc - c0 < maxc
        st = fstat(sim, sm); st.rx > 0 && append!(got, hpop!(sim, sm, st.rx)); run!(sim, step)
    end
    return got
end
"Pop CAN receiver words until `n` frames have ended (end words 0x8000)."
function can_words!(sim, sm, n; maxc=400_000)
    w = UInt32[]; c0 = sim.cyc
    while count(x -> x & 0x8000 != 0, w) < n && sim.cyc - c0 < maxc
        append!(w, drain!(sim, sm, 1; maxc=maxc))
    end
    return w
end
function feed!(sim, sm, words; maxc=4_000_000, step=200)
    q = collect(UInt32, words); c0 = sim.cyc
    while !isempty(q) && sim.cyc - c0 < maxc
        k = min(4 - fstat(sim, sm).tx, length(q))
        k > 0 && (hpush!(sim, sm, q[1:k]); deleteat!(q, 1:k)); run!(sim, step)
    end
end

@testset "protocol compiler" begin

@testset "spec formats: JSON and Markdown table give the same image" begin
    a = compile_spec(load_spec(joinpath(EX, "mixed.json")))
    b = compile_spec(load_spec(joinpath(EX, "mixed.md")))
    @test a.writes == b.writes
    @test length(a.programs) == 4
end

@testset "every protocol family has an example spec, and every example compiles" begin
    used = Set{String}()
    for f in sort(readdir(EX; join=true))
        (endswith(f, ".json") || endswith(f, ".md")) || continue
        sp = load_spec(f)
        img = compile_spec(sp)
        @test !isempty(img.writes)
        foreach(c -> push!(used, c["protocol"]), sp["channels"])
    end
    @test isempty(setdiff(protocols(), used))
    # docs/PROTOCOLS.md names every generator (a family may be written as hs4_*)
    doc = read(joinpath(@__DIR__, "..", "docs", "PROTOCOLS.md"), String)
    named(n) = occursin(n, doc) || occursin(replace(n, r"_(rx|tx)$" => "_*"), doc)
    @test [n for n in protocols() if !named(n)] == String[]
end

@testset "checks" begin
    @test_throws ErrorException compile_spec(spec(50e6, ch("a", "uart_tx", Dict("tx" => "uo7"); baud=9600)))   # host pin
    @test_throws ErrorException compile_spec(spec(50e6, ch("a", "uart_tx", Dict("tx" => "uo0"); baud=20e6)))   # too fast
    @test_throws ErrorException compile_spec(spec(50e6, ch("a", "nosuch", Dict())))
    @test_throws ErrorException compile_spec(spec(50e6, [ch("u$k", "uart_tx", Dict("tx" => "uo$k"); baud=9600) for k in 0:4]...))
    @test_throws ErrorException compile_spec(spec(50e6, ch("e", "eth10", Dict("td_p" => "uo0", "td_n" => "uo1", "rd" => "ui0"))))
    img = compile_spec(spec(50e6, ch("a", "uart_tx", Dict("tx" => "uo0"); baud=9600),
                            ch("b", "uart_tx", Dict("tx" => "uo0"); baud=9600)))
    @test length(img.warnings) == 1                    # same pin on two channels
end

@testset "UART TX $(n)$(string(par)[1])$(stop) $(msb ? "MSB" : "LSB")$(inv ? " inverted" : "")" for
        (n, par, stop, msb, inv) in ((8, :none, 1, false, false), (7, :even, 1, false, false), (9, :odd, 2, true, false),
                                     (8, :none, 1, false, true), (5, :mark, 1, false, false), (16, :even, 1, true, true))
    baud = 500_000
    sim, img = chip(spec(50e6, ch("t", "uart_tx", Dict("tx" => "uo2"); baud=baud, data_bits=n, parity=string(par),
                                  stop_bits=stop, bit_order=msb ? "msb" : "lsb", invert=inv)))
    rx = GUartRx(10, 50e6 / baud; n=n, parity=par, stop=stop, msb=msb, invert=inv); push!(sim.peers, rx)
    data = [rand(MersenneTwister(n), 0:(1 << n) - 1) for _ in 1:6]
    feed!(sim, 0, data); run!(sim, round(Int, 14 * 100 * (n + 4)))
    @test [f[1] for f in rx.frames] == data
    @test all(f -> f[2] && f[3], rx.frames)
end

@testset "UART RX $(n)$(string(par)[1]) $(msb ? "MSB" : "LSB")$(inv ? " inverted" : ""), rate error $(err) %" for
        (n, par, msb, inv, err) in ((8, :none, false, false, 0.0), (7, :even, false, false, 1.5), (9, :odd, true, false, -1.5),
                                    (8, :even, false, true, 1.0), (12, :none, true, true, 0.0))
    baud = 250_000
    sim, img = chip(spec(50e6, ch("r", "uart_rx", Dict("rx" => "ui3"); baud=baud, data_bits=n, parity=string(par),
                                  bit_order=msb ? "msb" : "lsb", invert=inv, error_flag="v7")))
    tx = GUartTx(19, 50e6 / baud / (1 + err / 100); n=n, parity=par, msb=msb, invert=inv); push!(sim.peers, tx)
    data = [rand(MersenneTwister(n + 1), 0:(1 << n) - 1) for _ in 1:5]
    for (k, d) in enumerate(data)
        uart_send!(tx, d; bad_parity=(k == 3 && par != :none))
    end
    uart_send!(tx, 0x5; bad_stop=true); uart_send!(tx, 0x3)      # a framing error (dropped), then a good frame
    got = drain!(sim, 0, 6)
    chk = [PWC.uart_check(w, n, par; bit_order=msb ? :msb : :lsb) for w in got]
    @test [c[1] for c in chk] == vcat(data, [0x3])
    @test [c[2] for c in chk] == [!(k == 3 && par != :none) for k in 1:6]
    @test pin_level(sim, 31)                           # sticky framing-error flag on v7
end

@testset "SPI mode $mode, $bits bits $(msb ? "MSB" : "LSB") first, CS active $csa" for
        (mode, bits, msb, csa) in ((0, 8, true, 0), (1, 8, true, 0), (2, 12, false, 1), (3, 16, true, 0), (0, 5, false, 0))
    sim, img = chip(spec(50e6, ch("s", "spi_ctrl", Dict("sck" => "uo1", "mosi" => "uo2", "miso" => "ui1", "cs" => "uo3");
                                  sck_hz=1e6, mode=mode, bits=bits, bit_order=msb ? "msb" : "lsb", cs_active=csa)))
    rng = MersenneTwister(mode)
    out = [rand(rng, 0:(1 << bits) - 1) for _ in 1:5]; back = [rand(rng, 0:(1 << bits) - 1) for _ in 1:5]
    t = GSpiTarget(9, 10, 17, 11; mode=mode, n=bits, msb=msb, cs_active=csa, reply=back); push!(sim.peers, t)
    feed!(sim, 0, vcat([4], out))
    got = drain!(sim, 0, 5)
    @test t.got == out
    @test got == back
end

@testset "I2C controller from the compiler" begin
    sim, img = chip(spec(50e6, ch("i", "i2c_ctrl", Dict("sda" => "uio0", "scl" => "uio1"); scl_hz=400_000)))
    t = I2cTarget(1, 0, 0x50); push!(sim.peers, t)
    S, P, R, N = 1, 2, 4, 8
    B(x) = UInt32(x) << 8
    cmds = UInt32[B(0xA0) | S, B(0x10), B(0xAB), B(0xCD) | P, B(0xA0) | S, B(0x10), B(0xA1) | S, R, R | N | P]
    feed!(sim, 0, cmds); got = drain!(sim, 0, length(cmds))
    @test t.mem[0x11] == 0xAB && t.mem[0x12] == 0xCD
    @test UInt8.(got[8:9] .& 0xff) == UInt8[0xAB, 0xCD]
end

@testset "templates: USB LS device, 10BASE-T are the checked-in programs" begin
    img = compile_spec(spec(48e6, ch("u", "usb_ls_device", Dict("dp" => "uio0", "dm" => "uio1"))))
    ref = assemble(joinpath(@__DIR__, "..", "programs", "usb_ls_dev.pws"))
    @test img.programs[1]["words"] == ref["words"] && img.programs[1]["regs"]["clkdiv"] == ref["regs"]["clkdiv"]
    img = compile_spec(spec(40e6, ch("e", "eth10", Dict("td_p" => "uo0", "td_n" => "uo1", "rd" => "ui0"))))
    @test img.lane["mode"] == 0x06010892 && img.lane["pins"] == 0x00100528 && img.lane["eop"] == 0x00070019
    @test img.lane["sync"] == 0xD5550000 && img.lane["smask"] == 0xFFFF0000
    @test [p["sm"] for p in img.programs] == [0, 1]   # link pulses, RX queue; SM2 / SM3 are the frame buffers
end

@testset "10BASE-T frame through the compiled image" begin
    sim, img = chip(spec(40e6, ch("eth", "eth10", Dict("td_p" => "uo0", "td_n" => "uo1", "rd" => "ui0"))))
    w4(b) = (b = vcat(b, zeros(UInt8, (4 - length(b) % 4) % 4));
             UInt32[UInt32(b[i]) | UInt32(b[i+1]) << 8 | UInt32(b[i+2]) << 16 | UInt32(b[i+3]) << 24 for i in 1:4:length(b)])
    b4(w) = reduce(vcat, [UInt8[(x >> (8k)) & 0xff for k in 0:3] for x in w])
    rx = EthRx(8, 9, 2, 25.0); push!(sim.peers, rx)
    frame = UInt8[0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02, 0, 0, 0, 0, 1, 0x08, 0x06, (1:46)...]
    pk = vcat(ETH_PREAMBLE, frame)
    hwrite!(sim, 0x200, w4(pk))
    hwrite!(sim, L_TX, UInt32[(UInt32(1) << 31) | (UInt32(0x200) << 16) | length(pk)])
    run!(sim, 20_000)
    @test any(f -> f[1] == vcat(ETH_PREAMBLE, eth_fcs(frame)), rx.frames)
    # and receive: the RX queue SM re-armed the lane at start-up
    tx = EthTx(16, 25.0; jitter=6.0); push!(sim.peers, tx)
    f = eth_fcs(rand(MersenneTwister(3), UInt8, 80))
    eth_send!(tx, sim.cyc * 25.0 + 2000.0, vcat(ETH_PREAMBLE, f))
    w = drain!(sim, 1, 2)
    @test length(w) == 2 && w[2] & 0x18 == 0x18
    @test b4(hread!(sim, 0x300, cld(w[1], 32)))[1:w[1] ÷ 8] == f
end

@testset "USB full-speed framing on the lane (loopback)" begin
    sim, img = chip(spec(48e6, ch("usb", "usb_fs", Dict("dp" => "uo2", "dm" => "uo3", "rx_dp" => "ui1", "rx_dm" => "ui2"))))
    push!(sim.peers, s -> (drive_ui!(s, 17, pin_level(s, 10)); drive_ui!(s, 18, pin_level(s, 11))))
    hwrite!(sim, G_PINOUT, UInt32[1 << 10])
    data = UInt8[0xff, 0xff, 0xff, 0x00, 0x7e, 0xff, 0x80, 0x06]
    pk = vcat(UInt8[0x80, 0xc3], data)
    hwrite!(sim, 0x200, UInt32[reinterpret(UInt32, vcat(pk, zeros(UInt8, 2)))...])
    hwrite!(sim, L_RX, UInt32[(UInt32(1) << 31) | (UInt32(0x400) << 16) | 0x300])
    hwrite!(sim, L_TX, UInt32[(UInt32(1) << 31) | (UInt32(0x200) << 16) | length(pk)])
    run!(sim, 2000)
    st = hread!(sim, L_STAT)[1]
    @test st & 0x58 == 0x18 && Int(st >> 16) == 8 * (1 + length(data) + 2)
end

@testset "CAN" begin
    BIT = 50e6 / 500_000
    mk(; ack=true, bit=BIT, rate=500_000) = begin
        sim, img = chip(spec(50e6, ch("can", "can", Dict("tx" => "uo4", "rx" => "ui2"); bitrate=rate)))
        node = CanNode(12, 18, 50e6 / rate * bit / BIT; ack=ack); push!(sim.peers, node)
        run!(sim, round(Int, 12 * 50e6 / rate))
        sim, node
    end
    # transmitting and receiving at once, the host has to move a FIFO word per 16 bits in each direction through
    # the SPI port (about 4 SPI accesses per poll here): 125 kb/s
    @testset "chip transmits, node ACKs, chip hears its own frames" begin
        sim, node = mk(rate=125_000)
        rxw = UInt32[]
        for (id, d) in ((0x123, UInt8[1, 2, 3]), (0x7ff, UInt8[]), (0x000, UInt8[0, 0, 0, 0, 0, 0, 0, 0]))
            q = PWC.can_tx_words(id, d); res = UInt32[]
            while isempty(res) && sim.cyc < 2_000_000            # the host serves both SMs: TX words in, RX words out
                k = min(4 - fstat(sim, 0).tx, length(q)); k > 0 && (hpush!(sim, 0, q[1:k]); deleteat!(q, 1:k))
                (st = fstat(sim, 0)).rx > 0 && append!(res, hpop!(sim, 0, st.rx))
                (st = fstat(sim, 1)).rx > 0 && append!(rxw, hpop!(sim, 1, st.rx))
                run!(sim, 300)
            end
            @test res == [1]
            r = node.received[end]
            @test r.id == id && r.data == d && r.crc_ok
        end
        append!(rxw, can_words!(sim, 1, 3 - count(x -> x & 0x8000 != 0, rxw)))
        rx = PWC.can_rx_decode(rxw)                              # the chip's own receiver heard its frames
        @test [(r.id, r.data, r.crc_ok) for r in rx] == [(0x123, UInt8[1, 2, 3], true), (0x7ff, UInt8[], true),
                                                        (0x000, zeros(UInt8, 8), true)]
    end
    @testset "no ACK" begin
        sim, node = mk(ack=false)
        feed!(sim, 0, PWC.can_tx_words(0x55, UInt8[0xaa]))
        @test drain!(sim, 0, 1) == [2]
    end
    @testset "node transmits at $(ppm) ppm, chip receives" for ppm in (0, 4000, -4000)
        sim, node = mk(bit=BIT * (1 + ppm * 1e-6))
        sent = [(0x0f0, UInt8[0x11, 0x22]), (0x3ff, collect(UInt8, 1:8)), (0x001, UInt8[0xff, 0xff, 0x00])]
        for (id, d) in sent; can_send!(node, id, d); end
        got = PWC.can_rx_decode(can_words!(sim, 1, 3))
        @test [(r.id, r.data) for r in got] == sent
        @test all(r -> r.crc_ok, got)
        @test node.results == [:noack, :noack, :noack]      # nobody ACKs: the chip only listens
    end
    @testset "arbitration: the lower identifier wins" begin
        sim, node = mk()
        can_send!(node, 0x100, UInt8[0x42])                 # pending: joins the chip's SOF
        node.selfstart = false                              # hold it until the chip starts
        feed!(sim, 0, PWC.can_tx_words(0x101, UInt8[0x43]))
        @test drain!(sim, 0, 1) == [3]                      # chip lost
        got = PWC.can_rx_decode(can_words!(sim, 1, 1))      # the bus carried the winner's frame
        @test any(r -> r !== nothing && r.id == 0x100 && r.data == UInt8[0x42] && r.crc_ok, got)
    end
end

@testset "a user-defined protocol (examples/protocols/ws2812.jl)" begin
    include(joinpath(EX, "ws2812.jl"))
    sim, img = chip(spec(50e6, ch("strip", "ws2812", Dict("dout" => "uo6"))))
    mon = PinMonitor([14]); push!(sim.peers, mon)
    hpush!(sim, 0, UInt32[0xA5, 0x0F]); run!(sim, 30_000)
    hi = [(mon.log[k+1][1] - mon.log[k][1]) for k in 1:length(mon.log)-1 if mon.log[k][2] == 1]
    bits = [h > 31.25 ? 1 : 0 for h in hi]                  # 1: 0.875 us (43.75 clocks), 0: 0.375 us (18.75)
    @test bits == [1, 0, 1, 0, 0, 1, 0, 1, 0, 0, 0, 0, 1, 1, 1, 1]
    @test all(h -> 15 <= h <= 47, hi)
    rise = [c for (c, v) in mon.log if v == 1]
    @test all(d -> abs(d - 62.5) <= 4, diff(rise[1:8]))      # 1.25 us per bit within a byte
end

# NoC links: TX on SM0, RX on SM1, wired through the virtual pins v0-v7; the host pops the RX FIFO at random times
# (back-pressure), and a monitor checks the handshake on the wires.
function noc_loop(txp, rxp, pins; width=4, n=40, seed=1, kw...)
    sim, img = chip(spec(50e6, ch("a", txp, pins; width=width, kw...), ch("b", rxp, pins; width=width, kw...)))
    rng = MersenneTwister(seed)
    data = UInt32.(rand(rng, 0:(1 << width) - 1, n))
    q = copy(data); got = UInt32[]
    for _ in 1:20_000
        k = min(4 - fstat(sim, 0).tx, length(q))
        k > 0 && (hpush!(sim, 0, q[1:k]); deleteat!(q, 1:k))
        if rand(rng) < 0.3
            st = fstat(sim, 1); st.rx > 0 && append!(got, hpop!(sim, 1, st.rx))
        end
        run!(sim, rand(rng, 50:400))
        length(got) == n && break
    end
    return data, got, sim
end
V = Dict("data" => "v4", "req" => "v0", "ack" => "v1")
@testset "NoC $(t) <-> $(r)" for (t, r, pins, kw) in
        (("hs4_tx", "hs4_rx", V, ()), ("hs2_tx", "hs2_rx", V, ()),
         ("credit_tx", "credit_rx", Dict("data" => "v4", "valid" => "v0", "credit" => "v1"), ()),
         ("axis_tx", "axis_rx", Dict("data" => "v4", "clk" => "v0", "valid" => "v1", "ready" => "v2"), (clk_hz=250_000,)))
    data, got, sim = noc_loop(t, r, pins; kw...)
    @test got == data
end

@testset "NoC wire-level checks" begin
    # 4-phase: REQ and ACK alternate ++--; data stable while REQ is high
    sim, img = chip(spec(50e6, ch("a", "hs4_tx", V; width=4), ch("b", "hs4_rx", V; width=4)))
    mon = PinMonitor([24, 25, 28, 29, 30, 31]); push!(sim.peers, mon)
    hpush!(sim, 0, UInt32[3, 9, 12, 5]); run!(sim, 3000)
    hs = [(v & 3) for (_, v) in mon.log]
    @test all(((a, b),) -> (a, b) in ((0, 1), (1, 3), (3, 2), (2, 0)) || a == b, zip(hs[1:end-1], hs[2:end]))
    @test count(==(1), hs) == 4
    for k in 1:length(mon.log)-1                        # data does not change while REQ is high
        (mon.log[k][2] & 1 == 1 && mon.log[k+1][2] & 1 == 1) && @test (mon.log[k][2] >> 2) == (mon.log[k+1][2] >> 2)
    end
    # credit link: never more flits in flight than credits granted
    P = Dict("data" => "v4", "valid" => "v0", "credit" => "v1")
    sim, img = chip(spec(50e6, ch("a", "credit_tx", P; width=4), ch("b", "credit_rx", P; width=4)))
    mon = PinMonitor([24, 25]); push!(sim.peers, mon)
    hpush!(sim, 0, UInt32[1, 2, 3, 4]); run!(sim, 4000); hpush!(sim, 0, UInt32[5, 6]); run!(sim, 4000)
    flits = 0; credits = 0; ok = true; last = 0
    for (_, v) in mon.log
        (v ⊻ last) & 1 != 0 && (flits += 1); (v ⊻ last) & 2 != 0 && (credits += 1); last = v
        ok &= flits <= credits
    end
    @test ok && flits == 4 && credits == 4                # 4 FIFO slots: the last two flits wait for the host
    @test hpop!(sim, 1, 4) == UInt32[1, 2, 3, 4]
    run!(sim, 4000)
    @test hpop!(sim, 1, 2) == UInt32[5, 6]
end

end
