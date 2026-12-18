# Protocol conformance matrix: the standard settings of the contest brief, compiled by the protocol compiler, loaded
# into the golden model through the bit-level host SPI port, and run against the independent peers (peers.jl,
# peers_generic.jl). Every row is a real transfer, checked by the peer, and the rates are measured on the pins.
#
#   julia --project=<env with JSON> jx/test_matrix.jl            # runs the sweep (3-5 min), writes the results
#   julia --project=<env with JSON> jx/test_matrix.jl --tables   # only rewrites the tables from the JSON
#
# Writes docs/protocol_matrix.json (machine-readable) and regenerates the tables between the
# <!-- matrix:NAME --> ... <!-- /matrix:NAME --> markers in docs/PROTOCOLS.md, so the tables there are test output.
#
#   UART TX / RX at the common baud rates (50 MHz and 48 MHz), frame formats, RX tolerance to a baud-rate error
#   SPI controller, modes 0-3 x SCK 100 kHz / 1 MHz / maximum x 8-bit MSB first and 16-bit LSB first
#   I2C controller at 100 kHz, 400 kHz and 1 MHz: write, repeated-START read, NACK; SCL frequency, tLOW, tHIGH
#   Concurrency: the four-protocol spec of the README, UART + SPI + I2C + CAN, and the fast lane (USB full speed,
#   10BASE-T) beside state-machine protocols
include(joinpath(@__DIR__, "pw_sim.jl"))
include(joinpath(@__DIR__, "peers.jl"))
include(joinpath(@__DIR__, "pwc", "ProtoWeaveCompiler.jl"))
using .PWC
include(joinpath(@__DIR__, "peers_generic.jl"))
using Test, Random, Printf, Statistics, Dates
using JSON

const ROOT = normpath(joinpath(@__DIR__, ".."))
const EX = joinpath(ROOT, "examples", "protocols")
const T_START = time()

# ------------------------------------------------------------------------------------------------ helpers
function chip(spec; cycles=8)
    img = compile_spec(spec)
    sim = PWSim(); run!(sim, cycles)
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    return sim, img
end
spec(clk, chans...) = Dict("clock_hz" => clk, "channels" => collect(chans))
ch(name, proto, pins; kw...) = merge(Dict{String,Any}("name" => name, "protocol" => proto, "pins" => pins),
                                     Dict{String,Any}(string(k) => v for (k, v) in kw))
"Compile, or return the compiler's error message (a rate the state machine cannot reach)."
tryimg(s) = try (compile_spec(s), nothing) catch e; (nothing, sprint(showerror, e)) end
rate_of(img, k=1) = (r = img.channels[k]["rates"][1]; (achieved=Float64(r[3]), err=Float64(r[4])))
clkdiv_of(img, k=1) = (img.programs[k]["regs"]["clkdiv"] >> 8) / 256
function drain!(sim, sm, n; maxc=2_000_000, step=500)
    got = UInt32[]; c0 = sim.cyc
    while length(got) < n && sim.cyc - c0 < maxc
        st = fstat(sim, sm); st.rx > 0 && append!(got, hpop!(sim, sm, st.rx)); run!(sim, step)
    end
    return got
end
function feed!(sim, sm, words; maxc=4_000_000, step=200)
    q = collect(UInt32, words); c0 = sim.cyc
    while !isempty(q) && sim.cyc - c0 < maxc
        k = min(4 - fstat(sim, sm).tx, length(q))
        k > 0 && (hpush!(sim, sm, q[1:k]); deleteat!(q, 1:k)); run!(sim, step)
    end
end
edges(log, bit) = [(c, (v >> bit) & 1) for (k, (c, v)) in enumerate(log)
                   if k > 1 && ((log[k-1][2] >> bit) & 1) != ((v >> bit) & 1)]
mhz(f) = f / 1e6
i2b(x) = UInt32(x) << 8                                         # an I2C controller FIFO word: the byte in [15:8]
const CLOCKS = (50e6, 48e6)
const RESULTS = Dict{String,Any}()
rec!(table, row) = push!(get!(RESULTS, table, Any[]), row)

# ================================================================================================ UART
const BAUDS = (1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600, 1_000_000, 1_500_000,
               1_562_500)
fmt_name(n, par, stop) = "$(n)$(uppercase(string(par)[1]))$(stop)"

"""UART TX: the chip sends 0x55 0x55 0x55 and one more byte; the peer receives at the *standard* baud rate (not the
chip's achieved rate), and a pin monitor measures the bit period over the 0x55 frames (an edge on every bit)."""
function uart_tx_row(clk, baud; n=8, par=:none, stop=1)
    s = spec(clk, ch("t", "uart_tx", Dict("tx" => "uo2"); baud=baud, data_bits=n, parity=string(par), stop_bits=stop))
    img, msg = tryimg(s)
    row = Dict{String,Any}("clock_hz" => clk, "baud" => baud, "format" => fmt_name(n, par, stop), "dir" => "tx")
    img === nothing && return merge!(row, Dict("status" => "unsupported", "reason" => msg))
    sim, _ = chip(s)
    per = clk / baud
    rx = GUartRx(10, per; n=n, parity=par, stop=stop); mon = PinMonitor([10]); append!(sim.peers, [rx, mon])
    data = n == 8 ? [0x55, 0x55, 0x55, 0xA3] : [rand(MersenneTwister(n), 0:(1 << n) - 1) for _ in 1:4]
    hwrite!(sim, G_SMEN, UInt32[0])                  # fill the FIFO before starting: frames back to back even at
    hpush!(sim, 0, UInt32.(data))                    # rates where one host-port word (>= 512 clocks) is slower
    hwrite!(sim, G_SMEN, UInt32[0x101])              # than a frame
    run!(sim, round(Int, per * (n + 4) * 5 + 2000))
    ok = [f[1] for f in rx.frames] == data && all(f -> f[2] && f[3], rx.frames)
    a = rate_of(img)
    row["clkdiv"] = clkdiv_of(img); row["achieved"] = a.achieved; row["error_pct"] = a.err
    if n == 8
        e = edges(mon.log, 0)
        # every edge is on a bit boundary: fit edge time = t0 + k * period (least squares over all edges), and the
        # largest distance of an edge from that grid (the barrel steps an SM every 4 clocks)
        k = [round(Int, (c - e[1][1]) / per) for (c, _) in e]; t = [Float64(c) for (c, _) in e]
        slope = sum((k .- mean(k)) .* (t .- mean(t))) / sum((k .- mean(k)) .^ 2)
        row["measured"] = clk / slope
        row["measured_error_pct"] = 100 * (row["measured"] - baud) / baud
        row["edge_jitter_ns"] = maximum(abs.(t .- (mean(t) .+ slope .* (k .- mean(k))))) / clk * 1e9
    end
    row["frames"] = length(rx.frames); row["status"] = ok ? "pass" : "FAIL"
    return row
end

"""UART RX: the peer sends four frames at `baud * (1 + err_pct/100)`; the chip receives them (and the parity is
checked on the host, PWC.uart_check)."""
function uart_rx_row(clk, baud; n=8, par=:none, stop=1, err_pct=0.0)
    s = spec(clk, ch("r", "uart_rx", Dict("rx" => "ui3"); baud=baud, data_bits=n, parity=string(par), stop_bits=stop))
    img, msg = tryimg(s)
    row = Dict{String,Any}("clock_hz" => clk, "baud" => baud, "format" => fmt_name(n, par, stop), "dir" => "rx",
                           "peer_error_pct" => err_pct)
    img === nothing && return merge!(row, Dict("status" => "unsupported", "reason" => msg))
    sim, _ = chip(s)
    per = clk / baud / (1 + err_pct / 100)
    tx = GUartTx(19, per; n=n, parity=par, stop=stop); push!(sim.peers, tx)
    data = [rand(MersenneTwister(n + 7), 0:(1 << n) - 1) for _ in 1:4]
    for d in data; uart_send!(tx, d); end
    got = drain!(sim, 0, 4; maxc=round(Int, per * (n + 5) * 6 + 20_000), step=max(500, round(Int, per)))
    chk = [PWC.uart_check(w, n, par) for w in got]
    ok = [c[1] for c in chk] == data && all(c -> c[2], chk)
    a = rate_of(img)
    merge!(row, Dict("clkdiv" => clkdiv_of(img), "achieved" => a.achieved, "error_pct" => a.err,
                     "frames" => length(got), "status" => ok ? "pass" : "FAIL"))
    return row
end

# ================================================================================================ SPI
const SPI_RATES = (100_000, 1_000_000, :max)
"""SPI controller: one CS transaction of three words, both directions checked by the SPI target peer; SCK measured
between rising edges inside a word, and the throughput over the whole CS-active time."""
function spi_row(clk, mode, rate, bits, msb)
    hz = rate == :max ? clk / 32 : rate                          # clkdiv >= 2, 4 ticks per SCK period
    s = spec(clk, ch("s", "spi_ctrl", Dict("sck" => "uo1", "mosi" => "uo2", "miso" => "ui1", "cs" => "uo3");
                     sck_hz=hz, mode=mode, bits=bits, bit_order=msb ? "msb" : "lsb"))
    row = Dict{String,Any}("clock_hz" => clk, "mode" => mode, "sck_hz" => hz, "max" => rate == :max, "bits" => bits,
                           "order" => msb ? "MSB" : "LSB")
    img, msg = tryimg(s)
    img === nothing && return merge!(row, Dict("status" => "unsupported", "reason" => msg))
    sim, _ = chip(s)
    rng = MersenneTwister(mode * 7 + bits)
    out = [rand(rng, 0:(1 << bits) - 1) for _ in 1:3]; back = [rand(rng, 0:(1 << bits) - 1) for _ in 1:3]
    t = GSpiTarget(9, 10, 17, 11; mode=mode, n=bits, msb=msb, reply=back); mon = PinMonitor([9, 11])
    append!(sim.peers, [t, mon])
    hwrite!(sim, G_SMEN, UInt32[0])                              # fill the TX FIFO first, so the throughput is the
    hpush!(sim, 0, UInt32.(vcat([2], out)))                      # state machine's, not the host port's
    hwrite!(sim, G_SMEN, UInt32[0x101])
    got = drain!(sim, 0, 3; maxc=round(Int, 3 * (bits + 4) * clk / hz + 50_000))
    ok = t.got == out && got == back
    rise = [c for (c, v) in edges(mon.log, 0) if v == ((mode >> 1) == 0 ? 1 : 0)]   # leading edges
    d = diff(rise); per = mean(filter(x -> x < 1.5 * median(d), d))  # SCK periods inside words
    cs = edges(mon.log, 1)
    merge!(row, Dict("clkdiv" => clkdiv_of(img), "achieved" => rate_of(img).achieved, "error_pct" => rate_of(img).err,
                     "measured_sck" => clk / per, "throughput_bps" => 3bits * clk / (cs[end][1] - cs[1][1]),
                     "status" => ok ? "pass" : "FAIL"))
    return row
end

# ================================================================================================ I2C
# UM10204 rev. 7, table 10: maximum fSCL and minimum tLOW / tHIGH per speed mode
const I2C_MODES = Dict(100_000 => ("Standard-mode", 4.7, 4.0), 400_000 => ("Fast-mode", 1.3, 0.6),
                       1_000_000 => ("Fast-mode Plus", 0.5, 0.26))
"""I2C controller against an EEPROM-style target: write two bytes at a register, read them back with a repeated
START, then address an absent device and expect a NACK. SCL is measured: the fastest period, tLOW and tHIGH."""
function i2c_row(clk, scl; mode=scl)
    s = spec(clk, ch("i", "i2c_ctrl", Dict("sda" => "uio0", "scl" => "uio1"); scl_hz=scl))
    sim, img = chip(s)
    t = I2cTarget(1, 0, 0x50); mon = PinMonitor([1, 0]); append!(sim.peers, [t, mon])
    S, P, R, N = 1, 2, 4, 8
    B(x) = UInt32(x) << 8
    cmds = UInt32[B(0xA0) | S, B(0x20), B(0x5A), B(0xC3) | P, B(0xA0) | S, B(0x20), B(0xA1) | S, R, R | N | P]
    feed!(sim, 0, cmds); got = drain!(sim, 0, length(cmds))
    wr = t.mem[0x21] == 0x5A && t.mem[0x22] == 0xC3 && all(==(0), got[1:7])
    rd = length(got) >= 9 && UInt8.(got[8:9] .& 0xff) == UInt8[0x5A, 0xC3]
    e = edges(mon.log, 0)
    lo = [e[k+1][1] - e[k][1] for k in 1:length(e)-1 if e[k][2] == 0]
    hi = [e[k+1][1] - e[k][1] for k in 1:length(e)-1 if e[k][2] == 1]
    rise = [c for (c, v) in e if v == 1]
    hpush!(sim, 0, UInt32[B(0x42) | S | P]); nack = drain!(sim, 0, 1)
    nk = length(nack) == 1 && nack[1] & 1 == 1
    name, tlow, thigh = I2C_MODES[mode]
    us(c) = c / clk * 1e6
    f = clk / minimum(diff(rise))
    lo_ok = us(minimum(lo)) >= tlow; hi_ok = us(minimum(hi)) >= thigh; f_ok = f <= mode * 1.0001
    Dict{String,Any}("clock_hz" => clk, "scl_hz" => scl, "mode_name" => name, "clkdiv" => clkdiv_of(img),
                     "measured_scl_max" => f, "measured_scl_typ" => clk / median(diff(rise)),
                     "tlow_us" => us(minimum(lo)), "thigh_us" => us(minimum(hi)), "tlow_min_us" => tlow,
                     "thigh_min_us" => thigh, "write" => wr, "read" => rd, "nack" => nk, "mode_hz" => mode,
                     "tlow_ok" => lo_ok, "thigh_ok" => hi_ok, "fscl_ok" => f_ok,
                     "contention" => sim.contention,
                     "status" => wr && rd && nk && sim.contention == 0 ? "pass" : "FAIL")
end

const FAILED = Ref(false)
const TABLES_ONLY = "--tables" in ARGS        # only regenerate the markdown from docs/protocol_matrix.json
if TABLES_ONLY
    merge!(RESULTS, JSON.parsefile(joinpath(ROOT, "docs", "protocol_matrix.json")))
else
try
@testset "protocol matrix" begin

@testset "UART $(dir) $(mhz(clk)) MHz" for clk in CLOCKS, dir in ("tx", "rx")
    for b in BAUDS
        r = dir == "tx" ? uart_tx_row(clk, b) : uart_rx_row(clk, b)
        rec!("uart", r)
        r["status"] == "unsupported" || @test r["status"] == "pass"
    end
end

@testset "UART formats $(mhz(clk)) MHz" for clk in CLOCKS
    for (n, par, stop) in ((7, :even, 1), (8, :odd, 2), (8, :even, 1), (7, :odd, 2)), b in (9600, 115200), dir in ("tx", "rx")
        r = dir == "tx" ? uart_tx_row(clk, b; n=n, par=par, stop=stop) : uart_rx_row(clk, b; n=n, par=par, stop=stop)
        rec!("uart_formats", r)
        @test r["status"] == "pass"
    end
end

@testset "UART RX tolerance to a baud-rate error (115200 8N1, 50 MHz)" begin
    for e in -8.0:1.0:8.0
        r = uart_rx_row(50e6, 115200; err_pct=e)
        rec!("uart_tolerance", r)
        abs(e) <= 3 && @test r["status"] == "pass"
    end
end

# SPI
@testset "SPI controller $(mhz(clk)) MHz" for clk in CLOCKS
    for mode in 0:3, rate in SPI_RATES, (bits, msb) in ((8, true), (16, false))
        r = spi_row(clk, mode, rate, bits, msb)
        rec!("spi", r)
        @test r["status"] == "pass"
    end
end

# I2C
# the standard rates, and 390 kHz / 950 kHz, where even the shortest single SCL period (the fractional divider moves
# an edge by one clock) stays within the mode's fSCL maximum
@testset "I2C controller $(mhz(clk)) MHz, $(scl ÷ 1000) kHz" for clk in CLOCKS,
        (scl, mode) in ((100_000, 100_000), (400_000, 400_000), (390_000, 400_000), (1_000_000, 1_000_000), (950_000, 1_000_000))
    r = i2c_row(clk, scl; mode=mode)
    rec!("i2c", r)
    @test r["status"] == "pass"
    @test r["tlow_ok"] && r["thigh_ok"]
    scl != mode && @test r["fscl_ok"]
end

# ================================================================================================ concurrency
@testset "concurrency: examples/protocols/mixed.md (UART TX + UART RX 7E1 + SPI + I2C)" begin
    sim, img = chip(load_spec(joinpath(EX, "mixed.md")))
    sm(n, r) = sm_of(img, n, r)
    urx = GUartRx(8, 50e6 / 115200); utx = GUartTx(16, 50e6 / 9600; n=7, parity=:even)
    spi = GSpiTarget(9, 10, 17, 11; reply=[0x11, 0x22, 0x33]); i2c = I2cTarget(1, 0, 0x50)
    append!(sim.peers, [urx, utx, spi, i2c])
    for d in (0x47, 0x50, 0x53); uart_send!(utx, d); end         # "GPS"
    hpush!(sim, sm("console", "tx"), UInt32.(codeunits("hi!")))
    hpush!(sim, sm("flash", "spi"), UInt32[2, 0x9F, 0x00, 0x00])
    hpush!(sim, sm("sensor", "i2c"), UInt32[i2b(0xA0) | 1, i2b(0x07), i2b(0x42) | 2])
    run!(sim, 3_000_000 ÷ 2)
    gps = [PWC.uart_check(w, 7, :even) for w in hpop!(sim, sm("gps", "rx"), fstat(sim, sm("gps", "rx")).rx)]
    r = Dict{String,Any}(
        "uart_tx" => [f[1] for f in urx.frames] == collect(codeunits("hi!")),
        "uart_rx" => [g[1] for g in gps] == [0x47, 0x50, 0x53] && all(g -> g[2], gps),
        "spi" => spi.got == [0x9F, 0x00, 0x00] && hpop!(sim, sm("flash", "spi"), 3) == UInt32[0x11, 0x22, 0x33],
        "i2c" => i2c.mem[8] == 0x42 && hpop!(sim, sm("sensor", "i2c"), 3) == zeros(UInt32, 3),
        "contention" => sim.contention)
    ok = r["uart_tx"] && r["uart_rx"] && r["spi"] && r["i2c"] && sim.contention == 0
    rec!("concurrency", Dict("name" => "mixed.md", "clock_hz" => 50e6,
        "sms" => "SM0 UART TX 115200 8N1, SM1 UART RX 9600 7E1, SM2 SPI mode 0 1 MHz, SM3 I2C 100 kHz",
        "checked" => "3 bytes out, 3 bytes in (parity checked), 3-byte SPI transaction both ways, I2C register write ACKed",
        "detail" => r, "status" => ok ? "pass" : "FAIL"))
    @test ok
end

@testset "concurrency: UART + SPI + I2C + CAN on the four SMs" begin
    s = spec(50e6, ch("con", "uart_tx", Dict("tx" => "uo0"); baud=115200),
             ch("spi", "spi_ctrl", Dict("sck" => "uo1", "mosi" => "uo2", "miso" => "ui1", "cs" => "uo3"); sck_hz=1e6, mode=3),
             ch("i2c", "i2c_ctrl", Dict("sda" => "uio0", "scl" => "uio1"); scl_hz=400_000),
             ch("can", "can_rx", Dict("rx" => "ui2"); bitrate=500_000))
    sim, img = chip(s)
    urx = GUartRx(8, 50e6 / 115200); spi = GSpiTarget(9, 10, 17, 11; mode=3, reply=[0xA5, 0x5A])
    i2c = I2cTarget(1, 0, 0x50); node = CanNode(2, 18, 100.0)   # the node reads uio2 (pulled up): only it drives the bus
    append!(sim.peers, [urx, spi, i2c, node])
    run!(sim, 1200)
    hpush!(sim, sm_of(img, "con", "tx"), UInt32.(codeunits("CAN")))
    hpush!(sim, sm_of(img, "spi", "spi"), UInt32[1, 0x3C, 0xC3])
    hpush!(sim, sm_of(img, "i2c", "i2c"), UInt32[i2b(0xA0) | 1, i2b(0x30), i2b(0x77) | 2])
    # the node starts now: from here the host polls the CAN receiver, one FIFO word per 15 bits (3 us at 500 kb/s);
    # a host busy elsewhere for longer than the 4-word FIFO lasts would stall the receiver (docs/PROTOCOL_COMPILER.md)
    can_send!(node, 0x2A5, UInt8[0xDE, 0xAD, 0xBE, 0xEF]); can_send!(node, 0x011, UInt8[0x01])
    w = UInt32[]; c0 = sim.cyc
    while count(x -> x & 0x8000 != 0, w) < 2 && sim.cyc - c0 < 600_000
        st = fstat(sim, sm_of(img, "can", "rx")); st.rx > 0 && append!(w, hpop!(sim, sm_of(img, "can", "rx"), st.rx))
        run!(sim, 400)
    end
    run!(sim, 20_000)
    cf = [(f.id, f.data, f.crc_ok) for f in PWC.can_rx_decode(w) if f !== nothing]
    r = Dict{String,Any}("uart_tx" => [f[1] for f in urx.frames] == collect(codeunits("CAN")),
        "spi" => spi.got == [0x3C, 0xC3] && hpop!(sim, sm_of(img, "spi", "spi"), 2) == UInt32[0xA5, 0x5A],
        "i2c" => i2c.mem[0x31] == 0x77 && hpop!(sim, sm_of(img, "i2c", "i2c"), 3) == zeros(UInt32, 3),
        "can" => cf == [(0x2A5, UInt8[0xDE, 0xAD, 0xBE, 0xEF], true), (0x011, UInt8[0x01], true)],
        "contention" => sim.contention)
    ok = r["uart_tx"] && r["spi"] && r["i2c"] && r["can"] && sim.contention == 0
    rec!("concurrency", Dict("name" => "uart_spi_i2c_can", "clock_hz" => 50e6,
        "sms" => "SM0 UART TX 115200, SM1 SPI mode 3 1 MHz, SM2 I2C 400 kHz, SM3 CAN RX 500 kb/s",
        "checked" => "3 UART bytes, 2-word SPI transaction both ways, I2C write ACKed, 2 CAN frames from a node decoded with CRC",
        "detail" => r, "status" => ok ? "pass" : "FAIL"))
    @test ok
end

@testset "concurrency: USB full-speed lane + UART + SPI + I2C (48 MHz)" begin
    s = spec(48e6, ch("con", "uart_tx", Dict("tx" => "uo0"); baud=115200),
             ch("spi", "spi_ctrl", Dict("sck" => "uo1", "mosi" => "uo2", "miso" => "ui1", "cs" => "uo3"); sck_hz=1e6),
             ch("i2c", "i2c_ctrl", Dict("sda" => "uio0", "scl" => "uio1"); scl_hz=400_000),
             ch("usb", "usb_fs", Dict("dp" => "uo5", "dm" => "uo6", "rx_dp" => "ui3", "rx_dm" => "ui4");
                tx_buffer=3, rx_buffer=3))
    sim, img = chip(s)
    urx = GUartRx(8, 48e6 / 115200); spi = GSpiTarget(9, 10, 17, 11; reply=[0x99]); i2c = I2cTarget(1, 0, 0x50)
    loop = s -> (drive_ui!(s, 19, pin_level(s, 13)); drive_ui!(s, 20, pin_level(s, 14)))   # D+/D- looped back
    append!(sim.peers, [urx, spi, i2c, loop])
    hwrite!(sim, G_PINOUT, UInt32[hread!(sim, G_PINOUT)[1] | (1 << 13)])   # J (D+ high) while the lane is idle
    data = UInt8[0xff, 0xff, 0xff, 0x00, 0x7e, 0xff, 0x80, 0x06, 0x12, 0x34]   # runs of 1s: bit stuffing
    pk = vcat(UInt8[0x80, 0xc3], data)                            # SYNC, DATA0 PID, data; the lane appends CRC16
    hwrite!(sim, 0x300, UInt32[reinterpret(UInt32, vcat(pk, zeros(UInt8, 4 - length(pk) % 4)))...])
    hpush!(sim, sm_of(img, "con", "tx"), UInt32.(codeunits("USB")))
    hpush!(sim, sm_of(img, "spi", "spi"), UInt32[0, 0x66])
    hpush!(sim, sm_of(img, "i2c", "i2c"), UInt32[i2b(0xA0) | 1, i2b(0x40), i2b(0x55) | 2])
    hwrite!(sim, L_RX, UInt32[(UInt32(1) << 31) | (UInt32(0x400) << 16) | 0x380])
    hwrite!(sim, L_TX, UInt32[(UInt32(1) << 31) | (UInt32(0x300) << 16) | length(pk)])
    run!(sim, 2000)
    st = hread!(sim, L_STAT)[1]
    rxd = reinterpret(UInt8, hread!(sim, 0x380, cld(1 + length(data) + 2, 4)))[1:1 + length(data)]
    run!(sim, 120_000)
    r = Dict{String,Any}("usb_fs" => st & 0x58 == 0x18 && Int(st >> 16) == 8 * (1 + length(data) + 2) &&
                                     rxd == vcat(UInt8[0xc3], data),
        "uart_tx" => [f[1] for f in urx.frames] == collect(codeunits("USB")),
        "spi" => spi.got == [0x66] && hpop!(sim, sm_of(img, "spi", "spi"), 1) == UInt32[0x99],
        "i2c" => i2c.mem[0x41] == 0x55 && hpop!(sim, sm_of(img, "i2c", "i2c"), 3) == zeros(UInt32, 3),
        "contention" => sim.contention)
    ok = r["usb_fs"] && r["uart_tx"] && r["spi"] && r["i2c"] && sim.contention == 0
    rec!("concurrency", Dict("name" => "usb_fs_lane_plus_3", "clock_hz" => 48e6,
        "sms" => "lane USB FS 12 Mb/s (buffers in SM3's quarter), SM0 UART TX 115200, SM1 SPI 1 MHz, SM2 I2C 400 kHz",
        "checked" => "USB FS packet (NRZI, stuffing, CRC16, SE0 EOP) looped back: CRC good, length and data match; UART, SPI, I2C transfers",
        "detail" => r, "status" => ok ? "pass" : "FAIL"))
    @test ok
end

@testset "concurrency: 10BASE-T (lane frames + link pulses + RX queue) + UART (40 MHz)" begin
    s = spec(40e6, ch("eth", "eth10", Dict("td_p" => "uo0", "td_n" => "uo1", "rd" => "ui0"); tx_buffer=3, rx_buffer=3),
             ch("con", "uart_tx", Dict("tx" => "uo2"); baud=115200))
    sim, img = chip(s)
    w4(b) = (b = vcat(b, zeros(UInt8, (4 - length(b) % 4) % 4));
             UInt32[UInt32(b[i]) | UInt32(b[i+1]) << 8 | UInt32(b[i+2]) << 16 | UInt32(b[i+3]) << 24 for i in 1:4:length(b)])
    b4(w) = reduce(vcat, [UInt8[(x >> (8k)) & 0xff for k in 0:3] for x in w])
    erx = EthRx(8, 9, 2, 25.0); urx = GUartRx(10, 40e6 / 115200); append!(sim.peers, [erx, urx])
    hpush!(sim, sm_of(img, "con", "tx"), UInt32.(codeunits("ETH")))
    frame = UInt8[0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02, 0, 0, 0, 0, 1, 0x08, 0x06, (1:46)...]
    pk = vcat(ETH_PREAMBLE, frame)
    hwrite!(sim, 0x300, w4(pk))
    hwrite!(sim, L_TX, UInt32[(UInt32(1) << 31) | (UInt32(0x300) << 16) | length(pk)])
    run!(sim, 20_000)
    txok = any(f -> f[1] == vcat(ETH_PREAMBLE, eth_fcs(frame)), erx.frames)
    etx = EthTx(16, 25.0; jitter=6.0); push!(sim.peers, etx)
    f = eth_fcs(rand(MersenneTwister(3), UInt8, 80))
    eth_send!(etx, sim.cyc * 25.0 + 2000.0, vcat(ETH_PREAMBLE, f))
    q = sm_of(img, "eth", "rxq")
    w = drain!(sim, q, 2)
    rxok = length(w) == 2 && w[2] & 0x18 == 0x18 && b4(hread!(sim, 0x300, cld(w[1], 32)))[1:w[1] ÷ 8] == f
    run!(sim, 20_000)
    r = Dict{String,Any}("eth_tx" => txok, "eth_rx" => rxok,
                         "uart_tx" => [x[1] for x in urx.frames] == collect(codeunits("ETH")), "contention" => sim.contention)
    ok = txok && rxok && r["uart_tx"] && sim.contention == 0
    rec!("concurrency", Dict("name" => "eth10_plus_uart", "clock_hz" => 40e6,
        "sms" => "lane 10BASE-T frames (buffers in SM3's quarter), SM0 link pulses, SM1 RX queue, SM2 UART TX 115200",
        "checked" => "60-byte frame sent with FCS (802.3 receiver model), 80-byte frame received with +-6 ns jitter, FCS good; UART bytes",
        "detail" => r, "status" => ok ? "pass" : "FAIL"))
    @test ok
end


end # testset
catch e
    e isa Test.TestSetException || rethrow()
    FAILED[] = true        # still write the results: the tables show which rows failed
end

# ================================================================================================ outputs
RESULTS["generated_by"] = "jx/test_matrix.jl"
RESULTS["date"] = string(Dates.today())
RESULTS["runtime_s"] = round(time() - T_START, digits=1)
open(joinpath(ROOT, "docs", "protocol_matrix.json"), "w") do io
    JSON.print(io, RESULTS, 1)
end
end # TABLES_ONLY

# --------------------------------------------------------------------------- markdown tables for docs/PROTOCOLS.md
f3(x) = @sprintf("%.3f", x)
fpct(x) = (abs(x) < 0.0005 ? "0.000" : @sprintf("%+.3f", x)) * " %"
frate(x) = x >= 1e6 ? @sprintf("%.4g M", x / 1e6) : x >= 1e3 ? @sprintf("%.4g k", x / 1e3) : @sprintf("%.4g", x)
mark(r) = r["status"] == "pass" ? "pass" : r["status"] == "unsupported" ? "-" : "**FAIL**"
rows(t; kw...) = [r for r in RESULTS[t] if all(get(r, string(k), nothing) == v for (k, v) in kw)]

function uart_table()
    io = IOBuffer()
    println(io, "| baud | TX 50 MHz: achieved (error) | measured on the pin (edge jitter) | RX 50 MHz: sampling rate (error) | ",
            "TX 48 MHz (error) | RX 48 MHz (error) |")
    println(io, "|---:|---|---|---|---|---|")
    for b in BAUDS
        c(clk, d) = (r = only(rows("uart"; clock_hz=clk, baud=b, dir=d));
                     r["status"] == "unsupported" ? "not reachable (max $(frate(clk / (4 * (d == "tx" ? 8 : 16)))))" :
                     "$(mark(r)): $(frate(r["achieved"])) ($(fpct(r["error_pct"])))")
        m = only(rows("uart"; clock_hz=50e6, baud=b, dir="tx"))
        meas = haskey(m, "measured") ? "$(frate(m["measured"])) ($(fpct(m["measured_error_pct"])), $(round(Int, m["edge_jitter_ns"])) ns)" : "-"
        println(io, "| $b | $(c(50e6, "tx")) | $meas | $(c(50e6, "rx")) | $(c(48e6, "tx")) | $(c(48e6, "rx")) |")
    end
    String(take!(io))
end
function uart_formats_table()
    io = IOBuffer()
    println(io, "| format | baud | TX 50 MHz | RX 50 MHz | TX 48 MHz | RX 48 MHz |\n|---|---:|---|---|---|---|")
    for fm in unique(r["format"] for r in RESULTS["uart_formats"]), b in (9600, 115200)
        c(clk, d) = mark(only(rows("uart_formats"; clock_hz=clk, baud=b, dir=d, format=fm)))
        println(io, "| $fm | $b | $(c(50e6, "tx")) | $(c(50e6, "rx")) | $(c(48e6, "tx")) | $(c(48e6, "rx")) |")
    end
    String(take!(io))
end
function uart_tol_table()
    io = IOBuffer()
    rs = RESULTS["uart_tolerance"]
    println(io, "| peer baud error | ", join([@sprintf("%+.0f %%", r["peer_error_pct"]) for r in rs], " | "), " |")
    println(io, "|---|", repeat("---|", length(rs)))
    println(io, "| 4 frames received | ", join([r["status"] == "pass" ? "yes" : "no" for r in rs], " | "), " |")
    String(take!(io))
end
function spi_table()
    io = IOBuffer()
    println(io, "| clock | SCK requested | mode 0 | mode 1 | mode 2 | mode 3 | SCK measured | throughput, 8-bit / 16-bit words |")
    println(io, "|---|---|---|---|---|---|---|---|")
    for clk in CLOCKS, rt in SPI_RATES
        rs = [r for r in RESULTS["spi"] if r["clock_hz"] == clk && (rt == :max ? r["max"] : (!r["max"] && r["sck_hz"] == rt))]
        cell(m) = join(["$(r["bits"]) $(r["order"]) $(mark(r))" for r in rs if r["mode"] == m], ", ")
        r8 = first(r for r in rs if r["bits"] == 8); r16 = first(r for r in rs if r["bits"] == 16)
        req = rt == :max ? "max $(frate(r8["sck_hz"]))Hz" : "$(frate(rt))Hz"
        println(io, "| $(mhz(clk)) MHz | $req | $(cell(0)) | $(cell(1)) | $(cell(2)) | $(cell(3)) | ",
                "$(frate(r8["measured_sck"]))Hz | $(frate(r8["throughput_bps"]))b/s / $(frate(r16["throughput_bps"]))b/s |")
    end
    String(take!(io))
end
function i2c_table()
    io = IOBuffer()
    println(io, "| clock | SCL requested | speed mode | write | read (rep. START) | NACK | SCL measured: typical / fastest period | tLOW min (spec) | tHIGH min (spec) |")
    println(io, "|---|---|---|---|---|---|---|---|---|")
    for r in RESULTS["i2c"]
        yn(b) = b ? "pass" : "**FAIL**"
        fast = @sprintf("%.1f", r["measured_scl_max"] / 1e3) * " kHz" * (r["fscl_ok"] ? "" : @sprintf(" (+%.1f %% over)",
               100 * (r["measured_scl_max"] / r["mode_hz"] - 1)))
        println(io, "| $(mhz(r["clock_hz"])) MHz | $(frate(r["scl_hz"]))Hz | $(r["mode_name"]) | $(yn(r["write"])) | ",
                "$(yn(r["read"])) | $(yn(r["nack"])) | $(@sprintf("%.1f", r["measured_scl_typ"] / 1e3)) kHz / $fast | ",
                "$(f3(r["tlow_us"])) us (>= $(r["tlow_min_us"]))$(r["tlow_ok"] ? "" : " **short**") | ",
                "$(f3(r["thigh_us"])) us (>= $(r["thigh_min_us"]))$(r["thigh_ok"] ? "" : " **short**") |")
    end
    String(take!(io))
end
function conc_table()
    io = IOBuffer()
    println(io, "| test | clock | what runs at once | checked | result |\n|---|---|---|---|---|")
    for r in RESULTS["concurrency"]
        println(io, "| $(r["name"]) | $(mhz(r["clock_hz"])) MHz | $(r["sms"]) | $(r["checked"]) | $(mark(r)) |")
    end
    String(take!(io))
end
function summary_table()
    io = IOBuffer()
    all_rows = vcat((RESULTS[k] for k in ("uart", "uart_formats", "spi", "i2c", "concurrency"))...)
    n = length(all_rows); p = count(r -> r["status"] == "pass", all_rows)
    u = count(r -> r["status"] == "unsupported", all_rows)
    println(io, "Generated by `jx/test_matrix.jl` on $(RESULTS["date"]) in $(RESULTS["runtime_s"]) s: **$p of $n settings pass**",
            u > 0 ? ", $u are beyond the state machine's rate (the compiler refuses them and says the maximum)" : "",
            ", $(n - p - u) fail (the RX tolerance sweep is not counted: it looks for the limit). ",
            "Raw results: [protocol_matrix.json](protocol_matrix.json).")
    String(take!(io))
end

const TABLES = Dict("summary" => summary_table, "uart" => uart_table, "uart_formats" => uart_formats_table,
                    "uart_tolerance" => uart_tol_table, "spi" => spi_table, "i2c" => i2c_table,
                    "concurrency" => conc_table)
"Rewrite the tables between the <!-- matrix:NAME --> markers of docs/PROTOCOLS.md."
function write_tables(doc)
    isfile(doc) || return false
    txt = read(doc, String)
    for (k, f) in TABLES
        re = Regex("(<!-- matrix:$k -->\\n)(.*?)(<!-- /matrix:$k -->)", "s")
        occursin(re, txt) && (txt = replace(txt, re => SubstitutionString("\\1" * replace(f(), "\\" => "\\\\") * "\\3")))
    end
    write(doc, txt)
    return true
end
ok = write_tables(joinpath(ROOT, "docs", "PROTOCOLS.md"))
println("protocol matrix: $(RESULTS["runtime_s"]) s; docs/protocol_matrix.json", ok ? ", docs/PROTOCOLS.md tables" : "")
FAILED[] && exit(1)
