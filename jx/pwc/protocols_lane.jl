# Protocols on the fast serial lane (docs/ARCHITECTURE.md, "Fast serial lane"): a generic lane channel and the
# 10BASE-T Ethernet and USB full-speed presets. Frame buffers are SRAM quarters of stopped state machines.

const LINE_CODES = Dict("nrz" => 0, "nrzi" => 1, "manchester" => 2)

"""Register values of the lane from channel parameters (see the `lane` protocol doc)."""
function lane_config(c::Ctx; defaults=Dict{String,Any}())
    P(k, d) = get(c.ch.params, k, get(defaults, k, d))
    code = lowercase(string(P("code", "nrz")))
    haskey(LINE_CODES, code) || error("lane code must be nrz, nrzi or manchester")
    rate = Float64(P("bit_rate", 0)); rate > 0 || error("channel '$(c.ch.name)': bit_rate missing")
    u = c.clock_hz / (code == "manchester" ? 2rate : rate)
    (abs(u - round(u)) < 1e-6 && 1 <= round(u) <= 256) ||
        error("channel '$(c.ch.name)': bit rate $rate needs $(round(u, digits=3)) clocks per unit; must be an integer 1..256 " *
              "(choose clock_hz a multiple of $(code == "manchester" ? 2rate : rate))")
    u = Int(round(u))
    crc = P("crc", Dict{String,Any}())
    C(k, d) = get(crc, k, d)
    # 8-bit field. Manchester accepts an edge from 3/4 of a bit (3u half-clocks) on; 255 still falls between the two
    # edges up to u = 127. NRZ samples u half-clocks after an edge: 255 is as good as 256.
    code == "manchester" && u > 127 && !haskey(c.ch.params, "rx_timing") &&
        error("channel '$(c.ch.name)': Manchester reception works up to 127 clocks per half-bit, not $u (give rx_timing for transmit only)")
    timing = Int(P("rx_timing", min(255, code == "manchester" ? 3u : u)))
    1 <= timing <= 255 || error("channel '$(c.ch.name)': rx_timing 1..255")
    mode = UInt32(LINE_CODES[code]) | UInt32(P("invert", false) == true) << 2 | UInt32(P("stuffing", false) == true) << 3 |
           UInt32(C("tx_append", !isempty(crc)) == true) << 4 | UInt32(C("bytes", 4) & 7) << 5 |
           UInt32(C("tx_skip_bytes", 0)) << 8 | UInt32(C("rx_skip_bytes", 0)) << 12 | UInt32(u - 1) << 16 |
           UInt32(timing) << 24
    txp = pin(c, "tx_p"; out=true)
    txn = haskey(c.ch.pins, "tx_n") ? pin(c, "tx_n"; out=true) : 0
    rxp = pin(c, "rx_p")
    rxn = haskey(c.ch.pins, "rx_n") ? pin(c, "rx_n") : 0
    pins = UInt32(txp) | UInt32(txn) << 5 | UInt32(haskey(c.ch.pins, "tx_n")) << 10 |
           UInt32(P("drive_oe", false) == true) << 11 | UInt32(rxp) << 16 | UInt32(rxn) << 24 |
           UInt32(P("eop_se0", false) == true) << 29
    e = P("tx_end", [0, 0, 0, 0])                    # [state 1, units, state 2, units]
    eop = UInt32(e[1]) | UInt32(e[2]) << 2 | UInt32(e[3]) << 8 | UInt32(e[4]) << 10 | UInt32(P("rx_idle_clocks", 4u)) << 16
    sync = UInt32(P("sync", 0)); smask = UInt32(P("sync_mask", 0xffffffff))
    regs = Dict{String,UInt32}("mode" => mode, "pins" => pins, "sync" => sync, "smask" => smask, "eop" => eop)
    if !isempty(crc)
        regs["crcpoly"] = UInt32(C("poly", 0xEDB88320)); regs["crcinit"] = UInt32(C("init", 0xFFFFFFFF))
        regs["crcchk"] = UInt32(C("check", 0xDEBB20E3))
    end
    return regs, u, code, rate
end

function lane_buffers(c::Ctx)
    tb = Int(param(c, "tx_buffer", 2)); rb = Int(param(c, "rx_buffer", 3))
    q = unique([tb, rb])
    return tb, rb, q
end
rxq_program(c, rb) = template("eth10_rxq.pws"; defines=Dict("BUF" => "0x$(string(rb * 256, base=16))"),
                              name=c.ch.name * "_rxq")

@protocol "lane" """Generic fast-lane channel at the full clock rate. params: code (nrz/nrzi/manchester), bit_rate,
invert, stuffing, crc {poly, init, check, bytes, tx_append, tx_skip_bytes, rx_skip_bytes} (reflected CRC), sync,
sync_mask (the newest bit is bit 31), rx_timing (half-clocks), tx_end [state1, units1, state2, units2],
rx_idle_clocks, eop_se0, drive_oe, tx_buffer=2 / rx_buffer=3 (SM quarters, those SMs stay stopped), rx_queue=false
(an SM re-arms the receiver per frame and reports length + status). pins: tx_p, tx_n (optional, = !tx_p), rx_p,
rx_n (optional, second receive pin).""" function (c::Ctx)
    regs, u, code, rate = lane_config(c)
    tb, rb, q = lane_buffers(c)
    g = Gen(lane=regs, reserve_quarters=q, rates=[("bit_rate", rate, rate, 0.0)],
            fifo=Dict("buffers" => "TX frames at word 0x$(string(tb * 256, base=16)), RX at 0x$(string(rb * 256, base=16)) (LTX / LRX)"))
    param(c, "rx_queue", false) == true && push!(g.programs, ("rxq", rxq_program(c, rb), nothing))
    push!(g.notes, "$(code), $(u) clocks per $(code == "manchester" ? "half bit" : "bit")")
    g
end

@protocol "eth10" """10BASE-T Ethernet: frames on the lane (Manchester, FCS generated and checked), link pulses on an SM
(programs/eth10_flp_tx.pws: NLPs, or FLP auto-negotiation words from its TX FIFO), optional FLP receiver
(autoneg=true, programs/eth10_flp_rx.pws) and receive queue (rx_queue=true, programs/eth10_rxq.pws).
Needs clock_hz = 40 MHz. pins: td_p, td_n (= td_p + 1), rd. Host side: tools/pweth10.py.""" function (c::Ctx)
    c.clock_hz == 40e6 || error("eth10 needs clock_hz = 40 MHz (Manchester half-bit = 2 clocks)")
    tdp = pin(c, "td_p"; out=true); tdn = pin(c, "td_n"; out=true); rd = pin(c, "rd")
    tdn == tdp + 1 || error("eth10: td_n must be the pin after td_p")
    ch = Channel(c.ch.name, "lane", c.ch.sm, Dict("tx_p" => tdp, "tx_n" => tdn, "rx_p" => rd),
                 merge(Dict{String,Any}("code" => "manchester", "bit_rate" => 10e6, "rx_timing" => 6,
                                        "crc" => Dict("bytes" => 4, "tx_skip_bytes" => 8, "tx_append" => true),
                                        "sync" => 0xD5550000, "sync_mask" => 0xFFFF0000, "tx_end" => [1, 6, 0, 0],
                                        "rx_idle_clocks" => 7), c.ch.params))
    lc = Ctx(c.clock_hz, ch)
    regs, = lane_config(lc)
    tb, rb, q = lane_buffers(lc)
    progs = Any[("link", template("eth10_flp_tx.pws"; defines=Dict("TP" => tdp, "MHZ" => 40), name=c.ch.name * "_link"), nothing)]
    param(c, "autoneg", false) == true &&
        push!(progs, ("flp_rx", template("eth10_flp_rx.pws"; defines=Dict("RD" => rd, "MHZ" => 40), name=c.ch.name * "_flprx"), nothing))
    param(c, "rx_queue", true) == true && push!(progs, ("rxq", rxq_program(lc, rb), nothing))
    Gen(programs=progs, lane=regs, reserve_quarters=q, rates=[("bit rate", 10e6, 10e6, 0.0)],
        fifo=Dict("link" => "TX: link code word (0 = NLPs)", "rxq" => "RX: frame bits, lane status; TX: any word re-arms",
                  "buffers" => "TX frames at 0x$(string(tb * 256, base=16)), RX at 0x$(string(rb * 256, base=16))"))
end

@protocol "usb_fs" """USB full-speed framing on the lane (12 Mb/s NRZI, bit stuffing, CRC16 over the data after the PID,
SE0 end of packet). Needs clock_hz a multiple of 12 MHz (48 MHz: 4 clocks per bit). pins: dp, dm (transmit),
rx_dp, rx_dm (receive; the same pads through a transceiver, or the line pins).""" function (c::Ctx)
    pins = Dict("tx_p" => pin(c, "dp"; out=true), "tx_n" => pin(c, "dm"; out=true), "rx_p" => pin(c, "rx_dp"),
                "rx_n" => pin(c, "rx_dm"))
    ch = Channel(c.ch.name, "lane", c.ch.sm, pins,
                 merge(Dict{String,Any}("code" => "nrzi", "bit_rate" => 12e6, "stuffing" => true,
                                        "crc" => Dict("poly" => 0xa001, "init" => 0xffff, "check" => 0xb001, "bytes" => 2,
                                                      "tx_skip_bytes" => 2, "rx_skip_bytes" => 1, "tx_append" => true),
                                        "sync" => 0x80000000, "sync_mask" => 0xff000000, "tx_end" => [0, 2, 1, 1],
                                        "eop_se0" => true), c.ch.params))
    lc = Ctx(c.clock_hz, ch)
    regs, u = lane_config(lc)
    haskey(c.ch.params, "rx_idle_clocks") || (regs["eop"] = (regs["eop"] & 0xffff) | UInt32(16u) << 16)
    tb, rb, q = lane_buffers(lc)
    Gen(lane=regs, reserve_quarters=q, rates=[("bit rate", 12e6, 12e6, 0.0)],
        fifo=Dict("buffers" => "TX packets (SYNC, PID, data) at 0x$(string(tb * 256, base=16)), RX at 0x$(string(rb * 256, base=16))"))
end
