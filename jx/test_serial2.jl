# Golden-model tests of the LIN, DMX512, MIDI and 1-Wire generators (jx/pwc/protocols_serial2.jl): each spec is
# compiled, loaded through the host SPI port and run against independent peers (jx/peers_serial2.jl, and the UART
# peers of peers_generic.jl for MIDI's 8N1 wire format).
#   julia --project=<env with JSON> jx/test_serial2.jl
include(joinpath(@__DIR__, "pw_sim.jl"))
include(joinpath(@__DIR__, "peers.jl"))
include(joinpath(@__DIR__, "pwc", "ProtoWeaveCompiler.jl"))
using .PWC
include(joinpath(@__DIR__, "peers_generic.jl"))
include(joinpath(@__DIR__, "peers_serial2.jl"))
using Test, Random

const EX2 = joinpath(@__DIR__, "..", "examples", "protocols")
const CLK = 50e6
const LP = CLK / 19200                     # LIN: clocks per bit
const MB = CLK / 31250                     # MIDI: clocks per bit

function chip(spec; cycles=8)
    img = compile_spec(spec)
    sim = PWSim(); run!(sim, cycles)
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    return sim, img
end
spec(clk, chans...) = Dict("clock_hz" => clk, "channels" => collect(chans))
ch(name, proto, pins; kw...) = merge(Dict{String,Any}("name" => name, "protocol" => proto, "pins" => pins),
                                     Dict{String,Any}(string(k) => v for (k, v) in kw))

"""Host loop: keep the TX FIFOs of `tx` (sm => words) fed and pop the RX FIFOs of `rx` until `cycles` have passed
or `done(got)` holds after everything is sent. Returns sm => popped words."""
function serve!(sim; tx=Dict{Int,Vector{UInt32}}(), rx=Int[], cycles=1_000_000, step=200, done=nothing)
    q = Dict(k => collect(UInt32, v) for (k, v) in tx); got = Dict(s => UInt32[] for s in rx)
    c0 = sim.cyc
    while sim.cyc - c0 < cycles
        for (s, w) in q
            isempty(w) && continue
            k = min(4 - fstat(sim, s).tx, length(w)); k > 0 && (hpush!(sim, s, w[1:k]); deleteat!(w, 1:k))
        end
        for s in rx
            st = fstat(sim, s); st.rx > 0 && append!(got[s], hpop!(sim, s, st.rx))
        end
        done !== nothing && all(isempty, values(q)) && done(got) && break
        run!(sim, step)
    end
    return got
end

@testset "serial protocols 2: LIN, DMX512, MIDI, 1-Wire" begin

# ================================================================================================== LIN

@testset "LIN: PID parity and checksums (host codecs vs the peer's)" begin
    for id in 0:63
        @test PWC.lin_pid(id) == lin_peer_pid(id)
    end
    @test PWC.lin_pid(0x3C) == 0x3C && PWC.lin_pid(0x3D) == 0x7D && PWC.lin_pid(0x10) == 0x50   # LIN 2.2A table
    rng = MersenneTwister(5)
    for _ in 1:200
        d = rand(rng, UInt8, rand(rng, 1:8)); id = rand(rng, 0:59)
        @test PWC.lin_checksum(d; id=id, enhanced=true) == lin_peer_checksum(vcat(lin_peer_pid(id), d))
        @test PWC.lin_checksum(d; id=id, enhanced=false) == lin_peer_checksum(d)
    end
    @test PWC.lin_checksum([0x4A, 0x55, 0x93, 0xE5]; id=0x3C) == lin_peer_checksum([0x4A, 0x55, 0x93, 0xE5])  # diag: classic
end

@testset "LIN commander publishes on an open-drain bus ($(enh ? "enhanced" : "classic"))" for (id, data, enh) in
        ((0x10, UInt8[0x01, 0x02, 0x03, 0x04], true), (0x3C, UInt8[0x7F, 0x06, 0xB2, 0x00, 0xFF, 0x7F, 0xFF, 0xFF], false),
         (0x05, UInt8[0xFF, 0xFF], true))
    sim, img = chip(spec(CLK, ch("lin", "lin", Dict("bus" => "uio2"))))
    node = LinNode(LP; bus=2); push!(sim.peers, node)
    w = PWC.lin_frame_words(id, data; enhanced=enh)
    got = serve!(sim; tx=Dict(0 => w), rx=[1], cycles=round(Int, LP * (30 + 10 * length(w))),
                 done=g -> length(g[1]) >= length(w) + 1)
    f = node.frames[end]
    @test 13 <= f[1] < 13.2                                  # break: 13 bits dominant
    @test 0.98 <= f[2] < 1.2                                 # delimiter: 1 bit
    pid = lin_peer_pid(id)
    @test f[3] == vcat(0x55, pid, data, lin_peer_checksum(enh && id < 60 ? vcat(pid, data) : data))
    @test f[4][] == 0
    s = f[5]                                                 # back-to-back bytes: 10 bits apart
    @test all(d -> abs(d - 10LP) < 0.05LP, diff(s[2:end]))
    @info "LIN TX: break $(round(f[1], digits=3)) bits, delimiter $(round(f[2], digits=3)) bits, byte period " *
          "$(round(sum(diff(s[2:end])) / (length(s) - 2) / LP, digits=4)) bits (19200 baud)"
    fr = PWC.lin_frames(got[1])                              # the chip's receiver read its own frame back
    r = PWC.lin_check(fr[end], length(data); enhanced=enh)
    @test r.id == id && r.sync_ok && r.parity_ok && r.checksum_ok && r.data == data
    @test sim.contention == 0
end

@testset "LIN commander requests, peer responds ($(enh ? "enhanced" : "classic")$(bad ? ", bad checksum" : ""))" for
        (id, data, enh, bad) in ((0x22, UInt8[0xA1, 0xB2], true, false), (0x23, UInt8[0x11, 0x22, 0x33, 0x44, 0x55], false, false),
                                 (0x24, UInt8[0x99], true, true))
    sim, img = chip(spec(CLK, ch("lin", "lin", Dict("bus" => "uio2"))))
    node = LinNode(LP; bus=2); push!(sim.peers, node)
    node.table[id] = (data, enh, bad)
    got = serve!(sim; tx=Dict(0 => PWC.lin_header_words(id)), rx=[1], cycles=round(Int, LP * 160),
                 done=g -> length(g[1]) >= 4 + length(data))
    @test node.answered == [id]
    r = PWC.lin_check(PWC.lin_frames(got[1])[end], length(data); enhanced=enh)
    @test r.id == id && r.parity_ok && r.data == data
    @test r.checksum_ok == !bad
end

@testset "LIN responder (ID 0x21): answers its PID, ignores bad parity and other IDs" begin
    sim, img = chip(spec(CLK, ch("lin", "lin", Dict("bus" => "uio2"); respond_id=0x21)))
    node = LinNode(LP; bus=2); push!(sim.peers, node)
    run!(sim, 10)
    data = UInt8[0xDE, 0xAD, 0xBE, 0xEF]
    hpush!(sim, 0, PWC.lin_response_words(0x21, data))      # loaded before the header: fits in the FIFO + OSR
    pid = lin_peer_pid(0x21)
    seen = UInt32[]
    function frame!(p)
        lin_send!(node, p)
        append!(seen, serve!(sim; rx=[1], cycles=round(Int, LP * 120))[1])
        return node.frames[end]
    end
    f = frame!(pid ⊻ 0x80)                                    # bad P1: not ours
    @test f[3] == [0x55, pid ⊻ 0x80]
    f = frame!(lin_peer_pid(0x22))                           # another ID
    @test f[3] == [0x55, lin_peer_pid(0x22)]
    f = frame!(pid)
    @test f[3] == vcat(0x55, pid, data, lin_peer_checksum(vcat(pid, data)))
    t = f[5]
    space = (t[4] - t[3]) / LP - 10                          # response space after the PID
    @test 0 <= space < 1.5
    @test (t[end] + 10LP - t[1]) / LP <= 1.4 * (34 + 10 * (length(data) + 1))   # TFrame_Max
    fr = PWC.lin_frames(seen)
    @test length(fr) == 3 && fr[1] == [0x55, pid ⊻ 0x80] && fr[2] == [0x55, lin_peer_pid(0x22)]
    @test PWC.lin_check(fr[3], 4).checksum_ok
    # a second response, classic checksum, loaded after the header went by: sent at the next match only
    hpush!(sim, 0, PWC.lin_response_words(0x21, UInt8[0x42]; enhanced=false))
    f = frame!(pid)
    @test f[3] == [0x55, pid, 0x42, lin_peer_checksum([0x42])]
    @test sim.contention == 0
end

@testset "LIN break detection: 9, 10 bits are characters, 11+ a break" begin
    sim, img = chip(spec(CLK, ch("lin", "lin", Dict("tx" => "uo3", "rx" => "ui2"))))
    node = LinNode(LP; txpin=11, rxpin=18); push!(sim.peers, node)
    run!(sim, 10)
    got = UInt32[]
    for bits in (9, 10, 11, 11.5, 13, 20)
        lin_pulse!(node, bits)
        append!(got, serve!(sim; rx=[1], cycles=round(Int, LP * (bits + 8)))[1])
    end
    @test got == [0x000, 0x200, 0x100, 0x100, 0x100, 0x100]
end

@testset "LIN with a transceiver, peer responds at $(ppm) ppm" for ppm in (-15000, 0, 15000)
    sim, img = chip(spec(CLK, ch("lin", "lin", Dict("tx" => "uo3", "rx" => "ui2"); baud=10417)))
    P = CLK / 10417
    node = LinNode(P * (1 + ppm * 1e-6); txpin=11, rxpin=18); push!(sim.peers, node)
    data = UInt8[0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0]
    node.table[0x3D] = (data, true)                         # 0x3D (diagnostic response): classic checksum
    got = serve!(sim; tx=Dict(0 => PWC.lin_header_words(0x3D)), rx=[1], cycles=round(Int, P * 170),
                 done=g -> length(g[1]) >= 12)
    r = PWC.lin_check(PWC.lin_frames(got[1])[end], 8; enhanced=false)
    @test r.id == 0x3D && r.parity_ok && r.sync_ok && r.checksum_ok && r.data == data
end

@testset "LIN parameter checks" begin
    @test_throws ErrorException compile_spec(spec(CLK, ch("l", "lin", Dict("bus" => "uio0"); break_bits=12)))
    @test_throws ErrorException compile_spec(spec(CLK, ch("l", "lin", Dict("bus" => "uio0"); baud=25000)))
    @test_throws ErrorException compile_spec(spec(CLK, ch("l", "lin", Dict("bus" => "uio0"); respond_id=64)))
    @test_throws ErrorException compile_spec(spec(CLK, ch("l", "lin", Dict("bus" => "uo0"))))        # not open drain
end

# ================================================================================================== DMX512
@testset "DMX TX timing (break $(bu) us, MAB $(mu) us)" for (bu, mu) in ((176, 12), (100, 8), (88, 16))
    sim, img = chip(spec(CLK, ch("dmx", "dmx_tx", Dict("tx" => "uo1"); break_us=bu, mab_us=mu)))
    mon = PinMonitor([9]); push!(sim.peers, mon)
    pk = [(0x00, collect(UInt8, 1:24)), (0xCC, UInt8[0xAA, 0x55, 0x0F])]
    serve!(sim; tx=Dict(0 => reduce(vcat, [PWC.dmx_tx_words(s, d) for (s, d) in pk])), cycles=400_000,
           done=g -> fstat(sim, 0).tx == 0)
    run!(sim, 20_000)
    a = dmx_analyze(mon.log, CLK)
    @test length(a) == 2
    for (k, (s, d)) in enumerate(pk)
        @test a[k].bytes == vcat(s, d)
        @test bu <= a[k].break_us < bu + 0.6
        @test mu <= a[k].mab_us < mu + 0.6
        @test a[k].maxdev_ns <= 20.0                         # every edge on the 4 us grid (one clock)
        @test a[k].stop_errors == 0
        @test all(>=(0), a[k].gaps_us)
    end
    @info "DMX TX break $(a[1].break_us) us, MAB $(a[1].mab_us) us, max edge deviation $(a[1].maxdev_ns) ns, " *
          "inter-slot marks $(extrema(a[1].gaps_us[2:end])) us"
end

@testset "DMX full packet: 512 slots, chip TX -> chip RX and a line analyser" begin
    sim, img = chip(spec(CLK, ch("dmxo", "dmx_tx", Dict("tx" => "uo1")), ch("dmxi", "dmx_rx", Dict("rx" => "ui1"))))
    push!(sim.peers, s -> drive_ui!(s, 17, pin_level(s, 9)))          # wire uo1 -> ui1
    mon = PinMonitor([9]); push!(sim.peers, mon)
    slots = rand(MersenneTwister(512), UInt8, 512)
    got = serve!(sim; tx=Dict(0 => PWC.dmx_tx_words(0x00, slots)), rx=[1], cycles=3_000_000, step=100,
                 done=g -> length(g[1]) >= 514)
    p = PWC.dmx_packets(got[1])
    @test length(p) == 1 && p[1].start_code == 0 && p[1].slots == slots && p[1].framing_errors == 0
    a = dmx_analyze(mon.log, CLK)
    @test length(a) == 1 && a[1].bytes == vcat(0, slots) && a[1].maxdev_ns <= 20.0
    pkt_us = (mon.log[end][1] - mon.log[1][1]) / 50
    @info "DMX 512-slot packet: $(round(pkt_us / 1000, digits=3)) ms (minimum 22.7 ms at 44 us per slot + break/MAB)"
end

@testset "DMX RX from a source: break $(bu) us, MAB $(mu) us, inter-slot $(gap) us, $(ppm) ppm" for
        (bu, mu, gap, ppm) in ((88, 8, 0, 0), (176, 12, 20, 20000), (120, 50, 3, -20000))
    sim, img = chip(spec(CLK, ch("dmx", "dmx_rx", Dict("rx" => "ui1"))))
    src = DmxSource(17); push!(sim.peers, src)
    run!(sim, 2000)
    a = collect(UInt8, 0x10:0x2f); b = UInt8[0xFF, 0x00, 0x80]
    dmx_send!(src, CLK, 0x00, a; break_us=bu, mab_us=mu, gap_us=gap, ppm=ppm)
    dmx_send!(src, CLK, 0x17, b; break_us=bu, mab_us=mu, gap_us=gap, ppm=ppm)
    got = serve!(sim; rx=[0], cycles=600_000, done=g -> count(==(0x100), g[0]) == 2 && length(g[0]) >= 2 + 1 + 32 + 1 + 3)
    p = PWC.dmx_packets(got[0])
    @test [(x.start_code, x.slots, x.framing_errors) for x in p] == [(0x00, a, 0), (0x17, b, 0)]
end

@testset "DMX RX: a 60 us low is a framing error, not a break" begin
    sim, img = chip(spec(CLK, ch("dmx", "dmx_rx", Dict("rx" => "ui1"))))
    src = DmxSource(17); push!(sim.peers, src)
    run!(sim, 2000)
    sched_low!(src.drv, sim.cyc + 1000.0, 60 * 50.0)
    dmx_send!(src, CLK, 0x00, UInt8[7]; idle_us=100)
    got = serve!(sim; rx=[0], cycles=100_000, done=g -> length(g[0]) >= 4)
    @test got[0] == [0x200, 0x100, 0x00, 0x07]
    @test_throws ErrorException compile_spec(spec(CLK, ch("d", "dmx_tx", Dict("tx" => "uo1"); break_us=80)))
    @test_throws ErrorException compile_spec(spec(CLK, ch("d", "dmx_tx", Dict("tx" => "uo1"); mab_us=4)))
end

# ================================================================================================== MIDI

@testset "MIDI parser: running status, real time inside messages, SysEx, system common" begin
    bytes = [0x90, 0x3C, 0x64, 0x3E, 0x65,          # note on, then running status
             0x90, 0x40, 0xF8, 0x7F,                # a timing clock inside a message
             0xC0, 0x05, 0x06,                      # program change twice (running status, 1 data byte)
             0xF0, 0x7E, 0x7F, 0xFA, 0x09, 0x01, 0xF7,  # SysEx with a real-time Start inside
             0x07,                                  # data after SysEx: no running status -> stray
             0xB0, 0x07, 0x64, 0x0A, 0x40,          # control change + running status
             0xF2, 0x10, 0x20, 0x11,                # song position cancels running status; 0x11 is stray
             0xF6, 0xE0, 0x00, 0x40,                # tune request; pitch bend
             0xF0, 0x01, 0x02, 0x80, 0x3C, 0x00]    # a SysEx ended by a status byte
    want = [(0x90, [0x3C, 0x64]), (0x90, [0x3E, 0x65]), (0xF8, []), (0x90, [0x40, 0x7F]), (0xC0, [0x05]), (0xC0, [0x06]),
            (0xFA, []), (0xF0, [0x7E, 0x7F, 0x09, 0x01]), (0xB0, [0x07, 0x64]), (0xB0, [0x0A, 0x40]), (0xF2, [0x10, 0x20]),
            (0xF6, []), (0xE0, [0x00, 0x40]), (0xF0, [0x01, 0x02]), (0x80, [0x3C, 0x00])]
    p = PWC.MidiParser(); out = Any[]
    for b in bytes; append!(out, PWC.midi_feed!(p, b)); end
    @test [(Int(s), Int.(d)) for (s, d) in out] == [(s, Int.(d)) for (s, d) in want]
    @test p.stray == 2
    msgs = [(0x90, [60, 100]), (0x90, [62, 0]), (0xF8, []), (0x90, [64, 90]), (0xB1, [7, 1]), (0xF0, [1, 2, 3]), (0x90, [1, 2])]
    enc = PWC.midi_bytes(msgs)
    @test enc == UInt8[0x90, 60, 100, 62, 0, 0xF8, 64, 90, 0xB1, 7, 1, 0xF0, 1, 2, 3, 0xF7, 0x90, 1, 2]
    @test [(Int(s), Int.(d)) for (s, d) in PWC.midi_messages(enc)] == [(s, d) for (s, d) in msgs]
end

@testset "MIDI RX on the chip ($(ppm) ppm, drop active sensing)" for ppm in (-10000, 0, 10000)
    sim, img = chip(spec(CLK, ch("midi", "midi_rx", Dict("rx" => "ui0"); drop=[0xFE], error_flag="v6")))
    tx = GUartTx(16, MB * (1 + ppm * 1e-6); gap=0.0); push!(sim.peers, tx)
    stream = [0x90, 0x3C, 0x64, 0xFE, 0x3E, 0x65, 0xF8, 0xB0, 0x07, 0xFE, 0x64, 0xF0, 0x43, 0x10, 0xF7, 0xC3, 0x11]
    for b in stream
        uart_send!(tx, b)                                       # back to back: no idle between bytes
    end
    uart_send!(tx, 0x55; bad_stop=true)                         # a framing error: dropped, flag set
    got = serve!(sim; rx=[0], cycles=round(Int, MB * 10 * 22), done=g -> length(g[0]) >= length(stream) - 2)
    @test Int.(got[0]) == filter(!=(0xFE), stream)
    run!(sim, round(Int, 12MB))
    @test pin_level(sim, 30) && fstat(sim, 0).rx == 0         # the bad frame set the flag and was dropped
    m = PWC.midi_messages(got[0])
    @test [(Int(s), Int.(d)) for (s, d) in m] == [(0x90, [0x3C, 0x64]), (0x90, [0x3E, 0x65]), (0xF8, Int[]),
                                                 (0xB0, [0x07, 0x64]), (0xF0, [0x43, 0x10]), (0xC3, [0x11])]
end

@testset "MIDI TX on the chip with running status" begin
    sim, img = chip(spec(CLK, ch("midi", "midi", Dict("tx" => "uo0", "rx" => "ui4"))))
    rx = GUartRx(8, MB); push!(sim.peers, rx)
    msgs = [(0x90, [60, 100]), (0x90, [64, 100]), (0x90, [67, 100]), (0xFE, []), (0x80, [60, 0]), (0x80, [64, 0]),
            (0xF0, [0x7D, 0x01]), (0xE5, [0x00, 0x40])]
    b = PWC.midi_bytes(msgs)
    @test length(b) == 20
    serve!(sim; tx=Dict(PWC.sm_of(img, "midi", "tx") => UInt32.(b)), cycles=round(Int, MB * 10 * 26),
           done=_ -> length(rx.frames) == length(b))
    @test [f[1] for f in rx.frames] == b && all(f -> f[3], rx.frames)
    @test [(Int(s), Int.(d)) for (s, d) in PWC.midi_messages([f[1] for f in rx.frames])] == [(s, Int.(d)) for (s, d) in msgs]
end

# ================================================================================================== 1-Wire
"Send 1-Wire commands, return the RX words of the reset / read commands."
function ow_touch!(sim, sm, cmds)
    n = count(c -> c & 0x8000 != 0 || c & 0x800 != 0, cmds)
    g = serve!(sim; tx=Dict(sm => UInt32.(cmds)), rx=[sm], cycles=40_000_000, step=500, done=g -> length(g[sm]) >= n)
    return g[sm]
end

@testset "1-Wire: CRC-8 (host vs peer, Maxim example ROM)" begin
    @test PWC.ow_crc8(UInt8[0x02, 0x1C, 0xB8, 0x01, 0x00, 0x00, 0x00]) == 0xA2     # Maxim AN27 example
    rng = MersenneTwister(8)
    for _ in 1:100
        d = rand(rng, UInt8, rand(rng, 1:12)); @test PWC.ow_crc8(d) == ow_peer_crc(d)
    end
end

@testset "1-Wire READ ROM, CRC checked on the host" begin
    sim, img = chip(spec(CLK, ch("ow", "onewire", Dict("bus" => "uio3"))))
    dev = OwSlave(3, CLK, UInt8[0x01, 0x23, 0x45, 0x67, 0x89, 0xAB]); push!(sim.peers, dev)
    r = ow_touch!(sim, 0, vcat(PWC.ow_reset(), PWC.ow_write(0x33), fill(PWC.ow_read(), 8)))
    @test r[1] == 1                                           # presence
    rom = UInt8[PWC.ow_rx_bits(w, 8) for w in r[2:9]]
    @test rom == dev.rom && rom[1] == 0x28
    @test PWC.ow_crc8(rom[1:7]) == rom[8] && PWC.ow_crc8(rom) == 0
    @test dev.cmds == [(:rom, 0x33)]
    @test sim.contention == 0
end

@testset "1-Wire: no device, no presence" begin
    sim, img = chip(spec(CLK, ch("ow", "onewire", Dict("bus" => "uio3"))))
    @test ow_touch!(sim, 0, [PWC.ow_reset()]) == [0]
    @test PWC.ow_rx_bits(ow_touch!(sim, 0, [PWC.ow_read()])[1], 8) == 0xFF        # the pull-up reads 1s
end

@testset "1-Wire SEARCH ROM with two devices, MATCH ROM, READ SCRATCHPAD, CONVERT T" begin
    sim, img = chip(spec(CLK, ch("ow", "onewire", Dict("bus" => "uio5"))))
    a = OwSlave(5, CLK, UInt8[0x10, 0x00, 0x00, 0x00, 0x00, 0x01]; temp=0x0191, conv_us=1500.0)
    b = OwSlave(5, CLK, UInt8[0x10, 0x00, 0x00, 0x80, 0x00, 0x01]; temp=0xFF5E)
    push!(sim.peers, a); push!(sim.peers, b)
    roms = PWC.ow_search(c -> ow_touch!(sim, 0, c))
    @test sort(roms) == sort([a.rom, b.rom])
    @test all(r -> PWC.ow_crc8(r) == 0, roms)
    # MATCH ROM b, READ SCRATCHPAD: 9 bytes, CRC good, -10.125 C
    r = ow_touch!(sim, 0, vcat(PWC.ow_reset(), PWC.ow_write(0x55), PWC.ow_write.(b.rom), PWC.ow_write(0xBE),
                               fill(PWC.ow_read(), 9)))
    sp = UInt8[PWC.ow_rx_bits(w, 8) for w in r[2:10]]
    @test sp == b.scratch && PWC.ow_crc8(sp) == 0
    @test reinterpret(Int16, UInt16(sp[1]) | UInt16(sp[2]) << 8) / 16 == -10.125
    # CONVERT T on a (MATCH ROM), then poll read slots until it is done
    ow_touch!(sim, 0, vcat(PWC.ow_reset(), PWC.ow_write(0x55), PWC.ow_write.(a.rom), PWC.ow_write(0x44)))
    polls = 0
    while PWC.ow_rx_bits(ow_touch!(sim, 0, [PWC.ow_bits(1, 1)])[1], 1) == 0 && polls < 100
        polls += 1
    end
    @test 3 <= polls < 100
    @test (:func, 0x44) in a.cmds && !((:func, 0x44) in b.cmds)
    @test sim.contention == 0
end

"(start, low length) of every low pulse in a PinMonitor log, in us."
lows_us(log, clk) = [((log[k][1] - log[1][1]) / (clk / 1e6), (log[k+1][1] - log[k][1]) / (clk / 1e6))
                     for k in 1:length(log)-1 if log[k][2] == 0]

@testset "1-Wire timing (standard): reset, write 0 / write 1 / read slots" begin
    sim, img = chip(spec(CLK, ch("ow", "onewire", Dict("bus" => "uio3"))))
    mon = PinMonitor([3]); push!(sim.peers, mon)
    ow_touch!(sim, 0, [PWC.ow_reset(), PWC.ow_write(0x35)])          # no device: only the master's pulses
    run!(sim, 40_000)                                                  # the write slots after the reset result
    l = lows_us(mon.log, CLK)
    @test length(l) == 9
    @test 484.95 <= l[1][2] < 485.2 && l[1][2] >= 480              # reset low: 485 us +- 1 clock (>= 480)
    @test 485 + 70 + 410 <= l[2][1] - l[1][1] < 485 + 70 + 410 + 5    # reset + presence wait + recovery
    bits = [(0x35 >> k) & 1 for k in 0:7]
    for (k, b) in enumerate(bits)
        w = l[k+1][2]
        @test b == 1 ? (5.9 <= w <= 6.1) : (60.9 <= w <= 61.1)
    end
    @test all(d -> 69.9 <= d <= 70.1, diff([x[1] for x in l[2:end]]))  # 70 us slots
    @info "1-Wire standard: reset $(l[1][2]) us, write-1 low $(l[2][2]) us, write-0 low $(l[3][2]) us, slot $(l[3][1] - l[2][1]) us"
end

@testset "1-Wire overdrive: OVERDRIVE SKIP ROM, then READ ROM at overdrive speed" begin
    sim, img = chip(spec(CLK, ch("ow", "onewire", Dict("bus" => "uio3"))))
    dev = OwSlave(3, CLK, UInt8[0xA0, 0xB1, 0xC2, 0xD3, 0xE4, 0xF5]); push!(sim.peers, dev)
    mon = PinMonitor([3]); push!(sim.peers, mon)
    @test ow_touch!(sim, 0, [PWC.ow_reset(), PWC.ow_write(0x3C)]) == [1]
    run!(sim, 30_000)                                                  # the write slots after the reset result
    @test dev.od
    n0 = length(mon.log)
    r = ow_touch!(sim, 0, vcat(PWC.ow_reset(; overdrive=true), PWC.ow_write(0x33; overdrive=true),
                               fill(PWC.ow_read(; overdrive=true), 8)))
    @test r[1] == 1
    rom = UInt8[PWC.ow_rx_bits(w, 8) for w in r[2:9]]
    @test rom == dev.rom && PWC.ow_crc8(rom) == 0
    l = lows_us(mon.log[n0:end], CLK)
    @test 70.9 <= l[1][2] < 71.2                                      # overdrive reset (48-80)
    w = [x[2] for x in l[3:10]]                                       # 0x33 = 1,1,0,0,1,1,0,0
    @test all(k -> (0x33 >> (k - 1)) & 1 == 1 ? 1.2 <= w[k] <= 1.3 : 7.9 <= w[k] <= 8.1, 1:8)
    @test all(d -> 9.95 <= d <= 10.05, diff([x[1] for x in l[3:10]]))  # 10 us slots
end

# ================================================================================================== spec files, clocks
@testset "example specs compile (JSON and Markdown)" begin
    a = compile_spec(load_spec(joinpath(EX2, "serial2.json")))
    b = compile_spec(load_spec(joinpath(EX2, "serial2.md")))
    @test a.writes == b.writes
    @test sort([p["channel"] * "/" * p["role"] for p in a.programs]) == ["bus/rx", "bus/tx", "dmx/tx", "sensors/ow"]
    c = compile_spec(load_spec(joinpath(EX2, "lin_midi.md")))
    @test length(c.programs) == 4
end

@testset "rates at other clocks" begin
    rows = Any[]
    for clk in (10e6, 12e6, 16e6, 20e6, 24e6, 25e6, 32e6, 40e6, 48e6, 50e6, 66e6)
        for (proto, pins, kw, tol) in (("lin", Dict("bus" => "uio0"), (baud=19200,), 0.5),
                                       ("lin", Dict("bus" => "uio0"), (baud=9600,), 0.5),
                                       ("dmx_tx", Dict("tx" => "uo0"), (;), 2.0), ("dmx_rx", Dict("rx" => "ui0"), (;), 2.0),
                                       ("midi_rx", Dict("rx" => "ui0"), (;), 1.0), ("midi_tx", Dict("tx" => "uo0"), (;), 1.0),
                                       ("onewire", Dict("bus" => "uio0"), (;), 1.0))
            r = try
                img = compile_spec(spec(clk, ch("c", proto, pins; kw...)))
                img.channels[1]["rates"][1][4]
            catch e
                e isa ErrorException || rethrow()
                nothing
            end
            r === nothing || @test abs(r) <= tol
            push!(rows, (clk / 1e6, proto * (haskey(kw, :baud) ? " $(kw.baud)" : ""), r))
        end
    end
    @test all(r -> r[3] !== nothing, filter(r -> r[1] >= 16, rows))   # everything fits from 16 MHz up
    for (c, p, r) in rows
        r === nothing ? println("  $(c) MHz  $p: does not fit") : println("  $(c) MHz  $p: $(round(r, digits=4)) %")
    end
end

end
