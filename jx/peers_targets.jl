# Controller-side peer models for the SPI and I2C target generators (jx/test_targets.jl). Like peers.jl and
# peers_generic.jl they are written from the protocol definitions, not from the generated programs:
#   SPI: the CPOL / CPHA mode table (Motorola SPI): CPOL = SCK idle level; CPHA 0: data sampled on the leading edge
#        and shifted on the trailing edge (the first bit is presented when CS asserts); CPHA 1: shifted on the leading
#        edge, sampled on the trailing edge.
#   I2C: NXP UM10204 rev. 7, section 3.1 and tables 10 / 11 (timing of the standard and fast modes): START = SDA
#        falling while SCL is high, STOP = SDA rising while SCL is high, data changes only while SCL is low, MSB first,
#        a 9th clock for ACK (SDA low) / NACK (SDA high), clock stretching (a target may hold SCL low; the controller
#        waits for SCL to go high before it counts tHIGH).
# Times are in clock cycles of the simulated chip.

# ----------------------------------------------------------------------------------------------- SPI controller
"""An SPI controller that drives sck, mosi and cs (chip inputs) and samples miso. A transaction is scheduled with
`spi_transfer!`; every edge is an event at an exact clock. `hi` / `lo` are the clocks SCK spends at the active /
idle level per bit. MISO is sampled at the sampling edge, and also `su` clocks before and `hd` clocks after it; a
MISO change inside that window is a setup / hold violation."""
mutable struct SpiController
    sck::Int; mosi::Int; miso::Int; cs::Int
    cpol::Int; cpha::Int; n::Int; msb::Bool; csa::Int
    ev::Vector{Tuple{Int,Int,Symbol,Int}}       # (cycle, order, action, value)
    seq::Int
    sent::Vector{Vector{Int}}                   # per transaction: MOSI words
    got::Vector{Vector{Int}}                    # per transaction: MISO words
    win::Vector{Tuple{Int,Int}}                 # sampling windows still to check (start, end)
    misolog::Vector{Tuple{Int,Bool}}            # (cycle, level) at every MISO change
    lastmiso::Bool
    su::Int; hd::Int
    violations::Int
    cur::Vector{Int}; curbit::Int; curword::Int
    drive_inactive::Int                         # clocks with CS inactive (and settled) while the chip drives MISO
    csact::Bool; csoff_since::Int
end
SpiController(sck, mosi, miso, cs; mode=0, n=8, msb=true, cs_active=0, su=2, hd=2) =
    SpiController(sck, mosi, miso, cs, mode >> 1, mode & 1, n, msb, cs_active, Tuple{Int,Int,Symbol,Int}[], 0,
                  Vector{Int}[], Vector{Int}[], Tuple{Int,Int}[], Tuple{Int,Bool}[], false, su, hd, 0, Int[], 0, 0, 0,
                  false, 0)

spi_bit(c::SpiController, w, i) = c.msb ? (w >> (c.n - 1 - i)) & 1 : (w >> i) & 1
function spi_ev!(c::SpiController, t, a, v=0)
    c.seq += 1; push!(c.ev, (t, c.seq, a, v))
end

"""Schedule one CS frame of `words` starting at clock t0 (CS asserts at t0). `tcss`: CS active to the first SCK edge;
`gap`: extra idle-level SCK time between words; `tcsh`: last edge to CS inactive. Returns the clock after CS goes
inactive."""
function spi_transfer!(c::SpiController, words, t0::Integer; hi::Integer, lo::Integer, tcss::Integer=max(hi, lo),
                       gap::Integer=0, tcsh::Integer=lo)
    push!(c.sent, collect(Int, words)); push!(c.got, Int[])
    ACT, IDL = 1 - c.cpol, c.cpol
    spi_ev!(c, t0, :cs, c.csa); spi_ev!(c, t0, :newframe)
    c.cpha == 0 && spi_ev!(c, t0, :mosi, spi_bit(c, words[1], 0))
    t = t0 + tcss
    for (k, w) in enumerate(words)
        k > 1 && (t += gap)
        for i in 0:c.n-1
            lead, trail = t, t + hi
            spi_ev!(c, lead, :sck, ACT)
            if c.cpha == 0
                spi_ev!(c, lead, :sample)
                spi_ev!(c, trail, :sck, IDL)
                # the next bit (or the next word's first bit) is shifted out on the trailing edge
                if i < c.n - 1
                    spi_ev!(c, trail, :mosi, spi_bit(c, w, i + 1))
                elseif k < length(words)
                    spi_ev!(c, trail, :mosi, spi_bit(c, words[k+1], 0))
                end
            else
                spi_ev!(c, lead, :mosi, spi_bit(c, w, i))
                spi_ev!(c, trail, :sck, IDL)
                spi_ev!(c, trail, :sample)
            end
            t = trail + lo
        end
    end
    tend = t - lo + tcsh
    spi_ev!(c, tend, :cs, 1 - c.csa)
    sort!(c.ev)
    return tend + 1
end

function (c::SpiController)(sim)
    t = sim.cyc
    m = pin_level(sim, c.miso)
    if m != c.lastmiso
        push!(c.misolog, (t, m)); c.lastmiso = m
    end
    # MISO driven while CS has been inactive for more than 40 clocks (the target polls CS between words)
    if c.miso < 8 && !c.csact
        (t - c.csoff_since > 40) && ((pads(sim.s)[3] >> c.miso) & 1 == 1) && (c.drive_inactive += 1)
    end
    while !isempty(c.ev) && c.ev[1][1] <= t
        (_, _, a, v) = popfirst!(c.ev)
        if a == :cs
            drive!(sim, c.cs, v == 1)
            c.csact = v == c.csa
            c.csact || (c.csoff_since = t)
        elseif a == :sck
            drive!(sim, c.sck, v == 1)
        elseif a == :mosi
            drive!(sim, c.mosi, v == 1)
        elseif a == :newframe
            c.cur = Int[]; c.curbit = 0; c.curword = 0
        elseif a == :sample
            push!(c.win, (t - c.su, t + c.hd))
            c.curword = c.msb ? (c.curword << 1) | Int(m) : c.curword | (Int(m) << c.curbit)
            c.curbit += 1
            if c.curbit == c.n
                push!(c.got[end], c.curword); c.curword = 0; c.curbit = 0
            end
        end
    end
    # setup / hold: no MISO change inside a finished sampling window
    while !isempty(c.win) && c.win[1][2] <= t
        (a, b) = popfirst!(c.win)
        any(x -> a < x[1] <= b, c.misolog) && (c.violations += 1)
    end
    length(c.misolog) > 64 && deleteat!(c.misolog, 1:length(c.misolog) - 32)
end

# ----------------------------------------------------------------------------------------------- I2C controller
# UM10204 table 10, in seconds. tHIGH and tLOW are the controller's own counts: per the standard, a controller
# releases SCL, waits until the line is high (clock stretching / synchronisation), and only then counts tHIGH.
const UM10204 = Dict(
    :sm => (low=4.7e-6, high=4.0e-6, su_sta=4.7e-6, hd_sta=4.0e-6, su_dat=250e-9, su_sto=4.0e-6, buf=4.7e-6, vd=3.45e-6),
    :fm => (low=1.3e-6, high=0.6e-6, su_sta=0.6e-6, hd_sta=0.6e-6, su_dat=100e-9, su_sto=0.6e-6, buf=1.3e-6, vd=0.9e-6))

"""An I2C controller on two open-drain uio lines. `transaction!` queues START, address, bytes, repeated STARTs and
STOP as micro-operations; `results` gets the ACK bit (true = ACK) of every byte written and every byte read, in order.
Timing in clocks: `low` / `high` per SCL period (stretching extends `low`), `hd_dat` (SDA change after SCL falls;
0 = in the same clock, the hardest case for START / STOP detection), the UM10204 minimum setup / hold times. The
monitor part measures, for SDA transitions the controller did not cause: the largest SCL-fall-to-SDA time (tVD; not
in low phases a target stretched, where only the setup time to the SCL rise matters),
the smallest SDA-to-SCL-rise setup time on bits the target drives, SDA changes while SCL is high (never allowed for
a target), and the clocks SCL was held low by someone else (stretching)."""
mutable struct I2cController
    scl::Int; sda::Int
    low::Int; high::Int; hd_dat::Int; su_sta::Int; hd_sta::Int; su_sto::Int; buf::Int
    ops::Vector{Any}; busy::Int
    sda_rel::Bool; scl_rel::Bool                # our drive: true = released
    results::Vector{Any}; acc::Int; nbit::Int
    # monitor
    lscl::Bool; lsda::Bool; lfall::Int; lsda_t::Int; ours::Bool
    max_vd::Int; min_su::Int; high_changes::Int; stretch::Int; max_stretch::Int; cur_stretch::Int
    target_bit::Bool                            # the target drives SDA during this SCL low phase
    held::Bool                                  # SCL was stretched in this low phase
end
function I2cController(scl, sda, clk; mode=:fm, scl_hz=nothing, hd_dat=0)
    T = UM10204[mode]; c(x) = ceil(Int, x * clk)
    per = scl_hz === nothing ? T.low + T.high : 1 / scl_hz
    high = c(T.high); low = max(c(T.low), round(Int, per * clk) - high)
    I2cController(scl, sda, low, high, hd_dat, c(T.su_sta), c(T.hd_sta), c(T.su_sto), c(T.buf), Any[], 0,
                  true, true, Any[], 0, 0, true, true, 0, 0, false, 0, typemax(Int), 0, 0, 0, 0, false, false)
end

i2c_bit_ops(c::I2cController, v; target=false, sample=false) =
    Any[(:wait, c.hd_dat), (:sda, v), (:tbit, target), (:wait, c.low - c.hd_dat), (:scl, true), (:whigh,),
        (sample ? (:sample,) : (:nop,)), (:wait, c.high), (:scl, false)]
"""Queue a transaction: items are :start, :rstart, :stop, (:w, byte) and (:r, ack::Bool)."""
function transaction!(c::I2cController, items...)
    for it in items
        if it == :start
            append!(c.ops, Any[(:sda, false), (:wait, c.hd_sta), (:scl, false)])
        elseif it == :rstart
            append!(c.ops, Any[(:wait, c.hd_dat), (:sda, true), (:tbit, false), (:wait, c.low - c.hd_dat), (:scl, true),
                               (:whigh,), (:wait, c.su_sta), (:sda, false), (:wait, c.hd_sta), (:scl, false)])
        elseif it == :stop
            append!(c.ops, Any[(:wait, c.hd_dat), (:sda, false), (:tbit, false), (:wait, c.low - c.hd_dat), (:scl, true),
                               (:whigh,), (:wait, c.su_sto), (:sda, true), (:wait, c.buf)])
        elseif it[1] == :w
            push!(c.ops, (:begin,))
            for i in 7:-1:0
                append!(c.ops, i2c_bit_ops(c, (it[2] >> i) & 1 == 1))
            end
            append!(c.ops, i2c_bit_ops(c, true; target=true, sample=true))       # ACK from the target
            push!(c.ops, (:ack,))
        else
            push!(c.ops, (:begin,))
            for i in 7:-1:0
                append!(c.ops, i2c_bit_ops(c, true; target=true, sample=true))
            end
            push!(c.ops, (:byte,))
            append!(c.ops, i2c_bit_ops(c, !it[2]))                             # our ACK / NACK
        end
    end
    return c
end
i2c_idle(c::I2cController) = isempty(c.ops) && c.busy == 0

function (c::I2cController)(sim)
    t = sim.cyc
    scl = pin_level(sim, c.scl); sda = pin_level(sim, c.sda)
    # ---- monitor (levels this clock, before our changes)
    if sda != c.lsda
        if !c.ours
            if scl && c.lscl
                c.high_changes += 1
            elseif !scl && !c.held
                c.max_vd = max(c.max_vd, t - c.lfall)     # (a target that stretches only needs tSU;DAT)
            end
        end
        c.lsda_t = t
    end
    if scl && !c.lscl && c.target_bit
        c.min_su = min(c.min_su, t - c.lsda_t)
    end
    !scl && c.lscl && (c.lfall = t; c.held = false)
    if c.scl_rel && !scl
        c.stretch += 1; c.cur_stretch += 1; c.max_stretch = max(c.max_stretch, c.cur_stretch); c.held = true
    else
        c.cur_stretch = 0
    end
    c.lscl = scl; c.lsda = sda; c.ours = false
    # ---- micro-operations
    c.busy > 0 && (c.busy -= 1)
    while c.busy == 0 && !isempty(c.ops)
        op = c.ops[1]
        if op[1] == :wait
            popfirst!(c.ops); c.busy = op[2]; continue
        elseif op[1] == :whigh
            scl || break
            popfirst!(c.ops); continue
        end
        popfirst!(c.ops)
        if op[1] == :sda
            op[2] != c.sda_rel && (c.ours = true)
            c.sda_rel = op[2]; drive_uio!(sim, c.sda, op[2] ? nothing : false; od=true)
        elseif op[1] == :scl
            c.scl_rel = op[2]; drive_uio!(sim, c.scl, op[2] ? nothing : false; od=true)
        elseif op[1] == :tbit
            c.target_bit = op[2]
        elseif op[1] == :begin
            c.acc = 0; c.nbit = 0
        elseif op[1] == :sample
            c.acc = (c.acc << 1) | Int(sda); c.nbit += 1
        elseif op[1] == :ack
            push!(c.results, c.acc & 1 == 0)
        elseif op[1] == :byte
            push!(c.results, c.acc)
        end
    end
end

# ------------------------------------------------------------------------------------------------- board wires
"""Wires between chip pins on the board, for one-chip loopback tests: `pairs` of (a, b) uio pins joined into one
open-drain net (the line is low if the chip pulls either pin low), and `copies` (from, to): a chip output (uio / uo)
driving a chip input (ui0-4)."""
struct BoardWires
    pairs::Vector{Tuple{Int,Int}}
    copies::Vector{Tuple{Int,Int}}
end
function (w::BoardWires)(sim)
    _, o, oe = pads(sim.s)
    low(p) = (oe >> p) & 1 == 1 && (o >> p) & 1 == 0
    for (a, b) in w.pairs
        drive_uio!(sim, a, low(b) ? false : nothing; od=true)
        drive_uio!(sim, b, low(a) ? false : nothing; od=true)
    end
    for (a, b) in w.copies
        drive!(sim, b, pin_level(sim, a))
    end
end
