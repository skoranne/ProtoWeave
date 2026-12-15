# Independent protocol models ("peers") that sit on the pins of the simulated chip. They implement the protocols
# from their specifications, not from the ProtoWeave programs, and record what they see.

function pin_level(sim, p::Integer)
    p < 8 && return (sim.line >> p) & 1 == 1
    p < 16 && return (uo(sim) >> (p - 8)) & 1 == 1
    p < 24 && return (((sim.ui & 0xe0) | (sim.peer_ui & 0x1f)) >> (p - 16)) & 1 == 1
    return (sim.s.pout >> p) & 1 == 1
end
function drive_ui!(sim, p::Integer, v::Bool)            # p = 16..20
    b = UInt8(1) << (p - 16)
    sim.peer_ui = v ? sim.peer_ui | b : sim.peer_ui & ~b
end
function drive_uio!(sim, p::Integer, v::Union{Bool,Nothing}; od=false)   # nothing = release
    b = UInt8(1) << p
    sim.peer_drv &= ~b; sim.peer_hi &= ~b
    v === nothing && return
    if !v
        sim.peer_drv |= b
    elseif !od
        sim.peer_hi |= b
    end
end
drive!(sim, p, v) = p < 8 ? drive_uio!(sim, p, v) : drive_ui!(sim, p, v)

# ----------------------------------------------------------------------------------------- UART receiver (8N1/8E1)
mutable struct UartRx
    pin::Int
    period::Float64          # clock cycles per bit
    parity::Symbol           # :none, :even, :odd
    bytes::Vector{UInt8}
    errors::Vector{String}
    state::Int               # 0 idle, 1 receiving
    t0::Float64
    prev::Bool
    bits::Vector{Bool}
end
UartRx(pin, period; parity=:none) = UartRx(pin, period, parity, UInt8[], String[], 0, 0.0, true, Bool[])
function (u::UartRx)(sim)
    l = pin_level(sim, u.pin)
    if u.state == 0
        if u.prev && !l
            u.state = 1; u.t0 = sim.cyc
        end
    else
        nb = u.parity == :none ? 10 : 11
        # sample each bit at its centre
        t = sim.cyc - u.t0
        k = floor(Int, t / u.period)
        if abs(t - (k + 0.5) * u.period) < 0.5
            push!(u.bits, l)
            bits = u.bits
            if length(bits) == nb
                bits[1] && push!(u.errors, "start bit not low at cycle $(sim.cyc)")
                bits[end] || push!(u.errors, "framing error (stop bit low) at cycle $(sim.cyc)")
                v = 0x00
                for j in 0:7
                    v |= UInt8(bits[2+j]) << j
                end
                if u.parity != :none
                    p = isodd(count_ones(v)) ⊻ bits[10]
                    ok = u.parity == :even ? !p : p
                    ok || push!(u.errors, "parity error on $(string(v, base=16))")
                end
                push!(u.bytes, v)
                empty!(bits)
                u.state = 0
            end
        end
    end
    u.prev = l
end

# ----------------------------------------------------------------------------------------- UART transmitter
mutable struct UartTx
    pin::Int
    period::Float64
    queue::Vector{UInt8}
    t0::Float64
    cur::Int                 # -1 idle
    gap::Int
end
UartTx(pin, period, data; gap=0) = UartTx(pin, period, collect(UInt8, data), 0.0, -1, gap)
function (u::UartTx)(sim)
    if u.cur < 0
        drive!(sim, u.pin, true)
        if !isempty(u.queue)
            u.cur = popfirst!(u.queue); u.t0 = sim.cyc
        end
        return
    end
    k = floor(Int, (sim.cyc - u.t0) / u.period)
    if k == 0
        drive!(sim, u.pin, false)
    elseif k <= 8
        drive!(sim, u.pin, (u.cur >> (k - 1)) & 1 == 1)
    elseif k < 10 + u.gap
        drive!(sim, u.pin, true)
    else
        u.cur = -1
    end
end

# ----------------------------------------------------------------------------------------- SPI target (all modes)
mutable struct SpiTarget
    sck::Int; mosi::Int; miso::Int; cs::Int
    cpol::Bool; cpha::Bool
    reply::Vector{UInt8}     # bytes shifted out on MISO
    got::Vector{UInt8}
    bit::Int; cur::UInt8; out::UInt8; oi::Int
    prev_sck::Bool; prev_cs::Bool
    frames::Int
end
SpiTarget(sck, mosi, miso, cs; mode=0, reply=UInt8[]) =
    SpiTarget(sck, mosi, miso, cs, mode >= 2, isodd(mode), collect(UInt8, reply), UInt8[], 0, 0x00, 0x00, 1,
              mode >= 2, true, 0)
function (t::SpiTarget)(sim)
    sck = pin_level(sim, t.sck); cs = pin_level(sim, t.cs)
    if cs
        t.prev_cs && (t.prev_sck = sck; return)
        t.frames += 1
        t.prev_cs = true; t.prev_sck = sck
        drive!(sim, t.miso, false)
        return
    end
    if t.prev_cs                                    # CS fell: load first byte
        t.bit = 0; t.out = t.oi <= length(t.reply) ? t.reply[t.oi] : 0xff
        t.prev_cs = false
        t.cpha || drive!(sim, t.miso, (t.out >> 7) & 1 == 1)
    end
    lead = sck != t.prev_sck && sck != t.cpol       # leading edge (idle -> active)
    trail = sck != t.prev_sck && sck == t.cpol
    sample = t.cpha ? trail : lead
    shift = t.cpha ? lead : trail
    if shift                                        # CPHA=0: trailing edge, CPHA=1: leading edge
        drive!(sim, t.miso, (t.out >> (7 - t.bit)) & 1 == 1)
    end
    if sample
        t.cur = (t.cur << 1) | UInt8(pin_level(sim, t.mosi))
        t.bit += 1
        if t.bit == 8
            push!(t.got, t.cur); t.bit = 0; t.oi += 1
            t.out = t.oi <= length(t.reply) ? t.reply[t.oi] : 0xff
            # CPHA=0: next byte's MSB goes out on the trailing edge that follows
        end
    end
    t.prev_sck = sck
end

# ----------------------------------------------------------------------------------------- I2C target (EEPROM-like)
# 7-bit address, register pointer write then data write / repeated-start read. Open-drain on SCL / SDA (uio pins).
mutable struct I2cTarget
    scl::Int; sda::Int
    addr::UInt8
    mem::Vector{UInt8}
    ptr::Int
    state::Symbol            # :idle :addr :ack :wdata :rdata :rack
    bit::Int; cur::UInt8
    rw::Bool
    first::Bool
    prev_scl::Bool; prev_sda::Bool
    log::Vector{String}
    stretch::Int             # cycles to hold SCL low after each ACK (clock stretching test)
    hold::Int
    drive_sda::Union{Bool,Nothing}
end
I2cTarget(scl, sda, addr; stretch=0) = I2cTarget(scl, sda, UInt8(addr), zeros(UInt8, 256), 0, :idle, 0, 0x00,
                                                  false, true, true, true, String[], stretch, 0, nothing)
function (t::I2cTarget)(sim)
    if t.hold > 0
        t.hold -= 1
        drive_uio!(sim, t.scl, t.hold > 0 ? false : nothing; od=true)
    end
    scl = pin_level(sim, t.scl); sda = pin_level(sim, t.sda)
    if scl && t.prev_scl && t.prev_sda && !sda                       # START / repeated START
        t.state = :addr; t.bit = 0; t.cur = 0x00; push!(t.log, "S")
        t.drive_sda = nothing
    elseif scl && t.prev_scl && !t.prev_sda && sda                   # STOP
        t.state = :idle; push!(t.log, "P"); t.drive_sda = nothing
    elseif scl && !t.prev_scl                                        # rising SCL: sample
        if t.state in (:addr, :wdata)
            t.cur = (t.cur << 1) | UInt8(sda); t.bit += 1
        elseif t.state == :rack
            t.rw = !sda                                             # ACK (low) -> continue reading
        end
    elseif !scl && t.prev_scl                                        # falling SCL: drive
        if t.state == :addr && t.bit == 8
            if (t.cur >> 1) == t.addr
                t.rw = (t.cur & 1) == 1
                t.drive_sda = false; t.state = :ack_addr
                push!(t.log, "A$(string(t.cur, base=16))")
                t.stretch > 0 && (t.hold = t.stretch; drive_uio!(sim, t.scl, false; od=true))
            else
                t.state = :idle; push!(t.log, "NA$(string(t.cur, base=16))")
            end
        elseif t.state == :ack_addr
            t.bit = 0; t.cur = 0x00
            if t.rw
                t.state = :rdata; t.cur = t.mem[t.ptr+1]
                t.drive_sda = (t.cur >> 7) & 1 == 1 ? nothing : false; t.bit = 1
            else
                t.state = :wdata; t.drive_sda = nothing; t.first = true
            end
        elseif t.state == :wdata && t.bit == 8
            if t.first
                t.ptr = Int(t.cur); t.first = false; push!(t.log, "R$(string(t.cur, base=16))")
            else
                t.mem[t.ptr+1] = t.cur; push!(t.log, "W$(string(t.cur, base=16))"); t.ptr = (t.ptr + 1) & 0xff
            end
            t.drive_sda = false; t.state = :ack_w
        elseif t.state == :ack_w
            t.state = :wdata; t.bit = 0; t.cur = 0x00; t.drive_sda = nothing
        elseif t.state == :rdata
            if t.bit == 8
                t.drive_sda = nothing; t.state = :rack
                push!(t.log, "D$(string(t.mem[t.ptr+1], base=16))"); t.ptr = (t.ptr + 1) & 0xff
            else
                t.drive_sda = (t.cur >> (7 - t.bit)) & 1 == 1 ? nothing : false; t.bit += 1
            end
        elseif t.state == :rack
            if t.rw
                t.state = :rdata; t.cur = t.mem[t.ptr+1]
                t.drive_sda = (t.cur >> 7) & 1 == 1 ? nothing : false; t.bit = 1
            else
                t.state = :idle; t.drive_sda = nothing
            end
        end
    end
    drive_uio!(sim, t.sda, t.drive_sda; od=true)
    t.prev_scl = scl; t.prev_sda = sda
end

# ----------------------------------------------------------------------------------------- USB low-speed host
# The host end of a low-speed root port, written from the USB 1.1 specification (chapter 7 signalling, chapter 8
# packets): SYNC, PID, NRZI, bit stuffing, CRC5 / CRC16, EOP. It drives D+ / D- push-pull only while it transmits;
# otherwise the bus idles at J through the device's pull-up on D- and the host's pull-down on D+ (sim.pull).
# Packets from the device are decoded with a receiver that resynchronises on every edge, and checked for the
# turnaround (bit times from the end of our EOP to the device's first SYNC edge) and for edge timing.
const USB_J, USB_K, USB_SE0 = 0, 1, 2

function usb_crc16(data)                    # CRC16 as sent on the wire (complemented, LSB first)
    crc = 0xffff
    for b in data, k in 0:7
        fb = (crc ⊻ (b >> k)) & 1 == 1
        crc = (crc >> 1) ⊻ (fb ? 0xa001 : 0x0000)
    end
    return Int(~crc & 0xffff)
end
function usb_crc5(v11)                      # CRC5 of the 11-bit token field
    crc = 0x1f
    for k in 0:10
        fb = (crc ⊻ (v11 >> k)) & 1 == 1
        crc = (crc >> 1) ⊻ (fb ? 0x14 : 0x00)
    end
    return Int(~crc & 0x1f)
end
usb_token(pid, addr, endp) = (v = Int(addr) | (Int(endp) << 7); f = v | (usb_crc5(v) << 11);
                              UInt8[pid, f & 0xff, f >> 8])
usb_data(pid, payload) = (c = usb_crc16(payload); vcat(UInt8(pid), UInt8.(payload), UInt8[c & 0xff, c >> 8]))

function usb_symbols(bytes)                 # SYNC + bytes, bit-stuffed and NRZI-coded, + EOP
    bits = vcat(Bool[0, 0, 0, 0, 0, 0, 0, 1], [(b >> k) & 1 == 1 for b in bytes for k in 0:7])
    stuffed = Bool[]; ones = 0
    for b in bits
        push!(stuffed, b)
        ones = b ? ones + 1 : 0
        ones == 6 && (push!(stuffed, false); ones = 0)
    end
    sym = Int[]; lv = USB_J
    for b in stuffed
        b || (lv = lv == USB_J ? USB_K : USB_J)
        push!(sym, lv)
    end
    return vcat(sym, [USB_SE0, USB_SE0, USB_J])
end

function usb_decode(syms)                   # symbols from the first K up to the first SE0 -> (bytes, error)
    lv = USB_J; ones = 0; bits = Bool[]
    for s in syms
        s == USB_SE0 && break
        b = s == lv; lv = s
        if ones == 6
            b && return (UInt8[], "bit-stuff error")
            ones = 0; continue
        end
        push!(bits, b); ones = b ? ones + 1 : 0
    end
    length(bits) >= 8 && bits[1:8] == Bool[0, 0, 0, 0, 0, 0, 0, 1] || return (UInt8[], "bad SYNC")
    d = bits[9:end]
    length(d) % 8 == 0 || return (UInt8[], "$(length(d)) bits")
    return ([UInt8(sum(UInt(d[8i+j+1]) << j for j in 0:7)) for i in 0:length(d)÷8-1], "")
end

mutable struct UsbHost
    dp::Int; dm::Int
    period::Float64                         # our bit time in clocks (TS * 8 nominal)
    queue::Vector{Tuple{Int,Vector{UInt8}}} # (idle bit times before it, packet)
    sym::Vector{Int}; t0::Int; busy::Bool
    eop_end::Int                            # cycle of our last SE0 -> J
    free_at::Int                            # cycle the bus became idle (either side)
    rx::Vector{Any}                         # device packets: (bytes, err, turnaround, jitter, cycle)
    rbusy::Bool; ref::Int; nextk::Int; rsyms::Vector{Int}; prev::Int; jitter::Float64; start::Int
end
UsbHost(dp, dm, period) = UsbHost(dp, dm, period, Tuple{Int,Vector{UInt8}}[], Int[], 0, false, -10^9, 0,
                                   Any[], false, 0, 0, Int[], USB_J, 0.0, 0)
usb_send!(h::UsbHost, bytes; gap=4) = push!(h.queue, (gap, collect(UInt8, bytes)))

function usb_line(sim, h)
    p, m = pin_level(sim, h.dp), pin_level(sim, h.dm)
    return p && !m ? USB_K : !p && m ? USB_J : !p && !m ? USB_SE0 : 3
end
function usb_drive!(sim, h, s)
    if s === nothing
        drive_uio!(sim, h.dp, nothing); drive_uio!(sim, h.dm, nothing)
    else
        drive_uio!(sim, h.dp, s == USB_K); drive_uio!(sim, h.dm, s == USB_J)
    end
end

function (h::UsbHost)(sim)
    c = sim.cyc
    if h.busy
        k = floor(Int, (c - h.t0) / h.period)
        if k < length(h.sym)
            usb_drive!(sim, h, h.sym[k+1])
        else
            usb_drive!(sim, h, nothing); h.busy = false; h.free_at = c
            h.eop_end = h.t0 + round(Int, (length(h.sym) - 1) * h.period)
        end
        return
    end
    lv = usb_line(sim, h)
    if !h.rbusy
        if lv == USB_K                                       # the device's first SYNC edge
            h.rbusy = true; h.ref = c; h.nextk = 0; h.rsyms = Int[]; h.prev = lv; h.jitter = 0.0; h.start = c
        elseif !isempty(h.queue) && c - h.free_at >= h.queue[1][1] * h.period
            gap, bytes = popfirst!(h.queue)
            h.sym = usb_symbols(bytes); h.t0 = c; h.busy = true
            usb_drive!(sim, h, h.sym[1])
        end
        return
    end
    if lv != h.prev                                          # edge: timing check and resynchronisation
        e = (c - h.start) / h.period
        h.jitter = max(h.jitter, abs(e - round(e)) * h.period)
        h.ref = c; h.nextk = 0; h.prev = lv
    end
    if c == h.ref + round(Int, h.period / 2 + h.nextk * h.period)    # bit centre
        push!(h.rsyms, lv); h.nextk += 1
        if length(h.rsyms) >= 2 && h.rsyms[end-1] == USB_SE0 && lv == USB_J
            bytes, err = usb_decode(h.rsyms)
            push!(h.rx, (bytes=bytes, err=err, turnaround=(h.start - h.eop_end) / h.period, jitter=h.jitter, cycle=c))
            h.rbusy = false; h.free_at = c
        end
    end
end

# Host-side decoder of the usb_ls_dev RX FIFO stream (tagged words, see programs/usb_ls_dev.pws) -> packets
function usb_rx_packets(words)
    pkts = Any[]; cur = UInt32[]
    for w in words
        if w & 1 == 0
            push!(cur, w); continue
        end
        nbits = 8 + 4095 - Int((w >> 4) & 0xfff)
        full = cur[1:end-1]; rem = isempty(cur) ? UInt32(0) : cur[end]
        r = nbits - 15 * length(full)
        bits = Bool[]
        for x in full, k in 1:15
            push!(bits, (x >> k) & 1 == 1)
        end
        for k in 16-r:15
            0 <= r <= 14 && push!(bits, (rem >> k) & 1 == 1)
        end
        ok = (w & 4 == 0) && 0 <= r <= 14 && nbits % 8 == 0
        bytes = ok ? [UInt8(sum(UInt(bits[8i+j+1]) << j for j in 0:7)) for i in 0:nbits÷8-1] : UInt8[]
        push!(pkts, (bytes=bytes, crcok=w & 2 != 0, err=!ok))
        cur = UInt32[]
    end
    return pkts
end

# ------------------------------------------------------------- 10BASE-T link pulses and auto-negotiation (802.3)
# Clause 14 normal link pulses (NLP) and clause 28 fast link pulse (FLP) bursts, written from IEEE 802.3:
#   NLP / burst interval 16 +- 8 ms; a burst is 17 clock pulses 125 +- 14 us apart, with a data pulse 62.5 +- 7 us
#   after a clock pulse for each 1 bit of the 16-bit link code word (D0 first); burst length 2 +- 0.1 ms.
# Times in clocks; `us` = clocks per microsecond.

# Group pulse start times into bursts and decode them. Returns (start, word, error) per burst; word -1 = an NLP.
function flp_decode(starts::Vector{Int}, us::Float64)
    bursts = Vector{Vector{Int}}()
    for t in starts
        (isempty(bursts) || t - bursts[end][end] > 1000us) ? push!(bursts, [t]) : push!(bursts[end], t)
    end
    out = Tuple{Int,Int,String}[]
    for b in bursts
        length(b) == 1 && (push!(out, (b[1], -1, "")); continue)
        clk, word, nbit, err, k = b[1], 0, 0, "", 2
        while k <= length(b) && err == ""
            d = (b[k] - clk) / us
            if 55.5 <= d <= 69.5 && k < length(b)          # data pulse: a 1, then the clock
                d2 = (b[k+1] - clk) / us
                111 <= d2 <= 139 || (err = "clock after data at $(round(d2, digits=2)) us"; break)
                word |= 1 << nbit; clk = b[k+1]; k += 2
            elseif 111 <= d <= 139                         # clock only: a 0
                clk = b[k]; k += 1
            else
                err = "pulse at $(round(d, digits=2)) us after a clock"
            end
            nbit += 1
        end
        err == "" && nbit != 16 && (err = "$nbit bits")
        push!(out, (b[1], err == "" ? word : -2, err))
    end
    return out
end

# Watches TD+ / TD- (uo pins) and records each pulse: (start, width in clocks, TD- high during it)
mutable struct FlpMonitor
    tdp::Int; tdn::Int
    prev::Bool; rise::Int
    pulses::Vector{Tuple{Int,Int,Bool}}
    tdn_hi::Bool
end
FlpMonitor(tdp, tdn) = FlpMonitor(tdp, tdn, false, 0, Tuple{Int,Int,Bool}[], false)
function (m::FlpMonitor)(sim)
    v = pin_level(sim, m.tdp)
    m.tdn_hi |= pin_level(sim, m.tdn)
    v && !m.prev && (m.rise = sim.cyc; m.tdn_hi = pin_level(sim, m.tdn))
    !v && m.prev && push!(m.pulses, (m.rise, sim.cyc - m.rise, m.tdn_hi))
    m.prev = v
end

# A link partner that sends link pulses on a ui pin (the comparator output: high during a positive pulse).
# words: what to send, one burst per word, the last one repeating (-1 = NLPs). Timing is adjustable to test the
# tolerance windows. If `neg` is set it also runs the clause 28 arbitration against the DUT's bursts, seen by
# `mon`; `first` is the cycle of the first burst. After 3 consecutive identical DUT words it sets Ack (bit 14) in its own word; it is complete once it has
# sent 6 more bursts with Ack and seen 3 DUT words with Ack.
mutable struct FlpPartner
    pin::Int
    us::Float64
    words::Vector{Int}
    t_clk::Float64; t_data::Float64; interval::Float64; width::Int   # us, us, us, clocks
    next::Int
    pulses::Vector{Int}; k::Int; hi_until::Int
    sent::Vector{Int}
    neg::Bool; mon::Union{Nothing,FlpMonitor}
    seen::Vector{Int}; acked::Int; complete::Bool
end
FlpPartner(pin, us, words; t_clk=125.0, t_data=62.5, interval=16000.0, width=5, first=100, neg=false, mon=nothing) =
    FlpPartner(pin, us, collect(Int, words), t_clk, t_data, interval, width, first, Int[], 1, -1, Int[], neg, mon,
               Int[], 0, false)

function flp_burst_times(w::Integer, t0::Int, us, t_clk, t_data)
    w < 0 && return [t0]
    ts = [t0]
    for k in 0:15
        (w >> k) & 1 == 1 && push!(ts, t0 + round(Int, (k * t_clk + t_data) * us))
        push!(ts, t0 + round(Int, (k + 1) * t_clk * us))
    end
    return ts
end

function (p::FlpPartner)(sim)
    c = sim.cyc
    if c >= p.next
        w = p.words[min(length(p.sent) + 1, length(p.words))]
        if p.neg && p.mon !== nothing                       # arbitration on what the DUT sent so far
            dut = [b[2] for b in flp_decode([q[1] for q in p.mon.pulses], p.us) if b[2] >= 0]
            n = length(dut)
            match3 = n >= 3 && dut[n] & ~0x4000 == dut[n-1] & ~0x4000 == dut[n-2] & ~0x4000
            (match3 || p.acked > 0) && (w |= 0x4000; p.acked += 1)
            p.complete = p.acked > 6 && count(x -> x & 0x4000 != 0, dut) >= 3
            push!(p.seen, n)
        end
        push!(p.sent, w)
        p.pulses = flp_burst_times(w, c, p.us, p.t_clk, p.t_data); p.k = 1
        p.next = c + round(Int, p.interval * p.us)
    end
    if p.k <= length(p.pulses) && c >= p.pulses[p.k]
        p.hi_until = c + p.width; p.k += 1
    end
    drive_ui!(sim, p.pin, c < p.hi_until)
end

# ------------------------------------------------------------------------------ 10BASE-T Manchester (802.3 clause 14)
# Frames: 7 x 0x55 preamble, 0xD5 SFD, then the MAC frame with its FCS (CRC-32, IEEE 802.3, appended LSB first).
# Bits go LSB first; Manchester: the second half of each 100 ns bit is the bit (a 1 is low -> high at mid-bit).
# After the last bit the transmitter holds the line high for at least 250 ns (TP_IDL start), then goes idle.
function eth_crc32(data)
    c = 0xffffffff
    for b in data, k in 0:7
        c = ((c ⊻ (UInt32(b) >> k)) & 1) != 0 ? (c >> 1) ⊻ 0xedb88320 : c >> 1
    end
    return ~c
end
eth_fcs(frame) = vcat(collect(UInt8, frame), reinterpret(UInt8, [htol(eth_crc32(frame))]))
const ETH_PREAMBLE = UInt8[0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0xd5]

# The far end's transmitter, seen through the receive comparator (high = positive differential). Times in ns;
# `tclk` is the simulator clock period. Bit period 100 ns * (1 + ppm 1e-6), each transition moved by up to
# +-jitter ns, a random phase against our clock. It also sets the falling-edge sample of the pin (sim.emask).
mutable struct EthTx
    pin::Int
    tclk::Float64
    ppm::Float64; jitter::Float64
    edges::Vector{Tuple{Float64,Bool}}   # (time, level from then on), sorted
    k::Int
    lvl::Bool
    rng::Any
    t_end::Float64
end
EthTx(pin, tclk; ppm=0.0, jitter=0.0, rng=MersenneTwister(7)) =
    EthTx(pin, tclk, ppm, jitter, Tuple{Float64,Bool}[], 1, false, rng, 0.0)

# Queue `bytes` (preamble, SFD, frame and FCS) to start at `t0` ns.
function eth_send!(e::EthTx, t0::Float64, bytes)
    T = 100.0 * (1 + e.ppm * 1e-6)
    lvl = false; t = t0
    jit() = e.jitter == 0 ? 0.0 : (2rand(e.rng) - 1) * e.jitter
    for (i, b) in enumerate(Iterators.flatten(((x >> k) & 1 == 1 for k in 0:7) for x in bytes))
        tb = t0 + (i - 1) * T
        if lvl != !b
            push!(e.edges, (tb + jit(), !b)); lvl = !b                     # boundary transition
        end
        push!(e.edges, (tb + T / 2 + jit(), b)); lvl = b                 # mid-bit transition
        t = tb + T
    end
    lvl || push!(e.edges, (t, true))                                     # TP_IDL: high for 300 ns, then idle
    push!(e.edges, (t + 300.0, false))
    e.t_end = t + 300.0
    sort!(e.edges, by=first)
end

function eth_level(e::EthTx, t::Float64)
    while e.k <= length(e.edges) && e.edges[e.k][1] <= t
        e.lvl = e.edges[e.k][2]; e.k += 1
    end
    return e.lvl
end
function (e::EthTx)(sim)
    t = sim.cyc * e.tclk
    early = eth_level(e, t - e.tclk / 2)            # the falling edge before this rising edge
    late = eth_level(e, t)
    drive_ui!(sim, e.pin, late)
    m = UInt16(1) << (8 + e.pin - 16)
    sim.emask |= m
    sim.eval = early ? sim.eval | m : sim.eval & ~m
end

# Watches the transmit pair (TD+ / TD- on uo pins) on every clock and decodes frames: the receiver of the far end,
# with the 802.3 checks that the waveform allows on a clock grid: TD- = !TD+ during the frame, every half-bit
# exactly `hb` clocks, a valid Manchester code, and at least 250 ns of TD+ high after the last bit.
mutable struct EthRx
    p::Int; n::Int
    hb::Int                                  # clocks per half-bit
    tclk::Float64
    trace::Vector{Tuple{Bool,Bool}}
    rec::Bool
    idle::Int
    frames::Vector{Any}                      # (bytes, errors)
end
EthRx(p, n, hb, tclk) = EthRx(p, n, hb, tclk, Tuple{Bool,Bool}[], false, 0, Any[])
function (r::EthRx)(sim)
    P = pin_level(sim, r.p); N = pin_level(sim, r.n)
    if !r.rec
        (P || N) && (r.rec = true; r.trace = [(P, N)]; r.idle = 0)
        return
    end
    push!(r.trace, (P, N))
    r.idle = (!P && !N) ? r.idle + 1 : 0
    r.idle > 2 && (r.rec = false; push!(r.frames, eth_decode(r)))        # TD+ = TD- = 0 only when idle
end
function eth_decode(r::EthRx)
    tr = r.trace; hb = r.hb; err = String[]; bits = Bool[]
    k = 1
    while k + 2hb - 1 <= length(tr)
        h1 = tr[k:k+hb-1]; h2 = tr[k+hb:k+2hb-1]
        all(x -> x == h1[1], h1) && all(x -> x == h2[1], h2) || break
        (h1[1][1] == !h1[1][2] && h2[1][1] == !h2[1][2] && h1[1][1] != h2[1][1]) || break
        push!(bits, h2[1][1]); k += 2hb
    end
    tail = tr[k:end]
    hi = findfirst(x -> x != (true, false), tail)
    hi = hi === nothing ? length(tail) : hi - 1
    hi * r.tclk >= 250 || push!(err, "TP_IDL high for $(hi * r.tclk) ns")
    all(x -> x == (false, false), tail[hi+1:end]) || push!(err, "glitch after TP_IDL")
    length(bits) % 8 == 0 || push!(err, "$(length(bits)) bits")
    bytes = UInt8[sum(UInt8(bits[8i+j+1]) << j for j in 0:7) for i in 0:length(bits)÷8-1]
    return (bytes, err)
end
