# Peer models for LIN, DMX512 and 1-Wire (jx/test_serial2.jl). Like peers.jl and peers_generic.jl they implement the
# protocols from their specifications (LIN 2.2A, ANSI E1.11, Maxim AN126 / the DS18B20 data sheet), not from the
# ProtoWeave programs, and they have their own parity / checksum / CRC code. Times are in clock cycles.
# MIDI uses GUartTx / GUartRx from peers_generic.jl (MIDI is 8N1 at 31250 baud on the wire).

# --------------------------------------------------------------------------------------------- wired AND
# drive_uio! keeps one pull-down bit per pin for all peers, so two devices on one open-drain line must not release
# each other's pull: od_pull! keeps the set of peers pulling each pin low.
const OD_PULLERS = WeakKeyDict{Any,Dict{Int,Set{UInt}}}()
function od_pull!(sim, pin, who, low::Bool)
    d = get!(() -> Dict{Int,Set{UInt}}(), OD_PULLERS, sim)
    s = get!(() -> Set{UInt}(), d, pin)
    low ? push!(s, objectid(who)) : delete!(s, objectid(who))
    drive_uio!(sim, pin, isempty(s) ? nothing : false; od=true)
end

# --------------------------------------------------------------------------------------------- a line driver
"""Drives a line low during scheduled intervals [a, b) (absolute cycles). `od`: a uio pin pulled low (open drain);
otherwise a ui pin driven push-pull (high outside the intervals)."""
mutable struct LowSched
    lows::Vector{Tuple{Float64,Float64}}
    tend::Float64                                   # end of the last scheduled item
end
LowSched() = LowSched(Tuple{Float64,Float64}[], 0.0)
low_now(s::LowSched, t) = (filter!(iv -> iv[2] > t, s.lows); any(iv -> iv[1] <= t < iv[2], s.lows))
"Schedule an async character (start bit, data LSB first, `stop` stop bits) of `n` bits at period P from time t."
function sched_char!(s::LowSched, t, P, byte; n=8, stop=1)
    lv = vcat(0, [(byte >> k) & 1 for k in 0:n-1], ones(Int, stop))
    for (k, b) in enumerate(lv)
        b == 0 && push!(s.lows, (t + (k - 1) * P, t + k * P))
    end
    s.tend = max(s.tend, t + length(lv) * P)
    return s.tend
end
sched_low!(s::LowSched, t, d) = (push!(s.lows, (t, t + d)); s.tend = max(s.tend, t + d); s.tend)

# ------------------------------------------------------------------------------------------------- LIN node
# LIN 2.2A: PID bits 6/7 are P0 = ID0 ^ ID1 ^ ID2 ^ ID4, P1 = ~(ID1 ^ ID3 ^ ID4 ^ ID5).
function lin_peer_pid(id)
    b(k) = (id >> k) & 1
    return id | ((b(0) ⊻ b(1) ⊻ b(2) ⊻ b(4)) << 6) | ((1 - (b(1) ⊻ b(3) ⊻ b(4) ⊻ b(5))) << 7)
end
# checksum: "sum with carry" (8-bit add, a carry out is added to the LSB), inverted.
function lin_peer_checksum(bytes)
    s = 0
    for x in bytes
        s += x
        if s > 0xff
            s = (s & 0xff) + 1
        end
    end
    return 0xff - s
end

"""A LIN node on the bus: receives every frame (break = dominant >= 11 bit times, then UART 8N1 bytes sampled at
the bit centres), answers the IDs in `table` (id => (data, enhanced)) after a valid PID, and can send headers,
frames and arbitrary dominant pulses. `bus`: an open-drain uio pin shared with the chip; or `txpin` (chip TXD,
read) and `rxpin` (chip RXD, a ui pin the node drives with the wired-AND of both)."""
mutable struct LinNode
    bus::Int; txpin::Int; rxpin::Int; P::Float64
    drv::LowSched
    state::Symbol; t0::Float64; bits::Vector{Int}; last::Bool; brk_end::Float64
    frames::Vector{Any}                 # (break_bits, delimiter_bits, bytes, ferr count, [break start, byte starts])
    table::Dict{Int,Any}; space::Float64
    answered::Vector{Int}
    now::Float64
end
LinNode(P; bus=-1, txpin=-1, rxpin=-1, space=1.0) =
    LinNode(bus, txpin, rxpin, P, LowSched(), :idle, 0.0, Int[], true, -1.0, Any[], Dict{Int,Any}(), space, Int[], 0.0)
function (n::LinNode)(sim)
    t = Float64(sim.cyc); n.now = t
    mine = low_now(n.drv, t)
    if n.bus >= 0
        od_pull!(sim, n.bus, n, mine)
        v = pin_level(sim, n.bus)
    else
        v = pin_level(sim, n.txpin) && !mine
        drive_ui!(sim, n.rxpin, v)
    end
    if n.state == :idle
        if n.last && !v
            n.state = :byte; n.t0 = t; empty!(n.bits)
            if n.brk_end >= 0 && !isempty(n.frames)
                f = n.frames[end]; n.frames[end] = (f[1], (t - n.brk_end) / n.P, f[3], f[4], f[5]); n.brk_end = -1.0
            end
            isempty(n.frames) || push!(n.frames[end][5], t)
        end
    elseif n.state == :byte
        k = length(n.bits)
        if t >= n.t0 + (k + 0.5) * n.P
            push!(n.bits, Int(v))
            if length(n.bits) == 10
                d = foldr((b, a) -> 2a + b, n.bits[2:9])
                if n.bits[10] == 1
                    lin_got!(n, d, t); n.state = :idle
                elseif d == 0
                    n.state = :low                      # dominant through the stop bit: a break?
                else
                    isempty(n.frames) || (n.frames[end][4][] += 1); n.state = :waithigh
                end
            end
        end
    elseif n.state == :low
        if v
            bits = (t - n.t0) / n.P
            if bits >= 11
                isempty(n.frames) || filter!(!=(n.t0), n.frames[end][5])    # that edge was this break's
                push!(n.frames, (bits, -1.0, Int[], Ref(0), [n.t0])); n.brk_end = t
            else
                isempty(n.frames) || (n.frames[end][4][] += 1)
            end
            n.state = :idle
        end
    elseif n.state == :waithigh
        v && (n.state = :idle)
    end
    n.last = v
end
function lin_got!(n::LinNode, d, t)
    isempty(n.frames) && return
    b = n.frames[end][3]; push!(b, d)
    if length(b) == 2 && b[1] == 0x55                      # the PID
        id = d & 0x3f
        if lin_peer_pid(id) == d && haskey(n.table, id)
            e = n.table[id]; data, enh = e[1], e[2]
            ck = lin_peer_checksum(enh && id < 60 ? vcat(d, data) : data) ⊻ (length(e) > 2 && e[3] ? 0x01 : 0x00)
            tt = t + n.space * n.P
            for x in vcat(data, ck)
                tt = sched_char!(n.drv, tt, n.P, x)
            end
            push!(n.answered, id)
        end
    end
end
"Commander: send break (`brk` bits) + delimiter + sync + PID (`pid` raw byte, so a bad parity can be sent) + bytes."
function lin_send!(n::LinNode, pid, bytes=Int[]; brk=13, delim=1, at=max(n.now, n.drv.tend) + 2n.P)
    t = sched_low!(n.drv, at, brk * n.P) + delim * n.P
    for x in vcat(0x55, pid, bytes)
        t = sched_char!(n.drv, t, n.P, x)
    end
    return t
end
lin_pulse!(n::LinNode, bits; at=max(n.now, n.drv.tend) + 2n.P) = sched_low!(n.drv, at, bits * n.P)

# ------------------------------------------------------------------------------------------------ DMX512
"""Decode a DMX512 line from a PinMonitor log of one pin (cycle, level): breaks are lows >= 88 us; per packet the break
and MAB length, the bytes (8N2 sampled at the nominal 4 us bit centres, both stop bits checked), and the largest
deviation of any edge inside a character from the nominal 4 us grid of its start edge."""
function dmx_analyze(log, clk; bit_us=4.0)
    P = bit_us * 1e-6 * clk; us = clk / 1e6
    edges = [(Float64(c), v == 1) for (c, v) in log]
    level_at(t) = (l = true; for (c, v) in edges; c > t && break; l = v; end; l)
    pk = Any[]
    k = 1
    while k < length(edges)
        c, v = edges[k]
        if !v && k < length(edges) && (edges[k+1][1] - c) >= 88us        # a break
            brk = (edges[k+1][1] - c) / us
            mab_start = edges[k+1][1]
            k += 2
            k <= length(edges) || break
            mab = (edges[k][1] - mab_start) / us
            bytes = Int[]; dev = 0.0; stoperr = 0; gaps = Float64[]
            lastend = mab_start
            while k <= length(edges) && !edges[k][2]
                s = edges[k][1]
                push!(gaps, (s - lastend) / us)
                bits = [level_at(s + (j + 0.5) * P) for j in 0:10]
                bits[1] && break
                push!(bytes, foldr((b, a) -> 2a + b, Int.(bits[2:9])))
                (bits[10] && bits[11]) || (stoperr += 1)
                j = k + 1
                while j <= length(edges) && edges[j][1] < s + 9.5P        # edges inside the character
                    x = edges[j][1] - s
                    dev = max(dev, abs(x - round(x / P) * P))
                    j += 1
                end
                lastend = s + 11P
                k = j
                while k <= length(edges) && edges[k][2]; k += 1; end      # to the next falling edge
                if k <= length(edges) && k + 1 <= length(edges) && edges[k+1][1] - edges[k][1] >= 88us
                    break
                end
            end
            push!(pk, (break_us=brk, mab_us=mab, bytes=bytes, maxdev_ns=dev / us * 1000, stop_errors=stoperr,
                       gaps_us=gaps))
        else
            k += 1
        end
    end
    return pk
end

"""DMX512 source driving a chip input: packets with a given break, MAB, inter-slot mark time and bit-rate error."""
mutable struct DmxSource
    pin::Int; drv::LowSched; now::Float64
end
DmxSource(pin) = DmxSource(pin, LowSched(), 0.0)
(d::DmxSource)(sim) = (d.now = sim.cyc; drive!(sim, d.pin, !low_now(d.drv, Float64(sim.cyc))))
function dmx_send!(d::DmxSource, clk, start_code, slots; break_us=176.0, mab_us=12.0, gap_us=0.0, ppm=0.0, idle_us=20.0)
    us = clk / 1e6; P = 4us * (1 + ppm * 1e-6)
    t = max(d.now, d.drv.tend) + idle_us * us
    t = sched_low!(d.drv, t, break_us * us) + mab_us * us
    for x in vcat(start_code, slots)
        t = sched_char!(d.drv, t, P, x; stop=2) + gap_us * us
    end
    return t
end

# ------------------------------------------------------------------------------------------------- 1-Wire
# Dallas / Maxim CRC-8, x^8 + x^5 + x^4 + 1, data LSB first: shift register form from the DS18B20 data sheet
# (feedback = input bit XOR CRC bit 0, into bits 7, 3 and 2 after the shift).
function ow_peer_crc(bytes)
    r = falses(8)
    for x in bytes, k in 0:7
        fb = (((x >> k) & 1) == 1) ⊻ r[1]
        r = vcat(r[2:8], fb)
        r[4] ⊻= fb; r[3] ⊻= fb
    end
    return sum(Int(r[k+1]) << k for k in 0:7)
end

"""A DS18B20-like 1-Wire slave (externally powered) on an open-drain uio pin. Standard speed: a low >= 480 us is a
reset; presence 30 us after the rising edge, 120 us long; it samples the master's bit 30 us after the falling edge of
a slot and holds the line low for 30 us to send a 0. ROM commands READ (33), MATCH (55), SKIP (CC), SEARCH (F0),
OVERDRIVE SKIP (3C: switches to overdrive: reset >= 48 us, presence 2 us after, 8 us long; sample and hold 3 us);
function commands READ SCRATCHPAD (BE: 8 bytes + CRC) and CONVERT T (44: read slots return 0 for `conv_us`, then 1)."""
mutable struct OwSlave
    pin::Int; us::Float64; rom::Vector{UInt8}; scratch::Vector{UInt8}; conv_us::Float64
    last::Bool; tfall::Float64; drvlast::Bool
    pull::Tuple{Float64,Float64}; quiet_until::Float64
    mode::Symbol; txq::Vector{Int}; need::Int; rxbits::Vector{Int}; sample_at::Float64
    search_i::Int; conv_end::Float64; od::Bool
    cmds::Vector{Tuple{Symbol,Int}}; resets::Int
end
function OwSlave(pin, clk, serial::Vector{UInt8}; family=0x28, temp=0x0191, conv_us=2000.0)
    rom = vcat(UInt8(family), serial[1:6]); push!(rom, UInt8(ow_peer_crc(rom)))
    sp = UInt8[temp & 0xff, temp >> 8, 0x4B, 0x46, 0x7F, 0xFF, 0x0F, 0x10]; push!(sp, UInt8(ow_peer_crc(sp)))
    OwSlave(pin, clk / 1e6, rom, sp, conv_us, true, 0.0, false, (-1.0, -1.0), -1.0, :idle, Int[], 0, Int[], -1.0, 0,
            0.0, false, Tuple{Symbol,Int}[], 0)
end
bitsof(bytes) = reduce(vcat, [[(b >> k) & 1 for k in 0:7] for b in bytes])
function (s::OwSlave)(sim)
    t = Float64(sim.cyc)
    v = pin_level(sim, s.pin)
    if s.last && !v && !s.drvlast && t >= s.quiet_until           # a slot started by the master
        s.tfall = t
        if !isempty(s.txq)
            b = popfirst!(s.txq)
            b == 0 && (s.pull = (t, t + (s.od ? 3 : 30) * s.us))
        elseif s.need > 0
            s.sample_at = t + (s.od ? 3 : 30) * s.us
        elseif s.mode == :convert
            t < s.conv_end && (s.pull = (t, t + 30s.us))
        end
    end
    if s.sample_at >= 0 && t >= s.sample_at
        s.sample_at = -1.0
        push!(s.rxbits, Int(v))
        length(s.rxbits) == s.need && (s.need = 0; ow_handle!(s, t))
    end
    if !s.last && v && !s.drvlast && t >= s.quiet_until          # rising edge (not of a presence pulse): a reset?
        low = (t - s.tfall) / s.us
        if low >= 400 || (s.od && low >= 48)                     # master: >= 480 (overdrive >= 70)
            s.od = low < 400 && s.od
            w, l = s.od ? (2.0, 8.0) : (30.0, 120.0)
            s.pull = (t + w * s.us, t + (w + l) * s.us); s.quiet_until = t + (w + l + 2) * s.us
            s.mode = :rom; empty!(s.txq); s.need = 8; empty!(s.rxbits); s.sample_at = -1.0; s.resets += 1
        end
    end
    lowd = s.pull[1] <= t < s.pull[2]
    od_pull!(sim, s.pin, s, lowd)
    s.last = v; s.drvlast = lowd
end
ow_byte(bits) = foldr((b, a) -> 2a + b, bits; init=0)
function ow_handle!(s::OwSlave, t)
    bits = copy(s.rxbits); empty!(s.rxbits)
    if s.mode == :rom
        c = ow_byte(bits); push!(s.cmds, (:rom, c))
        if c == 0x33
            s.txq = bitsof(s.rom); s.mode = :func; s.need = 8    # then a function command
        elseif c == 0xCC || c == 0x3C
            c == 0x3C && (s.od = true)
            s.mode = :func; s.need = 8
        elseif c == 0x55
            s.mode = :match; s.need = 64
        elseif c == 0xF0
            s.mode = :search; s.search_i = 0; b = bitsof(s.rom)[1]; s.txq = [b, 1 - b]; s.need = 1
        else
            s.mode = :idle
        end
    elseif s.mode == :match
        s.mode = bits == bitsof(s.rom) ? :func : :idle
        s.mode == :func && (s.need = 8)
    elseif s.mode == :search
        rb = bitsof(s.rom)
        if bits[1] != rb[s.search_i+1]
            s.mode = :idle
        else
            s.search_i += 1
            if s.search_i == 64
                s.mode = :func; s.need = 8
            else
                b = rb[s.search_i+1]; s.txq = [b, 1 - b]; s.need = 1
            end
        end
    elseif s.mode == :func
        c = ow_byte(bits); push!(s.cmds, (:func, c))
        if c == 0xBE
            s.txq = bitsof(s.scratch); s.mode = :idle
        elseif c == 0x44
            s.mode = :convert; s.conv_end = t + s.conv_us * s.us
        else
            s.mode = :idle
        end
    end
end
