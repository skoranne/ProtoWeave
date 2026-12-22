# Golden-model tests of the JTAG, SWD and PS/2 generators (jx/pwc/protocols_debug.jl): each spec is compiled, loaded
# through the host SPI port and run against independent peers written from IEEE 1149.1, ARM ADIv5 and the PS/2
# protocol description (jx/peers_debug.jl). The host side is the session code in jx/pwc/host_debug.jl, talking to
# the chip only through the TX / RX FIFOs. The last tests run both PS/2 roles against each other on one chip, and
# all four families on the four state machines at once.
#   julia --project=<env with JSON> jx/test_debug.jl
include(joinpath(@__DIR__, "pw_sim.jl"))
include(joinpath(@__DIR__, "peers.jl"))
include(joinpath(@__DIR__, "pwc", "ProtoWeaveCompiler.jl"))
using .PWC
include(joinpath(@__DIR__, "peers_serial2.jl"))       # od_pull!: several pullers on one open-drain line
include(joinpath(@__DIR__, "peers_targets.jl"))       # BoardWires
include(joinpath(@__DIR__, "peers_debug.jl"))
using Test, Random, Statistics

const CLK = 50e6
const EXD = joinpath(@__DIR__, "..", "examples", "protocols")

function chip(spec; cycles=8)
    img = compile_spec(spec)
    sim = PWSim(); run!(sim, cycles)
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    return sim, img
end
spec(chans...; clk=CLK) = Dict("clock_hz" => clk, "channels" => collect(chans))
ch(name, proto, pins; kw...) = merge(Dict{String,Any}("name" => name, "protocol" => proto, "pins" => pins),
                                     Dict{String,Any}(string(k) => v for (k, v) in kw))
pop_all!(sim, sm) = (st = fstat(sim, sm); st.rx > 0 ? hpop!(sim, sm, st.rx) : UInt32[])

"""The host's view of one state machine: `io(tx, nrx)` pushes the TX words as the FIFO takes them and returns the
next nrx RX words. Everything goes through the bit-level host SPI port."""
function fifo_io(sim, sm; step=60, maxc=4_000_000, bg=() -> nothing)
    return function (tx, nrx)
        q = collect(UInt32, tx); got = UInt32[]; c0 = sim.cyc
        while !isempty(q) || length(got) < nrx
            bg()                                             # whatever else the host serves meanwhile
            sim.cyc - c0 < maxc || error("fifo_io: no answer (sent all but $(length(q)), got $(length(got)) of $nrx)")
            st = fstat(sim, sm)
            k = min(4 - st.tx, length(q)); k > 0 && (hpush!(sim, sm, q[1:k]); deleteat!(q, 1:k))
            m = min(st.rx, nrx - length(got)); m > 0 && append!(got, hpop!(sim, sm, m))
            run!(sim, step)
        end
        return got
    end
end
"Run until the SM has taken everything from its TX FIFO and has been quiet for `quiet` clocks."
function settle!(sim, sm; quiet=12_000, maxc=2_000_000)
    c0 = sim.cyc
    while fstat(sim, sm).tx > 0 && sim.cyc - c0 < maxc
        run!(sim, 500)
    end
    run!(sim, quiet)
end

# ====================================================================================================== JTAG
const JP = Dict("tck" => "uo0", "tms" => "uo1", "tdi" => "uo2", "tdo" => "ui0")
const P_TCK, P_TMS, P_TDI, P_TDO = 8, 9, 10, 16

function jtag_chip(hz, taps; tdo_delay=2, clk=CLK, pins=JP, kw...)
    sim, img = chip(spec(ch("dbg", "jtag_ctrl", pins; tck_hz=hz); clk=clk))
    c = JtagChain(P_TCK, P_TMS, P_TDI, P_TDO, taps; tdo_delay=tdo_delay, kw...); push!(sim.peers, c)
    return sim, c, JtagHost(fifo_io(sim, 0)), img
end
const P_TRST, P_SRST, P_RTCK = 12, 7, 17
const JP_RST = merge(JP, Dict("trst" => "uo4", "srst" => "uio7"))
const JP_RTCK = merge(JP, Dict("rtck" => "ui1"))

# ======================================================================================================= SWD
const SP = Dict("swclk" => "uo3", "swdio" => "uio6")
const P_SWCLK, P_SWDIO = 11, 6

function swd_chip(hz; clk=CLK, idle=8, turnaround=1, fast=false, kw...)
    sim, img = chip(spec(ch("dbg", "swd_ctrl", SP; swclk_hz=hz, idle_cycles=idle, turnaround=turnaround, fast=fast); clk=clk))
    t = SwdTarget(P_SWCLK, P_SWDIO; kw...); push!(sim.peers, t)
    return sim, t, SwdHost(fifo_io(sim, 0)), img
end

# ======================================================================================================= SWO
const P_SWO = 18
"A chip with one swo_rx channel and a trace source. Returns the bytes the host read while `bytes` were sent."
function swo_run(baud, bytes; clk=CLK, gap=0.0, rate_error=0.0, pop=true, bad_stop=Int[], extra=20_000)
    sim, img = chip(spec(ch("trace", "swo_rx", Dict("swo" => "ui2"); baud=baud); clk=clk))
    drive!(sim, P_SWO, true); run!(sim, 200)
    src = SwoSource(P_SWO, clk / baud * (1 + rate_error); gap=gap); union!(src.bad_stop, bad_stop)
    push!(sim.peers, src); swo_send!(src, bytes)
    got = UInt32[]
    while !(isempty(src.queue) && src.t0 < 0)
        pop ? append!(got, pop_all!(sim, 0)) : run!(sim, 500)
    end
    run!(sim, extra); append!(got, pop_all!(sim, 0))
    return Int.(got), img, sim
end

# ================================================================================== PS/2 firmware and driver
"The PC-side driver on a ps2_host channel: one RX word per pop, `bg()` runs between polls."
function ps2_driver(sim, sm; bg=() -> nothing, step=2000)
    Ps2HostDriver(b -> hpush!(sim, sm, [b]),
                  () -> (bg(); run!(sim, step); fstat(sim, sm).rx > 0 ? hpop!(sim, sm, 1)[1] : nothing))
end
"""The chip's PS/2 device (SM0, uio0 / uio1) wired to its PS/2 host port (SM1, uio2 / uio3). `fw` is the firmware
behind the device channel: `command!(fw, word)` answers the host's commands. Returns (sim, driver, send): `send`
queues bytes for the device to transmit."""
function ps2_pair(fw, command!)
    sim, img = chip(spec(ch("key", "ps2_device", PP; sm=0, clock_hz=12_500),
                         ch("kbd", "ps2_host", Dict("clk" => "uio2", "data" => "uio3"); sm=1)))
    push!(sim.peers, BoardWires([(0, 2), (1, 3)], Tuple{Int,Int}[]))
    txq = UInt32[]
    function bg()                                           # the device firmware: commands in, bytes out
        for w in pop_all!(sim, 0)
            append!(txq, command!(fw, w))
        end
        k = min(4 - fstat(sim, 0).tx, length(txq)); k > 0 && (hpush!(sim, 0, txq[1:k]); deleteat!(txq, 1:k))
    end
    return sim, ps2_driver(sim, 1; bg=bg), bytes -> append!(txq, bytes)
end

# ====================================================================================================== PS/2
const PP = Dict("clk" => "uio0", "data" => "uio1")
const P_PCLK, P_PDAT = 0, 1
const US = 50                                           # clocks per microsecond at 50 MHz

function ps2_host_chip(; h=40US, kw...)
    sim, img = chip(spec(ch("kbd", "ps2_host", PP)))
    d = Ps2Device(P_PCLK, P_PDAT, h; kw...); push!(sim.peers, d)
    return sim, d, img
end
function ps2_device_chip(; hz=12_500)
    sim, img = chip(spec(ch("key", "ps2_device", PP; clock_hz=hz)))
    p = Ps2Port(P_PCLK, P_PDAT; us=US); push!(sim.peers, p)
    return sim, p, img
end
"Run until `f()` holds, the host popping the RX FIFO of `sm` every `every` clocks. Returns the RX words."
function serve!(f, sim, sm; every=2000, maxc=3_000_000, pop=true)
    got = UInt32[]; c0 = sim.cyc
    while !f(got) && sim.cyc - c0 < maxc
        run!(sim, every)
        pop && append!(got, pop_all!(sim, sm))
    end
    return got
end

# an ITM trace: synchronisation, text on port 0, a 32-bit value, timestamps, a DWT packet, an overflow
const ITM_TEXT = "Hello from ITM port 0!\n"
itm_stream() = vcat(itm_sync_packet(), itm_printf(ITM_TEXT), itm_sw_packet(1, 0xdeadbeef, 4), itm_lts_packet(5),
                    itm_hw_packet(2, 0x1234, 2), itm_overflow_packet(), itm_lts_packet(0x12345; tc=1),
                    itm_sw_packet(31, 0x7f, 1))
function itm_check(got)
    pk, rest = itm_decode(got)
    return isempty(rest) && itm_text(pk) == ITM_TEXT && pk[1].kind == :sync &&
           (kind=:sw, port=1, value=0xdeadbeef, size=4) in pk && (kind=:hw, port=2, value=0x1234, size=2) in pk &&
           (kind=:lts, tc=0, value=5) in pk && (kind=:lts, tc=1, value=0x12345) in pk && (kind=:overflow,) in pk &&
           pk[end] == (kind=:sw, port=31, value=0x7f, size=1)
end

@testset "JTAG, SWD and PS/2" begin

# ------------------------------------------------------------------------------------------------------ JTAG
@testset "JTAG: reset, IDCODE, instruction and data scans (TCK $(hz / 1e3) kHz)" for hz in (100e3, 1e6)
    tap = Tap(4, 0x4ba00477; userw=16, user=0x1234, state=:shdr)
    sim, c, h, img = jtag_chip(hz, [tap])
    jtag_reset!(h); settle!(sim, 0)
    @test tap.state == :rti && :tlr in tap.visited
    @test jtag_dr!(h, 0, 32) == 0x4ba00477                 # IDCODE is the data register after Test-Logic-Reset
    @test jtag_ir!(h, 2, 4) == 0b0001                      # Capture-IR gives ...01; the user register is selected
    settle!(sim, 0)
    @test tap.ir == 2 && tap.state == :rti
    @test jtag_dr!(h, 0xbeef, 16) == 0x1234                # captures the old value, Update-DR writes the new one
    @test jtag_dr!(h, 0x0f0f, 16) == 0xbeef
    settle!(sim, 0)
    @test tap.updates == UInt64[0xbeef, 0x0f0f] && tap.user == 0x0f0f
    @test jtag_ir!(h, 0xf, 4) == 0b0001                    # BYPASS: one bit of delay, captured as 0
    @test jtag_dr!(h, 0b1011_0110_1, 9) == 0b1011_0110_1 << 1 & 0x1ff
    settle!(sim, 0)
    @test c.violations == 0                                # TMS / TDI stable 2 clocks either side of rising TCK
    per = round(Int, CLK / hz)                             # clkdiv is fractional here (31.25, 3.125): a tick is
    shifts = filter(x -> x <= per + 4, c.periods)          # 4 clocks longer now and then, the average is exact
    @test per - 4 <= minimum(shifts) && abs(mean(shifts) - per) < 1
    @test c.min_high >= per ÷ 2 - 4 && c.min_low >= per ÷ 2 - 4
    @test img.channels[1]["rates"][1][3] ≈ hz
end

@testset "JTAG: a chain of three TAPs (IR 4, 5 and 8 bits, one without IDCODE)" begin
    t1 = Tap(4, 0x4ba00477; state=:pausedr); t2 = Tap(5, nothing; user=0x5aa5, state=:shir)
    t3 = Tap(8, 0x16400fdd; state=:rti)
    sim, c, h, _ = jtag_chip(1e6, [t1, t2, t3])
    @test jtag_chain!(h) == Any[0x16400fdd, nothing, 0x4ba00477]        # nearest TDO first
    settle!(sim, 0)
    @test all(t -> t.state == :rti, c.taps)
    # 17 instruction bits: the first bits sent end in the TAP nearest TDO. USER in the middle TAP, BYPASS around it
    @test jtag_ir!(h, 0xff | (2 << 8) | (15 << 13), 17) == 1 | (1 << 8) | (1 << 13)
    settle!(sim, 0)
    @test (t1.ir, t2.ir, t3.ir) == (0xf, 2, 0xff)
    # the data path is now bypass (1) + user (16) + bypass (1) bits
    @test jtag_dr!(h, Int(0xc3d2) << 1, 18) == Int(0x5aa5) << 1
    @test jtag_dr!(h, 0, 18) == Int(0xc3d2) << 1
    settle!(sim, 0)
    @test t2.updates[1] == 0xc3d2
    @test c.violations == 0
end

@testset "JTAG: maximum TCK = clock / 16 ($(CLK / 16 / 1e6) MHz), TDO up to 5 clocks after the falling edge" begin
    for dly in (0, 2, 5)
        tap = Tap(6, 0x0ba02477; user=0xa5c3)
        sim, c, h, img = jtag_chip(CLK / 16, [tap]; tdo_delay=dly)
        jtag_reset!(h)
        @test jtag_dr!(h, 0, 32) == 0x0ba02477
        @test jtag_ir!(h, 2, 6) == 1
        rng = MersenneTwister(dly); v = rand(rng, 0:0xffff)
        @test jtag_dr!(h, v, 16) == 0xa5c3
        @test jtag_dr!(h, 0, 16) == v
        settle!(sim, 0)
        @test c.violations == 0 && minimum(c.periods) == 16 && c.min_high == 8 && c.min_low == 8
    end
    # one clock beyond the documented bound (8 x clkdiv - 3 = 5 clocks) the TDO bits arrive too late
    sim, c, h, _ = jtag_chip(CLK / 16, [Tap(6, 0x0ba02477)]; tdo_delay=6)
    jtag_reset!(h)
    @test jtag_dr!(h, 0, 32) != 0x0ba02477
end

@testset "JTAG: 48 MHz clock, 2 MHz TCK; word formats; compiler checks" begin
    tap = Tap(4, 0x4ba00477)
    sim, c, h, img = jtag_chip(2e6, [tap]; clk=48e6)
    jtag_reset!(h)
    @test jtag_dr!(h, 0, 32) == 0x4ba00477
    @test minimum(c.periods) == 24
    # a 40-bit scan is cut into 16 + 16 + 7 bits with TMS low and the last bit with TMS high
    w, lens = jtag_shift_words(ones(Int, 40))
    @test lens == [16, 16, 7, 1] && w[1] == 0x8f && w[7] == 0xc0 && length(w) == 8
    @test jtag_pins_words(; trst=true) == UInt32[0x20, 0b10] && jtag_pins_words(; srst=true) == UInt32[0x20, 0b01]
    @test jtag_tms_words([1, 1, 0, 0]) == UInt32[0x13, 0b0011]
    @test jtag_rx_bits(0xa000, 3) == [1, 0, 1]
    @test_throws ErrorException compile_spec(spec(ch("d", "jtag_ctrl", JP; tck_hz=4e6)))                 # > clock / 16
    @test_throws ErrorException compile_spec(spec(ch("d", "jtag_ctrl", merge(JP, Dict("tms" => "ui1")); tck_hz=1e6)))
    @test_throws ErrorException compile_spec(spec(ch("d", "jtag_ctrl", Dict("tck" => "uo0"); tck_hz=1e6)))
end

# ------------------------------------------------------------------------------------------------------- SWD
@testset "SWD: select, DPIDR, power-up, MEM-AP memory access (SWCLK $(hz / 1e3) kHz)" for hz in (100e3, 1e6)
    sim, t, h, img = swd_chip(hz)
    @test swd_xfer!(h, false, true, 0x0).ack == SWD_NONE     # an SWJ-DP is a JTAG-DP until it sees the select sequence
    @test swd_connect!(h) == 0x2ba01477
    @test t.mode == :swd && t.resets == 1
    @test swd_powerup!(h) == 0xf0000000
    @test swd_ap_read!(h, 0xfc) == 0x24770011                # IDR of the MEM-AP, a posted read
    rng = MersenneTwister(Int(hz))
    w = rand(rng, UInt32, 6)
    swd_mem_write!(h, 0x20000100, w)
    @test [t.mem[UInt32(0x20000100 + 4k)] for k in 0:5] == w
    @test swd_mem_read!(h, 0x20000100, 6) == w
    @test swd_mem_read!(h, 0x20000108, 1) == w[3:3]
    settle!(sim, 0)
    @test t.violations == 0                                  # SWDIO stable 2 clocks either side of rising SWCLK
    @test sim.contention == 0                                # nobody drives against the other in a turnaround
    @test t.protocol_errors == 0 && !t.wdataerr && !t.stickyerr
    per = round(Int, CLK / hz)                               # fractional clkdiv: see the JTAG test
    @test per - 4 <= minimum(t.periods) && abs(mean(filter(x -> x <= per + 4, t.periods)) - per) < 1
    @test all(l -> l.ack == 1, t.log)
end

@testset "SWD: WAIT is retried, FAULT and the sticky flags, parity" begin
    sim, t, h, _ = swd_chip(1e6; swj=false)
    @test swd_connect!(h; swj=false) == 0x2ba01477
    # an AP access before the debug power-up request: FAULT and STICKYERR
    r = swd_xfer!(h, true, true, 0x0)
    @test r.ack == SWD_FAULT && t.stickyerr
    @test swd_xfer!(h, false, false, 0x8, 0x0).ack == SWD_FAULT           # SELECT is refused while the flag is set
    @test swd_read!(h, false, 0x4) & 0x20 != 0                           # CTRL/STAT can still be read: STICKYERR
    @test swd_powerup!(h) == 0xf0000000 && !t.stickyerr                  # ABORT clears it
    # WAIT: the read is sent again until the target answers; a write's data words are dropped and sent again
    t.wait_n = 3
    @test swd_read!(h, false, 0x0) == 0x2ba01477 && h.waits == 3
    t.wait_n = 2
    swd_write!(h, false, 0x8, 0x000000f0); h.select = 0xf0
    @test t.select == 0xf0 && h.waits == 5
    @test count(l -> l.ack == 2, t.log) == 5
    t.wait_n = 20
    @test swd_xfer!(h, false, true, 0x4).ack == SWD_WAIT                 # gives up after `retries`
    t.wait_n = 0
    # the parity of every write was made on the chip and accepted by the target
    for v in (0x00000000, 0xffffffff, 0x00000001, 0x80000000, 0x7fffffff, 0xdeadbeef)
        swd_write!(h, true, 0x4, v)                                      # bank 0xF: no such register, but checked
        @test !t.wdataerr && t.log[end].data == v
    end
    # the chip checks the parity of what it reads
    h.select = nothing
    @test swd_ap_read!(h, 0x00) == 0x00000000
    t.bad_read_parity = 1
    r = swd_xfer!(h, false, true, 0x0)
    @test r.ack == SWD_OK && r.parity_error && r.value == 0x2ba01477
    r = swd_xfer!(h, false, true, 0x0)
    @test r.ack == SWD_OK && !r.parity_error
    settle!(sim, 0)
    @test t.violations == 0 && sim.contention == 0
end

@testset "SWD: protocol errors and recovery by line reset" begin
    sim, t, h, _ = swd_chip(1e6; swj=false)
    h.io(swd_line_reset_words(), 0)
    # the first request after a line reset must read DPIDR: anything else is not answered
    @test swd_xfer!(h, false, true, 0x4).ack == SWD_NONE && t.protocol_errors == 1
    @test swd_xfer!(h, false, true, 0x0).ack == SWD_NONE                 # and nothing is, until the next reset
    @test swd_connect!(h; swj=false) == 0x2ba01477
    # a request with a wrong parity bit: no answer; a write's data words are dropped, the bus is left idle
    bad = swd_request(false, false, 0x8) ⊻ 0x20
    @test h.io(UInt32[1 | (bad << 1), 0x1111, 0x2222], 1) == UInt32[SWD_NONE]
    @test t.protocol_errors == 2 && t.select == 0
    @test swd_connect!(h; swj=false) == 0x2ba01477
    swd_write!(h, false, 0x8, 0x01000000)
    @test t.select == 0x01000000
    settle!(sim, 0)
    @test fstat(sim, 0).tx == 0 && t.violations == 0 && sim.contention == 0
    # the request bytes every SWD probe sends: read DPIDR, write ABORT, read CTRL/STAT, write SELECT, read RDBUFF,
    # write AP DRW
    @test [swd_request(false, true, 0x0), swd_request(false, false, 0x0), swd_request(false, true, 0x4),
           swd_request(false, false, 0x8), swd_request(false, true, 0xc), swd_request(true, false, 0xc)] ==
          [0xa5, 0x81, 0x8d, 0xb1, 0xbd, 0xbb]
end

@testset "SWD: maximum SWCLK = clock / 16, target output up to 13 clocks after the edge; idle cycles" begin
    for dly in (1, 6, 13), idle in (0, 8)
        sim, t, h, _ = swd_chip(CLK / 16; swj=false, out_delay=dly, idle=idle)
        @test swd_connect!(h; swj=false) == 0x2ba01477
        @test swd_powerup!(h) == 0xf0000000
        w = rand(MersenneTwister(dly + idle), UInt32, 3)
        swd_mem_write!(h, 0xe000ed00, w)
        @test swd_mem_read!(h, 0xe000ed00, 3) == w
        settle!(sim, 0)
        @test t.violations == 0 && sim.contention == 0 && minimum(t.periods) == 16
    end
    # one clock beyond the documented bound (16 x clkdiv - 3 = 13 clocks) the ACK is misread
    sim, t, h, _ = swd_chip(CLK / 16; swj=false, out_delay=14)
    h.io(swd_line_reset_words(), 0)
    @test swd_xfer!(h, false, true, 0x0).ack != SWD_OK
    @test_throws ErrorException compile_spec(spec(ch("d", "swd_ctrl", SP; swclk_hz=4e6)))
    @test_throws ErrorException compile_spec(spec(ch("d", "swd_ctrl", Dict("swclk" => "uo3", "swdio" => "uo4"); swclk_hz=1e6)))
    @test_throws ErrorException compile_spec(spec(ch("d", "swd_ctrl", SP; swclk_hz=1e6, idle_cycles=40)))
end

# ------------------------------------------------------------------------------------------------------ PS/2
@testset "PS/2 host: bytes from a keyboard, clock half period $(h ÷ US) us" for h in (30US, 40US, 50US)
    sim, d, _ = ps2_host_chip(; h=h)
    bytes = [0x1c, 0xf0, 0x1c, 0x00, 0xff, 0xaa, 0x55, 0xe0, 0x75]
    foreach(b -> ps2_dev_send!(d, b), bytes)
    got = serve!(g -> length(g) >= length(bytes), sim, 0)
    @test Int.(got) == bytes
    @test d.sent == bytes && d.aborted == 0
end

@testset "PS/2 host: frame errors, a device that stops, typing" begin
    sim, d, _ = ps2_host_chip()
    ps2_dev_send!(d, 0x1c); ps2_dev_send!(d, 0x32; bad_parity=true); ps2_dev_send!(d, 0x21; bad_stop=true)
    ps2_dev_send!(d, 0x23)
    got = serve!(g -> length(g) >= 4, sim, 0)
    @test got == UInt32[0x1c, 0x100, 0x100, 0x23]
    @test ps2_rx(got[2]) == (:frame_error, 0) && ps2_rx(got[1]) == (:byte, 0x1c)
    d.stall_after = 6; ps2_dev_send!(d, 0x5a)                             # 6 of 11 bits, then nothing
    got = serve!(g -> length(g) >= 1, sim, 0)
    @test got == UInt32[0x200] && ps2_rx(got[1]) == (:timeout, 0)
    ps2_dev_send!(d, 0x29)                                                # the next frame is read normally
    @test serve!(g -> length(g) >= 1, sim, 0) == UInt32[0x29]
    text = "hello world 42\n"
    foreach(b -> ps2_dev_send!(d, b), ps2_type_bytes(text))
    got = serve!(g -> length(g) >= 2 * 3 * length(text) ÷ 2, sim, 0; maxc=6_000_000)
    @test ps2_keys(Int.(got)) == text
end

@testset "PS/2 host: a full RX FIFO inhibits the device (nothing is lost)" begin
    sim, d, _ = ps2_host_chip()
    bytes = collect(0x10:0x1b)
    foreach(b -> ps2_dev_send!(d, b), bytes)
    run!(sim, 12 * 11 * 80US + 20_000)                       # time for all twelve, with nobody reading
    @test fstat(sim, 0).rx == 4 && length(d.sent) < length(bytes)
    @test !pin_level(sim, P_PCLK)                            # the chip holds the clock low
    got = serve!(g -> length(g) >= length(bytes), sim, 0)
    @test Int.(got) == bytes
end

@testset "PS/2 host: commands to the device" begin
    sim, d, _ = ps2_host_chip(; respond=b -> b == 0xff ? [0xfa, 0xaa] : [0xfa])
    hpush!(sim, 0, [0xed])
    got = serve!(g -> length(g) >= 2, sim, 0)
    @test d.rx == [(0xed, true, true)]                       # the device got the byte with good parity and stop
    @test got == UInt32[0x400, 0xfa] && ps2_rx(got[1]) == (:sent, true)
    hpush!(sim, 0, [0x02])                                   # the LED mask, an even-parity byte
    @test serve!(g -> length(g) >= 2, sim, 0) == UInt32[0x400, 0xfa]
    hpush!(sim, 0, [0xff])
    @test serve!(g -> length(g) >= 3, sim, 0) == UInt32[0x400, 0xfa, 0xaa]
    @test d.rx[2:3] == [(0x02, true, true), (0xff, true, true)]
    @test d.high_changes == 0                                # DATA only changed while the clock was low
    # a command queued while a scan code is arriving: the chip finishes reading the frame, then sends
    ps2_dev_send!(d, 0x1c)
    run!(sim, 2500 + 4 * 80US)
    hpush!(sim, 0, [0xf4])
    got = serve!(g -> length(g) >= 3, sim, 0)
    @test got == UInt32[0x1c, 0x400, 0xfa] && d.aborted == 0 && d.rx[end] == (0xf4, true, true)
    # nobody answers the request to send
    d.mute = true
    hpush!(sim, 0, [0xee])
    got = serve!(g -> length(g) >= 1, sim, 0; maxc=1_200_000)
    @test got == UInt32[0x500] && ps2_rx(got[1]) == (:no_clock, 0)
    @test pin_level(sim, P_PCLK) && pin_level(sim, P_PDAT)   # the bus is released again
end

@testset "PS/2 host: a command and a scan code that start at the same time (the device gives way)" begin
    # the keyboard starts its frame `off` clocks around the moment the chip starts to inhibit the bus: whichever
    # way the race goes, the command and the scan code each arrive exactly once
    aborted = 0
    for off in 0:400:6000
        sim, d, _ = ps2_host_chip()
        run!(sim, 3000)
        d.idle_min = 2500 + off; d.hi_since = sim.cyc; ps2_dev_send!(d, 0x1c)
        run!(sim, 1500); hpush!(sim, 0, [0xf4])
        got = serve!(g -> length(g) >= 3, sim, 0)
        @test sort(got) == UInt32[0x1c, 0xfa, 0x400]
        @test d.rx == [(0xf4, true, true)] && sort(d.sent) == [0x1c, 0xfa]
        aborted += d.aborted
    end
    @test aborted > 0                                        # some of the offsets did interrupt the keyboard
end

@testset "PS/2 device: frames and timing at $hz Hz" for hz in (10_000, 12_500, 16_000)
    sim, p, img = ps2_device_chip(; hz=hz)
    bytes = [0x1c, 0xf0, 0x1c, 0x00, 0xff, 0xaa, 0x55]
    q = UInt32.(bytes)
    while !isempty(q) || length(p.rx) < length(bytes)
        k = min(4 - fstat(sim, 0).tx, length(q)); k > 0 && (hpush!(sim, 0, q[1:k]); deleteat!(q, 1:k))
        run!(sim, 5000)
    end
    @test [r[1] for r in p.rx] == bytes
    @test all(r -> r[2] && r[3] && r[4], p.rx)                # start 0, odd parity, stop 1
    half = CLK / hz / 2
    @test all(x -> abs(x - half) <= 4, p.lows) && all(x -> abs(x - half) <= 4, p.highs)
    @test 30US - 4 <= minimum(p.lows) && maximum(p.highs) <= 50US + 4       # the PS/2 clock limits
    @test p.min_setup >= 5US && p.min_hold >= 5US             # DATA valid 5 us around the clock low phase
    @test p.low_changes == 0
    @test abs(img.channels[1]["rates"][1][3] - hz) / hz < 0.02
end

@testset "PS/2 device: inhibit, commands from the host" begin
    sim, p, _ = ps2_device_chip()
    # the host holds the clock low in the middle of a frame: the byte is sent again, complete
    hpush!(sim, 0, [0x1c, 0x32])
    run!(sim, 16 * 80US ÷ 2 + 6 * 80US)                       # the bus-idle wait, then 6 bits of the first frame
    @test 0 < length(p.bits) < 11
    ps2_port_inhibit!(p, sim.cyc, sim.cyc + 300US)
    run!(sim, 300US + 40 * 80US)
    @test [r[1] for r in p.rx] == [0x1c, 0x32] && all(r -> r[2] && r[3] && r[4], p.rx)
    @test pin_level(sim, P_PCLK) && pin_level(sim, P_PDAT)
    # a command: the chip clocks it in and acknowledges; the firmware behind the FIFO answers 0xFA
    ps2_port_send!(p, 0xed, sim.cyc + 100)
    got = serve!(g -> length(g) >= 1, sim, 0)
    @test got == UInt32[0xed]
    run!(sim, 4 * 80US); @test p.acks == [true]
    hpush!(sim, 0, [0xfa])
    run!(sim, 20 * 80US)
    @test p.rx[end] == (0xfa, true, true, true)
    # a command with a wrong parity bit is reported (and still acknowledged on the wire)
    ps2_port_send!(p, 0x02, sim.cyc + 100; bad_parity=true)
    got = serve!(g -> length(g) >= 1, sim, 0)
    @test got == UInt32[0x100] && p.acks == [true, true]
    # a command that arrives while a scan code is waiting: command first, then the scan code
    n = length(p.rx)
    ps2_port_send!(p, 0xf4, sim.cyc + 50)
    run!(sim, 20); hpush!(sim, 0, [0x23])
    got = serve!(g -> length(g) >= 1, sim, 0)
    @test got == UInt32[0xf4]
    run!(sim, 30 * 80US)
    @test [r[1] for r in p.rx[n+1:end]] == [0x23] && p.acks == [true, true, true]
    @test p.low_changes == 0
    @test_throws ErrorException compile_spec(spec(ch("k", "ps2_device", PP; clock_hz=20_000)))
    @test_throws ErrorException compile_spec(spec(ch("k", "ps2_device", Dict("clk" => "uo0", "data" => "uio1"))))
    @test_throws ErrorException compile_spec(spec(ch("k", "ps2_host", Dict("clk" => "uio0", "data" => "ui1"))))
end


# ------------------------------------------------------------------------------- JTAG: reset pins, RTCK, SVF
@testset "JTAG: TRST and SRST pins" begin
    tap = Tap(4, 0x4ba00477; user=0x1234)
    sim, c, h, img = jtag_chip(1e6, [tap]; pins=JP_RST, trst=P_TRST, srst=P_SRST)
    jtag_reset!(h)
    @test jtag_ir!(h, 2, 4) == 1
    settle!(sim, 0); @test tap.ir == 2 && tap.state == :rti
    @test pin_level(sim, P_TRST) && pin_level(sim, P_SRST)
    jtag_pins!(h; trst=true); settle!(sim, 0)
    @test !pin_level(sim, P_TRST) && pin_level(sim, P_SRST)
    @test c.trst_resets == 1 && tap.state == :tlr && tap.ir == 1          # reset without a single TCK
    jtag_pins!(h); settle!(sim, 0)
    @test pin_level(sim, P_TRST)
    h.io(jtag_tms_words([0]), 0)                                          # Test-Logic-Reset -> Run-Test/Idle
    @test jtag_dr!(h, 0, 32) == 0x4ba00477                                # IDCODE is selected again
    # SRST is open drain on a uio pin: low when asserted, not driven when released (the target may hold it low)
    jtag_pins!(h; srst=true); settle!(sim, 0)
    @test !pin_level(sim, P_SRST) && pin_level(sim, P_TRST)
    jtag_pins!(h); settle!(sim, 0)
    @test pin_level(sim, P_SRST)
    @test [l[2] for l in c.srst_log] == [false, true]
    drive_uio!(sim, P_SRST, false; od=true); run!(sim, 200)               # the target pulls its own reset low
    @test !pin_level(sim, P_SRST) && sim.contention == 0
    drive_uio!(sim, P_SRST, nothing); run!(sim, 20)
    jtag_pins!(h; trst=true, srst=true); settle!(sim, 0)
    @test !pin_level(sim, P_TRST) && !pin_level(sim, P_SRST)
    jtag_pins!(h); settle!(sim, 0)
    @test c.violations == 0 && c.trst_resets == 2
    # without reset pins the command is accepted and does nothing
    sim, c, h, _ = jtag_chip(1e6, [Tap(4, 0x4ba00477)])
    jtag_reset!(h); jtag_pins!(h; trst=true, srst=true); jtag_pins!(h)
    @test jtag_dr!(h, 0, 32) == 0x4ba00477
end

@testset "JTAG: adaptive clocking, target clock period $tclk clocks" for tclk in (1, 8, 60, 400)
    # the TAPs see TCK only through two flip-flops of their own clock, and return that on RTCK
    taps = [Tap(4, 0x07926041; user=0x1dea), Tap(5, nothing; user=0x0bad)]
    sim, c, h, img = jtag_chip(1e6, taps; pins=JP_RTCK, rtck=P_RTCK, tclk=tclk)
    @test jtag_chain!(h) == Any[nothing, 0x07926041]
    @test jtag_ir!(h, 2 | (2 << 5), 9) == 1 | (1 << 5)
    @test jtag_dr!(h, 0x3c3ca5a5, 32) == 0x1dea0bad        # the TAP nearest TDO comes out first (the low half)
    @test jtag_dr!(h, 0, 32) == 0x3c3ca5a5
    settle!(sim, 0; quiet=40 * tclk + 12_000)
    @test c.violations == 0
    # TCK never runs ahead of the target: every period is at least two synchroniser delays each way
    @test minimum(c.periods) >= max(120, 2 * tclk)        # 10 ticks of 12-16 clocks, or two target clocks each way
end

@testset "JTAG: RTCK stops (the target's clock is off): the SM halts with TCK low, and is restarted" begin
    tap = Tap(4, 0x07926041)
    sim, c, h, img = jtag_chip(1e6, [tap]; pins=JP_RTCK, rtck=P_RTCK, tclk=8)
    jtag_reset!(h)
    @test jtag_dr!(h, 0, 32) == 0x07926041
    @test hread!(sim, sm_addr(0, R_CTRL))[1] & 1 == 1              # running
    c.clock_stopped = true
    hpush!(sim, 0, jtag_tms_words([1, 0, 0]))                      # a scan starts and never gets an RTCK edge
    run!(sim, 60_000)                                              # the timeout is 1000 us = 50000 clocks
    ctrl = hread!(sim, sm_addr(0, R_CTRL))[1]
    @test ctrl & 1 == 0 && !pin_level(sim, P_TCK)                  # halted, TCK low
    @test occursin("halt", img.programs[1]["listing"][(ctrl>>8&0xff)+1])    # stopped on the halt instruction
    c.clock_stopped = false
    hwrite!(sim, sm_addr(0, R_CTRL), [0x6]); hwrite!(sim, sm_addr(0, R_CTRL), [0x1])    # restart at pc 0, FIFOs cleared
    jtag_reset!(h)
    @test jtag_dr!(h, 0, 32) == 0x07926041
    @test_throws ErrorException compile_spec(spec(ch("d", "jtag_ctrl", JP_RTCK; tck_hz=1e6, rtck_timeout_us=5000)))   # > 8191 ticks
end

@testset "JTAG: a slow target without adaptive clocking fails (the control for the test above)" begin
    sim, c, h, _ = jtag_chip(1e6, [Tap(4, 0x07926041)]; rtck=P_RTCK, tclk=60)   # the chip does not look at RTCK
    jtag_reset!(h)
    @test jtag_dr!(h, 0, 32) != 0x07926041
end

@testset "JTAG: an SVF file played on a chain (examples/protocols/chain.svf)" begin
    t1 = Tap(4, 0x4ba00477; state=:pausedr); t2 = Tap(5, nothing; user=0x5aa5, state=:shir)
    t3 = Tap(8, 0x16400fdd; state=:rti)
    sim, c, h, _ = jtag_chip(1e6, [t1, t2, t3]; pins=JP_RST, trst=P_TRST, srst=P_SRST)
    p = SvfPlayer(h)
    @test svf_run!(p, read(joinpath(EXD, "chain.svf"), String)) == 0
    settle!(sim, 0)
    @test p.scans == 6 && isempty(p.errors) && p.frequency == 1e6
    # the scan that ends in Pause-DR is never updated: its bits stay in the shift register and come out of the
    # next scan (the file expects them there), and only that scan's zeros reach Update-DR
    @test t2.updates == UInt64[0xc3d2, 0x0000, 0x0000]
    @test (t1.ir, t2.ir, t3.ir) == (0xf, 2, 0xff) && all(t -> t.state == :rti, c.taps)
    @test :pausedr in t2.visited && c.rises >= p.tck >= 100 && c.violations == 0
    # a wrong expectation is reported, with the statement, and the run goes on
    @test svf_run!(p, "SDR 16 TDI (0000) TDO (BEEF) MASK (FFFF);\nSDR 16 TDI (0000) TDO (0000);") == 1
    @test occursin("BEEF", p.errors[1]) && p.scans == 8
    # TRST ON resets the TAPs through the pin; the masked bits of a scan are not compared
    @test svf_run!(SvfPlayer(h), "TRST ON; TRST OFF; STATE IDLE; SDR 65 TDI (0) TDO (0FFFFFFFF16400FDD) MASK (000000000FFFFFFFF);") == 0
    settle!(sim, 0); @test c.trst_resets == 1
    @test tap_path(:IDLE, :IRSHIFT) == [1, 1, 0, 0] && tap_path(:DRPAUSE, :IDLE) == [1, 1, 0] && tap_path(:RESET, :RESET) == Int[]
    @test_throws ErrorException svf_run!(SvfPlayer(h), "PIO (HLX);")
end

@testset "SWD: fast=true, 2 ticks per bit: SWCLK = clock / 8 ($(CLK / 8 / 1e6) MHz), target output delay $dly clocks" for dly in (1, 3, 5)
    sim, t, h, img = swd_chip(CLK / 8; fast=true, out_delay=dly)
    @test swd_connect!(h) == 0x2ba01477
    @test swd_powerup!(h) == 0xf0000000 && swd_ap_read!(h, 0xfc) == 0x24770011
    w = rand(MersenneTwister(dly), UInt32, 5)
    swd_mem_write!(h, 0x20000000, w)
    @test swd_mem_read!(h, 0x20000000, 5) == w
    t.wait_n = 2; @test swd_dp_read!(h, 0x0, 0) == 0x2ba01477 && h.waits == 2
    settle!(sim, 0)
    @test t.violations == 0 && sim.contention == 0 && minimum(t.periods) == 8
    @test !t.wdataerr && t.protocol_errors == 0
end

@testset "SWD: fast=true beyond the bound, with turnaround 3, and at 1 MHz" begin
    sim, t, h, _ = swd_chip(CLK / 8; swj=false, fast=true, out_delay=6)        # one clock beyond 8 x clkdiv - 3
    h.io(swd_line_reset_words(), 0)
    @test swd_xfer!(h, false, true, 0x0).ack != SWD_OK
    sim, t, h, _ = swd_chip(CLK / 8; swj=false, fast=true, turnaround=3, trn=3)
    @test swd_connect!(h; swj=false) == 0x2ba01477 && swd_powerup!(h) == 0xf0000000
    swd_mem_write!(h, 0x20000000, UInt32[0x12345678, 0x9abcdef0])
    @test swd_mem_read!(h, 0x20000000, 2) == UInt32[0x12345678, 0x9abcdef0]
    settle!(sim, 0); @test t.violations == 0 && sim.contention == 0
    sim, t, h, _ = swd_chip(1e6; swj=false, fast=true)
    @test swd_connect!(h; swj=false) == 0x2ba01477
    settle!(sim, 0); @test t.violations == 0 && 46 <= minimum(t.periods) <= 50
    @test_throws ErrorException compile_spec(spec(ch("d", "swd_ctrl", SP; swclk_hz=7e6, fast=true)))
end

# ------------------------------------------------- SWD: turnaround, multi-drop, overrun detection, dormant
@testset "SWD: turnaround of $k clock periods (DLCR.TURNROUND = $(k - 1))" for k in 2:4
    sim, t, h, _ = swd_chip(1e6; swj=false, turnaround=k, trn=k)
    @test swd_connect!(h; swj=false) == 0x2ba01477
    @test swd_powerup!(h) == 0xf0000000
    @test swd_dp_read!(h, 0x4, 1) == UInt32(k - 1) << 8                    # DLCR
    w = rand(MersenneTwister(k), UInt32, 3)
    swd_mem_write!(h, 0x20000000, w)
    @test swd_mem_read!(h, 0x20000000, 3) == w
    t.wait_n = 2; @test swd_dp_read!(h, 0x0, 0) == 0x2ba01477 && h.waits == 2
    settle!(sim, 0)
    @test t.violations == 0 && sim.contention == 0
    # a chip compiled for another turnaround length does not get an answer it can use
    sim, t, h, _ = swd_chip(1e6; swj=false, turnaround=k - 1, trn=k)
    h.io(swd_line_reset_words(), 0)
    @test swd_xfer!(h, false, true, 0x0).ack != SWD_OK
end

@testset "SWD: multi-drop, two targets on one bus selected with TARGETSEL" begin
    ida, idb = 0x01002927, 0x11002927                                     # same part, instances 0 and 1
    sim, a, h, _ = swd_chip(1e6; swj=false, targetsel=ida, targetid=ida, dpidr=0x0bc12477)
    b = SwdTarget(P_SWCLK, P_SWDIO; swj=false, targetsel=idb, targetid=idb, dpidr=0x0bc12477); push!(sim.peers, b)
    # after a line reset neither answers: a plain DPIDR read deselects both
    @test_throws ErrorException swd_connect!(h; swj=false)
    @test a.ignored == 1 && b.ignored == 1
    @test swd_connect!(h; swj=false, targetsel=ida) == 0x0bc12477
    @test a.selected && !b.selected
    @test swd_dp_read!(h, 0x4, 2) == ida && swd_dp_read!(h, 0x4, 3) >> 28 == 0     # TARGETID, DLPIDR.TINSTANCE
    @test swd_powerup!(h) == 0xf0000000
    swd_mem_write!(h, 0x20000000, UInt32[0xaaaa0001])
    @test swd_connect!(h; swj=false, targetsel=idb) == 0x0bc12477
    @test b.selected && !a.selected
    @test swd_dp_read!(h, 0x4, 2) == idb && swd_dp_read!(h, 0x4, 3) >> 28 == 1
    @test swd_powerup!(h) == 0xf0000000
    swd_mem_write!(h, 0x20000000, UInt32[0xbbbb0002])
    @test a.mem[0x20000000] == 0xaaaa0001 && b.mem[0x20000000] == 0xbbbb0002
    @test swd_connect!(h; swj=false, targetsel=ida) == 0x0bc12477
    @test swd_powerup!(h) == 0xf0000000 && swd_mem_read!(h, 0x20000000, 1) == UInt32[0xaaaa0001]
    @test_throws ErrorException swd_connect!(h; swj=false, targetsel=0x21002927)   # nobody has that id
    settle!(sim, 0)
    @test sim.contention == 0 && a.violations == 0 && b.violations == 0      # the two never drive together
    @test swd_targetsel_words(ida) == UInt32[0x333, 0x2927, 0x0100]          # request 0x99 (write DP 0xC), bit 9 set
end

@testset "SWD: overrun detection mode (a data phase after every ACK)" begin
    sim, t, h, _ = swd_chip(1e6; swj=false)
    @test swd_connect!(h; swj=false) == 0x2ba01477
    swd_write!(h, false, 0x0, 0x1e); swd_write!(h, false, 0x4, 0x50000001)   # power-up and ORUNDETECT
    h.anyway = true                                                       # the host now always runs the data phase
    @test swd_read!(h, false, 0x4) == 0xf0000001
    t.wait_n = 3
    @test swd_read!(h, false, 0x0) == 0x2ba01477 && h.waits == 3           # WAIT + 33 ignored bits, three times
    t.wait_n = 2
    swd_write!(h, false, 0x8, 0x000000f0); h.select = 0xf0
    @test t.select == 0xf0 && h.waits == 5
    w = rand(MersenneTwister(3), UInt32, 4)
    swd_mem_write!(h, 0x20000040, w)
    t.wait_n = 1
    @test swd_mem_read!(h, 0x20000040, 4) == w
    settle!(sim, 0)
    @test t.violations == 0 && sim.contention == 0 && t.protocol_errors == 0
    # the control: the target in overrun-detection mode, the host skipping the data phase after a WAIT. The two
    # lose step, and only a line reset recovers
    h.anyway = false; t.wait_n = 1
    r1 = swd_xfer!(h, false, true, 0x0); r2 = swd_xfer!(h, false, true, 0x0)
    @test !(r1.ack == SWD_OK && r2.ack == SWD_OK && r2.value == 0x2ba01477 && t.protocol_errors == 0)
    @test swd_connect!(h; swj=false) == 0x2ba01477
end

@testset "SWD: a dormant DP is woken with the Selection Alert sequence, and put back" begin
    sim, t, h, _ = swd_chip(1e6; dormant=true)
    @test_throws ErrorException swd_connect!(h; swj=false)                 # a line reset alone does nothing
    @test_throws ErrorException swd_connect!(h; swj=true)                  # nor does JTAG-to-SWD
    @test t.mode == :dormant
    @test swd_connect!(h; dormant=true) == 0x2ba01477
    @test t.mode == :swd && swd_powerup!(h) == 0xf0000000
    h.io(swd_to_dormant_words(), 0); settle!(sim, 0)
    @test t.mode == :dormant
    @test swd_xfer!(h, false, true, 0x0).ack == SWD_NONE
    @test swd_connect!(h; dormant=true) == 0x2ba01477
    settle!(sim, 0)
    @test t.violations == 0 && sim.contention == 0
    @test length(swd_dormant_wake_words()) == 2 * (1 + 8 + 2 + 5)
end

# ------------------------------------------------------------------------------------------------------- SWO
@testset "SWO: ITM trace at $baud baud, $(clk / 1e6) MHz clock" for (baud, clk, gap) in
        ((115_200, CLK, 0.0), (230_400, CLK, 0.0), (460_800, CLK, 20.0), (781_250, CLK, 40.0), (1_000_000, CLK, 50.0),
         (1_562_500, CLK, 80.0), (1_500_000, 48e6, 80.0))
    bytes = itm_stream()
    got, img, sim = swo_run(baud, bytes; clk=clk, gap=gap)
    @test got == bytes
    @test itm_check(got)
    @test occursin(clk / (64baud) >= 1 ? "16 ticks" : "8 ticks", img.channels[1]["notes"][1])
end

@testset "SWO: baud rate error, bad stop bits, overflow" begin
    bytes = itm_stream()
    for (baud, gap) in ((115_200, 0.0), (1_562_500, 80.0)), e in (-0.02, 0.02)
        @test swo_run(baud, bytes; gap=gap, rate_error=e)[1] == bytes       # +-2 % at 16 and at 8 ticks per bit
    end
    # what the host port can drain: a continuous stream at 460800 baud arrives whole (46 k bytes/s); at 781250 baud
    # back to back bytes are lost, whole, and what follows a gap still decodes
    @test swo_run(460_800, bytes)[1] == bytes
    got = swo_run(781_250, vcat(bytes, bytes))[1]
    @test length(got) < 2 * length(bytes) && issubset(got, bytes) && got[1:6] == bytes[1:6]
    # a frame with a 0 stop bit is dropped, the frames around it are not disturbed
    got, _, _ = swo_run(115_200, collect(0x41:0x4a); bad_stop=[4, 7], gap=2.0)
    @test got == [0x41, 0x42, 0x43, 0x45, 0x46, 0x48, 0x49, 0x4a]
    # nobody reads: the FIFO keeps the first four bytes, the rest are dropped whole, and the stream stays aligned
    sim, img = chip(spec(ch("trace", "swo_rx", Dict("swo" => "ui2"); baud=1_562_500)))
    drive!(sim, P_SWO, true); run!(sim, 200)
    src = SwoSource(P_SWO, 32.0); push!(sim.peers, src)
    swo_send!(src, collect(0x30:0x3b)); run!(sim, 12 * 10 * 32 + 400)
    @test Int.(pop_all!(sim, 0)) == [0x30, 0x31, 0x32, 0x33]
    swo_send!(src, [0x55, 0xaa]); run!(sim, 2000)
    @test Int.(pop_all!(sim, 0)) == [0x55, 0xaa]
    # the decoder keeps an incomplete packet for the next call
    pk, rest = itm_decode(vcat(itm_printf("ab"), itm_sw_packet(1, 0xdeadbeef, 4)[1:3]))
    @test itm_text(pk) == "ab" && rest == [0x0b, 0xef, 0xbe]
    @test_throws ErrorException compile_spec(spec(ch("t", "swo_rx", Dict("swo" => "ui2"); baud=2_000_000)))   # > clock / 32
    @test_throws ErrorException compile_spec(spec(ch("t", "swo_rx", Dict("swo" => "uo7"); baud=115_200)) |>
                                             s -> (s["channels"][1]["pins"]["swo"] = "ui6"; s))   # a host pin
end

# ---------------------------------------------------------- PS/2: firmware and driver layers over the wire
@testset "PS/2: a keyboard (firmware on the chip's device port) and a PC (driver on its host port)" begin
    kb = Ps2Keyboard()
    sim, drv, send = ps2_pair(kb, ps2_kbd_command!)
    r = ps2_kbd_init!(drv; leds=0b101)                       # reset, read id, set LEDs, enable
    @test r.bat == 0xaa && r.id == [0xab, 0x83]
    @test kb.commands == [0xff, 0xf2, 0xed, 0b101, 0xf4] && kb.leds == 0b101 && kb.enabled
    @test ps2_command!(drv, 0xee) == Int[]                   # echo
    ps2_command!(drv, 0xf3, 0x00)                            # typematic: 250 ms delay, 30 per second
    @test kb.typematic == 0
    @test_throws ErrorException ps2_command!(drv, 0x77)      # an unknown command is refused (0xFE) three times
    @test drv.resends == 3
    # typing, with Shift for capitals and symbols, then keys with the 0xE0 prefix and Pause
    text = "Hello, World! (42)\n"
    bytes = vcat(ps2_type_bytes(text), ps2_kbd_key!(kb, "up", true), ps2_kbd_key!(kb, "up", false),
                 ps2_kbd_key!(kb, "delete", true), ps2_kbd_key!(kb, "delete", false), ps2_kbd_key!(kb, "pause", true),
                 ps2_kbd_key!(kb, "f7", true), ps2_kbd_key!(kb, "rctrl", true), ps2_kbd_key!(kb, "rctrl", false))
    send(bytes)
    dec = Ps2KeyDecoder()
    foreach(b -> ps2_key_feed!(dec, b), ps2_read!(drv, length(bytes)))
    @test String(dec.text) == text
    @test dec.events[end-7:end] == [("up", true), ("up", false), ("delete", true), ("delete", false), ("pause", true),
                                    ("f7", true), ("rctrl", true), ("rctrl", false)]
    # a key held down repeats: 250 ms, then every 33.4 ms (the rate set above)
    send(ps2_kbd_key!(kb, "a", true; now=10.0))
    rep = ps2_kbd_tick!(kb, 10.0 + 0.25 + 3.5 * 8 * 0.00417)
    @test rep == [0x1c, 0x1c, 0x1c, 0x1c]
    send(rep); send(ps2_kbd_key!(kb, "a", false))
    @test ps2_read!(drv, 7) == [0x1c, 0x1c, 0x1c, 0x1c, 0x1c, 0xf0, 0x1c]
    @test ps2_kbd_tick!(kb, 20.0) == Int[]
    @test PWC.ps2_typematic_delay(0x2b) == 0.5 && isapprox(PWC.ps2_typematic_period(0x2b), 0.0917; atol=1e-3)   # the defaults
    # a disabled keyboard sends nothing; a command that arrived with a parity error is asked for again
    ps2_command!(drv, 0xf5)
    @test ps2_kbd_key!(kb, "a", true) == Int[] && ps2_kbd_command!(kb, 0x100) == [0xfe]
    @test sim.contention == 0
end

@testset "PS/2: a mouse with a wheel" begin
    ms = Ps2Mouse()
    sim, drv, send = ps2_pair(ms, ps2_mouse_command!)
    r = ps2_mouse_init!(drv)                                 # reset, the 200 / 100 / 80 knock, id, enable
    @test r.bat == 0xaa && r.id == 3 && ms.enabled
    moves = [(5, -3, 0, true, false, false), (-200, 127, 1, false, true, false), (255, -256, -1, false, false, true),
             (0, 0, 0, false, false, false), (-1, 1, 7, true, true, true)]
    for (dx, dy, dz, l, rr, m) in moves
        send(ps2_mouse_move!(ms, dx, dy; left=l, right=rr, middle=m, dz=dz))
    end
    ev = ps2_mouse_decode(ps2_read!(drv, 4 * length(moves)); wheel=true)
    @test [(e.dx, e.dy, e.dz, e.left, e.right, e.middle) for e in ev] == moves && !any(e -> e.overflow, ev)
    @test ps2_command!(drv, 0xe9; reply=3) == [0x27, 0x02, 80]             # status: enabled, all buttons, rate 80
    # a plain mouse: no knock, id 0, 3-byte packets; out-of-range movement sets the overflow bits
    ms2 = Ps2Mouse(); sim, drv, send = ps2_pair(ms2, ps2_mouse_command!)
    @test ps2_mouse_init!(drv; wheel=false).id == 0
    send(ps2_mouse_move!(ms2, 300, -4; left=true))
    e = ps2_mouse_decode(ps2_read!(drv, 3))[1]
    @test (e.dx, e.dy, e.left, e.overflow) == (255, -4, true, true)
    @test ps2_mouse_decode([0x00, 0x09, 0x05, 0xfe]) == ps2_mouse_decode([0x09, 0x05, 0xfe])   # resynchronises on bit 3
end

@testset "PS/2: the driver asks for a byte again after a parity error (0xFE)" begin
    sim, d, _ = ps2_host_chip(; respond=b -> b == 0xfe ? [0x5a] : [0xfa])
    drv = ps2_driver(sim, 0)
    ps2_dev_send!(d, 0x5a; bad_parity=true); ps2_dev_send!(d, 0x29)
    @test ps2_read!(drv, 2) == [0x29, 0x5a] || ps2_read!(drv, 0) == Int[]
    @test drv.resends == 1 && d.rx == [(0xfe, true, true)] && d.sent == [0x5a, 0x29, 0x5a]
    d.mute = true
    @test_throws ErrorException ps2_command!(drv, 0xf4)      # no device: the chip reports 0x500
end

# ------------------------------------------------------------------------------------ both ends, and everything
@testset "examples/protocols/debug: JSON and Markdown give the same image" begin
    @test compile_spec(load_spec(joinpath(EXD, "debug.json"))).writes == compile_spec(load_spec(joinpath(EXD, "debug.md"))).writes
end

@testset "examples/protocols/probe: JTAG with RTCK and reset pins, SWD, SWO and a PS/2 port at once" begin
    img = compile_spec(load_spec(joinpath(EXD, "probe.md")))
    sm(name, role) = sm_of(img, name, role)
    @test sort([p["sm"] for p in img.programs]) == [0, 1, 2, 3] && isempty(img.warnings)
    sim = PWSim(); run!(sim, 8)
    tap = Tap(4, 0x4ba00477; user=0x7e57)
    jc = JtagChain(P_TCK, P_TMS, P_TDI, P_TDO, [tap]; trst=P_TRST, srst=P_SRST, rtck=P_RTCK, tclk=24)
    st = SwdTarget(P_SWCLK, P_SWDIO); src = SwoSource(P_SWO, CLK / 115_200)
    kbd = Ps2Device(2, 3, 40US)
    drive!(sim, P_SWO, true)
    push!(sim.peers, jc, st, src, kbd)
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    trace = UInt32[]; keys = UInt32[]
    bg() = (append!(trace, pop_all!(sim, sm("trace", "swo"))); append!(keys, pop_all!(sim, sm("kbd", "ps2_host"))))
    jh = JtagHost(fifo_io(sim, sm("jtag", "jtag"); bg=bg)); wh = SwdHost(fifo_io(sim, sm("swd", "swd"); bg=bg))
    swo_send!(src, itm_stream()); foreach(b -> ps2_dev_send!(kbd, b), ps2_type_bytes("Probe 1"))
    jtag_pins!(jh; trst=true); jtag_pins!(jh)
    @test jtag_chain!(jh) == Any[0x4ba00477]
    @test swd_connect!(wh) == 0x2ba01477 && swd_powerup!(wh) == 0xf0000000
    @test jtag_ir!(jh, 2, 4) == 1 && jtag_dr!(jh, 0xc0de, 16) == 0x7e57
    w = rand(MersenneTwister(11), UInt32, 3)
    swd_mem_write!(wh, 0x20000000, w)
    @test swd_mem_read!(wh, 0x20000000, 3) == w && jtag_dr!(jh, 0, 16) == 0xc0de
    c0 = sim.cyc
    while !(isempty(src.queue) && src.t0 < 0 && ps2_dev_idle(kbd)) && sim.cyc - c0 < 4_000_000
        bg(); run!(sim, 1000)
    end
    run!(sim, 20_000); bg()
    @test itm_check(Int.(trace))
    @test ps2_keys(Int.(keys)) == "Probe 1"
    # two TRST resets: the commanded one, and the one at power-up. Until the image is loaded every uo pin is low,
    # so a TRST* (or a push-pull SRST) on a uo pin holds the target in reset while the chip is configured
    @test (jc.violations, jc.trst_resets, st.violations, sim.contention) == (0, 2, 0, 0)
end

@testset "all four on one chip: JTAG chain, SWD target, and the chip's PS/2 device typing into its PS/2 host" begin
    img = compile_spec(load_spec(joinpath(EXD, "debug.md")))
    sm(name, role) = sm_of(img, name, role)
    @test sort([p["sm"] for p in img.programs]) == [0, 1, 2, 3] && isempty(img.warnings)
    sim = PWSim(); run!(sim, 8)
    tap = Tap(4, 0x4ba00477; user=0x7e57)
    jc = JtagChain(P_TCK, P_TMS, P_TDI, P_TDO, [tap]); st = SwdTarget(P_SWCLK, P_SWDIO)
    # board wires: the PS/2 device's clock / data (uio0 / uio1) to the PS/2 host's (uio2 / uio3)
    push!(sim.peers, jc, st, BoardWires([(0, 2), (1, 3)], Tuple{Int,Int}[]))
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    sj, ss, sd, sh = sm("jtag", "jtag"), sm("swd", "swd"), sm("key", "ps2_device"), sm("kbd", "ps2_host")
    text = "jtag swd ps2"
    keyq = UInt32.(ps2_type_bytes(text)); typed = UInt32[]
    # the keyboard firmware and the PC driver run in the background of every FIFO access of the debug sessions
    function background()
        k = min(4 - fstat(sim, sd).tx, length(keyq)); k > 0 && (hpush!(sim, sd, keyq[1:k]); deleteat!(keyq, 1:k))
        append!(typed, pop_all!(sim, sh))
    end
    function io_bg(s)
        f = fifo_io(sim, s)
        return (tx, nrx) -> (background(); f(tx, nrx))
    end
    jh = JtagHost(io_bg(sj)); wh = SwdHost(io_bg(ss))
    @test jtag_chain!(jh) == Any[0x4ba00477]
    @test swd_connect!(wh) == 0x2ba01477
    @test swd_powerup!(wh) == 0xf0000000
    @test jtag_ir!(jh, 2, 4) == 1
    w = rand(MersenneTwister(7), UInt32, 4)
    swd_mem_write!(wh, 0x20000000, w)
    @test jtag_dr!(jh, 0xc0de, 16) == 0x7e57
    @test swd_mem_read!(wh, 0x20000000, 4) == w
    @test jtag_dr!(jh, 0, 16) == 0xc0de
    c0 = sim.cyc
    while (length(typed) < 3 * length(text) || !isempty(keyq)) && sim.cyc - c0 < 6_000_000
        background(); run!(sim, 2000)
    end
    @test ps2_keys(Int.(typed)) == text
    @test jc.violations == 0 && st.violations == 0 && sim.contention == 0
end

end
