# Independent models of the financial protocols for jx/test_finance.jl, written from the public NASDAQ
# specifications (TotalView-ITCH 5.0, MoldUDP64 1.00, SoupBinTCP 4.1, OUCH 4.2), not from the ProtoWeave programs:
#   - an ITCH 5.0 message builder (every message type with its layout and length),
#   - MoldUDP64 packets (data, heartbeat, end of session),
#   - a reference filter (what a feed handler with the given filter must deliver),
#   - an exchange-feed peer that drives the chip's byte input with a 4-phase handshake,
#   - an OUCH 4.2 Enter Order builder and a SoupBinTCP line receiver that decodes the order line.
# Times are in clock cycles. Needs pin_level / drive_uio! / drive_ui! from peers.jl.

using Random

# ------------------------------------------------------------------------------------------ ITCH 5.0 layouts
# Every message starts with Message Type (1), Stock Locate (2), Tracking Number (2), Timestamp (6, ns since midnight).
# The rest, from the ITCH 5.0 specification (field sizes in bytes):
const ITCH_BODY = Dict{Char,Vector{Int}}(
    'S' => [1],                                            # System Event: event code
    'R' => [8, 1, 1, 4, 1, 1, 2, 1, 1, 1, 1, 1, 4, 1],     # Stock Directory
    'H' => [8, 1, 1, 4],                                   # Stock Trading Action
    'Y' => [8, 1],                                         # Reg SHO restriction
    'L' => [4, 8, 1, 1, 1],                                # Market Participant Position
    'V' => [8, 8, 8],                                      # MWCB Decline Level
    'W' => [1],                                            # MWCB Status
    'K' => [8, 4, 1, 4],                                   # IPO Quoting Period Update
    'J' => [8, 4, 4, 4, 4],                                # LULD Auction Collar
    'h' => [8, 1, 1],                                      # Operational Halt
    'A' => [8, 1, 4, 8, 4],                                # Add Order (no MPID): ref, side, shares, stock, price
    'F' => [8, 1, 4, 8, 4, 4],                             # Add Order with MPID attribution
    'E' => [8, 4, 8],                                      # Order Executed: ref, shares, match
    'C' => [8, 4, 8, 1, 4],                                # Order Executed With Price
    'X' => [8, 4],                                         # Order Cancel
    'D' => [8],                                            # Order Delete
    'U' => [8, 8, 4, 4],                                   # Order Replace
    'P' => [8, 1, 4, 8, 4, 8],                             # Trade (non-cross)
    'Q' => [8, 8, 4, 8, 1],                                # Cross Trade
    'B' => [8],                                            # Broken Trade
    'I' => [8, 8, 1, 8, 4, 4, 4, 1, 1],                    # NOII
    'N' => [8, 1],                                         # Retail Price Improvement Indicator
    'O' => [8, 1, 4, 4, 4, 8, 4, 4])         # Direct Listing with Capital Raise Price Discovery
# The lengths the specification lists for each message (checked against the layouts in the test):
const ITCH_LEN = Dict('S' => 12, 'R' => 39, 'H' => 25, 'Y' => 20, 'L' => 26, 'V' => 35, 'W' => 12, 'K' => 28,
                      'J' => 35, 'h' => 21, 'A' => 36, 'F' => 40, 'E' => 31, 'C' => 36, 'X' => 23, 'D' => 19,
                      'U' => 35, 'P' => 44, 'Q' => 40, 'B' => 19, 'I' => 50, 'N' => 20, 'O' => 48)
itch_layout_len(t) = 11 + sum(ITCH_BODY[t])

be(v::Integer, n) = UInt8[(v >> (8 * (n - 1 - k))) & 0xff for k in 0:n-1]

"An ITCH 5.0 message of type `t` with the given Stock Locate; the other fields random (from `rng`)."
function itch_msg(rng, t::Char; locate=rand(rng, 0:0xffff), tracking=rand(rng, 0:0xffff),
                  ts=rand(rng, 0:86_399_999_999_999))
    m = vcat(UInt8[UInt8(t)], be(locate, 2), be(tracking, 2), be(ts, 6))
    for n in ITCH_BODY[t]
        append!(m, rand(rng, UInt8, n))
    end
    return m
end

# ---------------------------------------------------------------------------------------------- MoldUDP64
"""A MoldUDP64 downstream packet: Session (10 alphanumeric), SequenceNumber (u64, the sequence number of the first
message), MessageCount (u16; 0 heartbeat, 0xFFFF end of session), then per message a u16 length and the message."""
function mold_packet(session::AbstractString, seq::Integer, msgs; count=length(msgs))
    length(session) == 10 || error("session is 10 bytes")
    p = vcat(Vector{UInt8}(session), be(seq, 8), be(count, 2))
    for m in msgs
        append!(p, be(length(m), 2)); append!(p, m)
    end
    return p
end

"""What a MoldUDP64/ITCH handler with this filter must deliver, from the packet descriptions (seq, count, msgs):
(:eos, seq) for an end-of-session packet, (:gap, expected, received) when the low 32 bits of the sequence number
are not the expected ones (then the expected number follows the packet), (:msg, bytes) for every message whose type
is in `types` (empty: all) and whose locate is in `locates` or `range` (none given: all)."""
function itch_reference(pkts; types=Char[], locates=Int[], range=nothing, first=1)
    ev = Any[]; e = UInt32(first)
    for (seq, count, msgs) in pkts
        s = UInt32(seq & 0xffffffff)
        if count == 0xffff
            push!(ev, (:eos, s)); count = 0
        end
        s != e && push!(ev, (:gap, e, s))
        e = s + UInt32(count)
        for m in msgs
            length(m) < 3 && continue
            t = Char(m[1]); loc = Int(m[2]) << 8 | m[3]
            okt = isempty(types) || t in types
            okl = (isempty(locates) && range === nothing) || loc in locates ||
                  (range !== nothing && range[1] <= loc <= range[2])
            okt && okl && push!(ev, (:msg, m))
        end
    end
    return ev
end

# --------------------------------------------------------------------------- exchange feed: 4-phase byte source
"""Drives MoldUDP64 packets into the chip: 8 data pins from `d0` (uio), REQ and SOP on ui pins, watches ACK.
4-phase bundled data: data (and SOP with the first byte of a packet), `setup` clocks later REQ high; when ACK is high,
REQ low (after `react` clocks); when ACK is low again, the next byte. `gap` idle clocks between packets.
`violations` counts ACK edges that break the handshake (ACK up while REQ is low, ACK down while REQ is high)."""
mutable struct MoldFeed
    d0::Int; req::Int; ack::Int; sop::Int
    setup::Int; react::Int; gap::Int; rng::Union{Nothing,MersenneTwister}
    queue::Vector{Vector{UInt8}}; sopq::Vector{Bool}; cur::Vector{UInt8}; cursop::Bool; k::Int
    st::Symbol; t::Int; reqv::Bool; lastack::Bool
    sent::Int; t_first::Int; t_last::Int; violations::Int
    bytecyc::Vector{Int}
end
MoldFeed(d0, req, ack, sop; setup=1, react=1, gap=0, rng=nothing) =
    MoldFeed(d0, req, ack, sop, setup, react, gap, rng, Vector{UInt8}[], Bool[], UInt8[], true, 0, :idle, 0, false, false,
             0, -1, -1, 0, Int[])
"Queue a packet (`sop` = false: bytes that are not a packet start, to test resynchronisation)."
mold_send!(f::MoldFeed, pk; sop=true) = (push!(f.queue, pk); push!(f.sopq, sop))
feed_idle(f::MoldFeed) = isempty(f.queue) && f.st == :idle && f.k >= length(f.cur)
jit(f::MoldFeed, d) = f.rng === nothing ? d : d + rand(f.rng, 0:2)
function (f::MoldFeed)(sim)
    a = pin_level(sim, f.ack); c = sim.cyc
    f.reqv || drive_ui!(sim, f.req, false)                # REQ idles low (the ui pins float high in the model)
    if a != f.lastack                                     # protocol check on every ACK edge
        (a && !f.reqv) && (f.violations += 1)
        (!a && f.reqv) && (f.violations += 1)
    end
    f.lastack = a
    if f.st == :idle && c >= f.t
        if f.k >= length(f.cur) && !isempty(f.queue)
            f.cur = popfirst!(f.queue); f.cursop = popfirst!(f.sopq); f.k = 0
        end
        if f.k < length(f.cur) && !a
            b = f.cur[f.k+1]
            for j in 0:7
                drive_uio!(sim, f.d0 + j, (b >> j) & 1 == 1)
            end
            drive_ui!(sim, f.sop, f.k == 0 && f.cursop)
            f.st = :setup; f.t = c + jit(f, f.setup)
        end
    elseif f.st == :setup && c >= f.t
        f.reqv = true; drive_ui!(sim, f.req, true); f.st = :wait_hi
    elseif f.st == :wait_hi && a
        f.st = :drop; f.t = c + jit(f, f.react)
    elseif f.st == :drop && c >= f.t
        f.reqv = false; drive_ui!(sim, f.req, false); f.st = :wait_lo
        f.sent += 1; f.t_first < 0 && (f.t_first = c); f.t_last = c; push!(f.bytecyc, c)
        f.k += 1
    elseif f.st == :wait_lo && !a
        f.st = :idle; f.t = c + (f.k >= length(f.cur) ? f.gap : 0) + jit(f, f.react) - 1
    end
end

# ------------------------------------------------------------------------------------------- OUCH 4.2 / SoupBinTCP
alpha(s, n) = (v = Vector{UInt8}(rpad(s, n)); length(v) == n || error("alpha field too long"); v)
"""OUCH 4.2 Enter Order (49 bytes): 'O', Order Token (14 alpha), Buy/Sell Indicator, Shares (u32), Stock (8 alpha),
Price (u32, 4 implied decimals), Time In Force (u32), Firm (4 alpha), Display, Capacity, Intermarket Sweep Eligibility,
Minimum Quantity (u32), Cross Type, Customer Type."""
function ouch_enter(; token="ORD1", side='B', shares=100, stock="AAPL", price=1_500_000, tif=99_998, firm="PWVE",
                    display='Y', capacity='A', ise='N', minqty=0, cross='N', customer='R')
    m = vcat(UInt8['O'], alpha(token, 14), UInt8[side], be(shares, 4), alpha(stock, 8), be(price, 4), be(tif, 4),
             alpha(firm, 4), UInt8[display, capacity, ise], be(minqty, 4), UInt8[cross, customer])
    length(m) == 49 || error("Enter Order is 49 bytes")
    return m
end
"Fields of an Enter Order (the decoder side, from the same specification)."
function ouch_fields(m::AbstractVector{UInt8})
    u32(i) = Int(m[i]) << 24 | Int(m[i+1]) << 16 | Int(m[i+2]) << 8 | Int(m[i+3])
    return (type=Char(m[1]), token=rstrip(String(m[2:15])), side=Char(m[16]), shares=u32(17),
            stock=rstrip(String(m[21:28])), price=u32(29), tif=u32(33), firm=String(m[37:40]), display=Char(m[41]),
            capacity=Char(m[42]), ise=Char(m[43]), minqty=u32(44), cross=Char(m[48]), customer=Char(m[49]))
end

"""Receives the order line: CLK, `width` data pins from `d0` (pin d0+k = bit k of a beat, beats MSB first), FRAME
(active low when `active` = 0). Samples on rising CLK edges while the frame is active; at the end of the frame
decodes the SoupBinTCP packet (u16 length, packet type, payload of length - 1)."""
mutable struct SoupRx
    clk::Int; d0::Int; w::Int; frame::Int; active::Int
    lclk::Bool; lfr::Bool; bits::Vector{Int}; frames::Vector{Vector{UInt8}}; t_start::Vector{Int}; t_end::Vector{Int}
    rises_outside::Int
end
SoupRx(clk, d0, w, frame; active=0) = SoupRx(clk, d0, w, frame, active, false, false, Int[], Vector{UInt8}[],
                                             Int[], Int[], 0)
function (r::SoupRx)(sim)
    c = pin_level(sim, r.clk); fr = pin_level(sim, r.frame) == (r.active == 1)
    if fr && !r.lfr
        empty!(r.bits); push!(r.t_start, sim.cyc)
    end
    if c && !r.lclk
        if fr
            v = sum(Int(pin_level(sim, r.d0 + k)) << k for k in 0:r.w-1)
            for k in r.w-1:-1:0
                push!(r.bits, (v >> k) & 1)
            end
        else
            r.rises_outside += 1
        end
    end
    if !fr && r.lfr
        push!(r.frames, UInt8[foldl((a, b) -> 2a + b, r.bits[i:i+7]) for i in 1:8:length(r.bits) - 7])
        push!(r.t_end, sim.cyc)
    end
    r.lclk = c; r.lfr = fr
end
"SoupBinTCP packet -> (type, payload) or nothing if the length field does not match."
function soup_parse(b::AbstractVector{UInt8})
    length(b) < 3 && return nothing
    n = Int(b[1]) << 8 | b[2]
    n == length(b) - 2 || return nothing
    return (Char(b[3]), b[4:end])
end
