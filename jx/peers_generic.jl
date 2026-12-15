# Parameterised peer models for the protocol compiler tests (jx/test_compiler.jl). Like peers.jl, they implement
# the protocols from their definitions, not from the generated programs. Times are in clock cycles.

# ------------------------------------------------------------------------------------------ async serial (UART)
frame_par(d, par) = par == :even ? count_ones(d) & 1 : par == :odd ? 1 - (count_ones(d) & 1) : par == :mark ? 1 : 0

mutable struct GUartRx                         # listens on a chip output
    pin::Int; period::Float64; n::Int; par::Symbol; stop::Int; msb::Bool; inv::Bool
    t0::Float64; bits::Vector{Int}; last::Bool
    frames::Vector{Tuple{Int,Bool,Bool}}       # (data, parity ok, stop ok)
end
GUartRx(pin, period; n=8, parity=:none, stop=1, msb=false, invert=false) =
    GUartRx(pin, period, n, parity, stop, msb, invert, -1.0, Int[], true, Tuple{Int,Bool,Bool}[])
function (u::GUartRx)(sim)
    v = pin_level(sim, u.pin) ⊻ u.inv; t = sim.cyc
    if u.t0 < 0
        (u.last && !v) && (u.t0 = t; empty!(u.bits))
    else
        k = length(u.bits)
        if t >= u.t0 + (k + 1.5) * u.period
            push!(u.bits, Int(v))
            np = u.par == :none ? 0 : 1
            if length(u.bits) == u.n + np + u.stop
                db = u.bits[1:u.n]
                d = u.msb ? foldl((a, b) -> 2a + b, db) : foldr((b, a) -> 2a + b, db)
                pok = np == 0 || u.bits[u.n+1] == frame_par(d, u.par)
                push!(u.frames, (d, pok, all(==(1), u.bits[u.n+np+1:end])))
                u.t0 = -1.0
            end
        end
    end
    u.last = v
end

mutable struct GUartTx                         # drives a chip input
    pin::Int; period::Float64; n::Int; par::Symbol; stop::Int; msb::Bool; inv::Bool
    queue::Vector{Any}; bits::Vector{Int}; t0::Float64; gap::Float64
end
GUartTx(pin, period; n=8, parity=:none, stop=1, msb=false, invert=false, gap=2.0) =
    GUartTx(pin, period, n, parity, stop, msb, invert, Any[], Int[], -1.0, gap)
"Queue a frame; bad_parity / bad_stop corrupt it."
function uart_send!(u::GUartTx, d; bad_parity=false, bad_stop=false)
    db = [(d >> k) & 1 for k in 0:u.n-1]; u.msb && reverse!(db)
    b = vcat([0], db)
    u.par == :none || push!(b, frame_par(d, u.par) ⊻ Int(bad_parity))
    append!(b, fill(bad_stop ? 0 : 1, u.stop))
    push!(u.queue, b)
end
function (u::GUartTx)(sim)
    t = sim.cyc
    if u.t0 < 0 && !isempty(u.queue)
        u.bits = popfirst!(u.queue); u.t0 = t
    end
    lvl = 1
    if u.t0 >= 0
        k = floor(Int, (t - u.t0) / u.period) + 1
        if k <= length(u.bits)
            lvl = u.bits[k]
        else
            k > length(u.bits) + u.gap && (u.t0 = -1.0)
        end
    end
    drive!(sim, u.pin, (lvl == 1) ⊻ u.inv)
end

# ------------------------------------------------------------------------------------------------- SPI target
mutable struct GSpiTarget
    sck::Int; mosi::Int; miso::Int; cs::Int; cpol::Int; cpha::Int; n::Int; msb::Bool; csact::Int
    reply::Vector{Int}; got::Vector{Int}; ow::Int; ob::Int; iw::Int; ib::Int; lsck::Bool; lcs::Bool
end
GSpiTarget(sck, mosi, miso, cs; mode=0, n=8, msb=true, cs_active=0, reply=Int[]) =
    GSpiTarget(sck, mosi, miso, cs, mode >> 1, mode & 1, n, msb, cs_active, copy(reply), Int[], 0, 0, 0, 0,
               mode >> 1 == 1, cs_active == 0)
spi_obit(t, i) = t.msb ? (t.ow >> (t.n - 1 - i)) & 1 : (t.ow >> i) & 1
spi_load!(t) = (t.ow = isempty(t.reply) ? 0 : popfirst!(t.reply))
function (t::GSpiTarget)(sim)
    sck = pin_level(sim, t.sck); csl = pin_level(sim, t.cs); act = csl == (t.csact == 1)
    if act && t.lcs != csl                                      # CS asserted
        spi_load!(t); t.ob = t.cpha == 0 ? 0 : -1; t.ib = 0; t.iw = 0
    end
    if act && sck != t.lsck
        leading = sck != (t.cpol == 1)
        if leading == (t.cpha == 0)                             # sampling edge
            b = Int(pin_level(sim, t.mosi))
            t.iw = t.msb ? (t.iw << 1) | b : t.iw | (b << t.ib)
            t.ib += 1
            t.ib == t.n && (push!(t.got, t.iw); t.ib = 0; t.iw = 0)
        else                                                    # shifting edge: the next bit
            t.ob += 1
            t.ob == t.n && (spi_load!(t); t.ob = 0)
        end
    end
    act && drive!(sim, t.miso, spi_obit(t, max(t.ob, 0)) == 1)
    t.lsck = sck; t.lcs = csl
end

# ------------------------------------------------------------------------------------------------- CAN node
"""A CAN node on a wired-AND bus with the chip (chip TX pin -> bus -> chip RX pin). It receives every frame (hard
sync on SOF, resync on recessive-to-dominant edges, sample at 70 %), ACKs good frames from others if `ack`, and
transmits queued frames, joining a SOF it sees while it has a frame pending (so arbitration happens)."""
mutable struct CanNode
    txpin::Int; rxpin::Int; bit::Float64; ack::Bool
    drive::Bool; lastbus::Bool; lastdom::Float64
    # receiver
    inframe::Bool; nexts::Float64; raw::Vector{Int}; bits::Vector{Int}; run::Int; lastb::Int; need::Int
    after::Int; crcok::Bool; ackwin::Tuple{Float64,Float64}; own::Bool
    # transmitter
    queue::Vector{Any}; txbits::Vector{Int}; t0::Float64; arb::Int; lost::Bool
    received::Vector{Any}; results::Vector{Symbol}
    selfstart::Bool                            # false: only join another node's SOF
end
CanNode(txpin, rxpin, bit; ack=true) =
    CanNode(txpin, rxpin, bit, ack, true, true, 0.0, false, 0.0, Int[], Int[], 0, -1, 19, 0, false, (-1.0, -1.0), false,
            Any[], Int[], -1.0, 0, false, Any[], Symbol[], true)
can_send!(n::CanNode, id, data; rtr=false) = push!(n.queue, (id, collect(UInt8, data), rtr))

function can_start_tx!(n::CanNode, t)
    id, data, rtr = popfirst!(n.queue)
    f, arb = PWC.can_frame(id, data; rtr=rtr)
    s, pos = PWC.can_stuff(f)
    n.txbits = vcat(s, ones(Int, 10)); n.t0 = t; n.arb = pos[arb]; n.lost = false
end
function can_rx_start!(n::CanNode, t)
    n.inframe = true; n.nexts = t + 0.7n.bit; empty!(n.raw); empty!(n.bits); n.run = 0; n.lastb = -1; n.need = 19
    n.after = -1; n.crcok = false; n.own = n.t0 >= 0
end
function can_bit!(n::CanNode, b, t)
    push!(n.raw, b)
    if n.t0 >= 0 && !n.lost && (k = length(n.raw)) <= length(n.txbits) - 10
        if n.txbits[k] == 1 && b == 0
            k <= n.arb ? (n.lost = true; push!(n.results, :lost); n.own = false) : (push!(n.results, :biterr); n.t0 = -1.0)
        end
    end
    if n.after < 0                                  # stuffed part
        if n.run == 5
            b == n.lastb && (n.inframe = false; push!(n.received, :stufferr); return)
            n.run = 1; n.lastb = b; return
        end
        push!(n.bits, b); n.run = b == n.lastb ? n.run + 1 : 1; n.lastb = b
        if length(n.bits) == 19
            dlc = min(foldl((a, x) -> 2a + x, n.bits[16:19]), 8)
            n.need = 34 + (n.bits[13] == 1 ? 0 : 8dlc)
        end
        if length(n.bits) == n.need
            r = PWC.can_fields(n.bits)
            n.crcok = r !== nothing && r.crc_ok
            n.after = 0
        end
    else
        n.after += 1
        if n.after == 1 && n.ack && n.crcok && !n.own    # CRC delimiter sampled: ACK in the next bit
            s = t + 0.3n.bit; n.ackwin = (s, s + n.bit)
        elseif n.after == 2 && n.own && n.t0 >= 0
            push!(n.results, b == 0 ? :ack : :noack)
        elseif n.after == 2 && !n.own
            push!(n.received, PWC.can_fields(n.bits))
        elseif n.after == 9
            n.inframe = false
            n.t0 = -1.0
        end
    end
end
function (n::CanNode)(sim)
    t = Float64(sim.cyc)
    mydrv = true
    if n.t0 >= 0 && !n.lost
        k = floor(Int, (t - n.t0) / n.bit) + 1
        k <= length(n.txbits) ? (mydrv = n.txbits[k] == 1) : (n.t0 = -1.0)
    end
    n.ackwin[1] <= t < n.ackwin[2] && (mydrv = false)
    bus = pin_level(sim, n.txpin) && mydrv
    drive!(sim, n.rxpin, bus)
    if n.lastbus && !bus                            # falling edge
        if !n.inframe
            if n.t0 < 0 && !isempty(n.queue) && t - n.lastdom >= 10n.bit
                can_start_tx!(n, t)                 # join the SOF
            end
            can_rx_start!(n, t)
        else
            n.nexts = t + 0.7n.bit                  # resynchronise
        end
    end
    if n.selfstart && !n.inframe && n.t0 < 0 && !isempty(n.queue) && bus && t - n.lastdom >= 11n.bit
        can_start_tx!(n, t)                         # bus idle: SOF next cycle
    end
    if n.inframe && t >= n.nexts
        can_bit!(n, Int(bus), t); n.nexts += n.bit
    end
    bus || (n.lastdom = t)
    n.lastbus = bus
end

# ----------------------------------------------------------------------------------------- recording monitors
"""Records (cycle, value) whenever the masked pin word changes."""
mutable struct PinMonitor
    pins::Vector{Int}; last::Int; log::Vector{Tuple{Int,Int}}
end
PinMonitor(pins) = PinMonitor(collect(pins), -1, Tuple{Int,Int}[])
function (m::PinMonitor)(sim)
    v = foldl((a, (k, p)) -> a | (Int(pin_level(sim, p)) << k), enumerate(m.pins) |> collect; init=0) >> 1
    v != m.last && push!(m.log, (sim.cyc, v)); m.last = v
end
