# Peers for jx/test_time.jl, independent of the ProtoWeave programs and of the PWC host helpers:
#   PulseSource  drives a ui pin from a list of edges; PulseMeter measures the pulses on any pin; Wire copies a pin.
#   irigp_frame  the IRIG-B frame as a table of (element index, field, weight), written from IRIG standard 200-04
#                (figure "IRIG-B coding format" and its BCD / CF / SBS index-count tables).

mutable struct PulseSource
    pin::Int; edges::Vector{Tuple{Int,Bool}}; level::Bool
end
PulseSource(pin) = PulseSource(pin, Tuple{Int,Bool}[], false)
function (s::PulseSource)(sim)
    while !isempty(s.edges) && sim.cyc >= s.edges[1][1]
        s.level = popfirst!(s.edges)[2]
    end
    drive_ui!(sim, s.pin, s.level)
end
"Pulses from cycle t0: (high, period) in clocks each. Returns the cycle after the last period."
function pulses!(s::PulseSource, t0, hp; jitter=0, rng=nothing)
    t = t0
    for (h, per) in hp
        j = jitter == 0 ? 0 : rand(rng, -jitter:jitter)
        push!(s.edges, (t + j, true)); push!(s.edges, (t + j + h, false)); t += per
    end
    return t
end
source_idle(s::PulseSource) = isempty(s.edges)

mutable struct PulseMeter
    pin::Int; last::Bool; rises::Vector{Int}; widths::Vector{Int}
end
PulseMeter(pin) = PulseMeter(pin, false, Int[], Int[])
function (m::PulseMeter)(sim)
    v = pin_level(sim, m.pin)
    v && !m.last && push!(m.rises, sim.cyc)
    !v && m.last && !isempty(m.rises) && push!(m.widths, sim.cyc - m.rises[end])
    m.last = v
end

struct Wire
    from::Int; to::Int
end
(w::Wire)(sim) = drive_ui!(sim, w.to, pin_level(sim, w.from))

# index count -> (field, weight); every index not listed is an index marker ('0'), except the position identifiers
const IRIGP_TABLE = vcat(
    [(1 + k, :second, 1 << k) for k in 0:3], [(6 + k, :second, 10 << k) for k in 0:2],
    [(10 + k, :minute, 1 << k) for k in 0:3], [(15 + k, :minute, 10 << k) for k in 0:2],
    [(20 + k, :hour, 1 << k) for k in 0:3], [(25 + k, :hour, 10 << k) for k in 0:1],
    [(30 + k, :day, 1 << k) for k in 0:3], [(35 + k, :day, 10 << k) for k in 0:3], [(40 + k, :day, 100 << k) for k in 0:1],
    [(50 + k, :year, 1 << k) for k in 0:3], [(55 + k, :year, 10 << k) for k in 0:3],
    [(80 + k, :sbs, 1 << k) for k in 0:8], [(90 + k, :sbs, 512 << k) for k in 0:7])
const IRIGP_POSITION = vcat(0, 9:10:99)            # Pr, P1 .. P9, P0

"Elements 0 / 1 / :P of one frame, by BCD digit: a weight w of a decade d is set when the digit of that decade has bit w/d."
function irigp_frame(; second, minute, hour, day, year=0)
    v = Dict(:second => second, :minute => minute, :hour => hour, :day => day, :year => year, :sbs => 3600hour + 60minute + second)
    e = Any[0 for _ in 0:99]
    for (idx, f, w) in IRIGP_TABLE
        if f == :sbs
            e[idx+1] = (v[f] ÷ w) % 2
        else
            dec = w >= 100 ? 100 : w >= 10 ? 10 : 1
            e[idx+1] = (((v[f] ÷ dec) % 10) ÷ (w ÷ dec)) % 2
        end
    end
    for idx in IRIGP_POSITION
        e[idx+1] = :P
    end
    return e
end
"Pulse width as a fraction of the element: 0.2, 0.5, 0.8."
irigp_width(e) = e === :P ? 0.8 : e == 1 ? 0.5 : 0.2
"Classify a measured width (fraction of the element), with the standard's tolerance of the nominal widths."
irigp_classify(fr) = abs(fr - 0.2) < 0.05 ? 0 : abs(fr - 0.5) < 0.05 ? 1 : abs(fr - 0.8) < 0.05 ? :P : :bad
