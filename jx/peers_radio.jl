# Radio mode (docs/RADIO.md): the host-side procedures, and a model of the air between chips for the golden-model
# tests. Included after pw_sim.jl.
using Random

const RF_CTRL, RF_TUNE, RF_PINS, RF_WIN, RF_BAND, RF_STAT = 0x4c0, 0x4c1, 0x4c2, 0x4c3, 0x4c4, 0x4c5
const RF_OSC, RF_TX, RF_RX, RF_KINV, RF_RINV, RF_MUTE, RF_FILT, RF_NEN, RF_SRC_RO, RF_CW =
    0x001, 0x002, 0x004, 0x008, 0x010, 0x020, 0x040, 0x080, 0x100, 0x200

clk_mhz(sim::PWSim) = 1000.0 / sim.tclk
"Level changes a carrier of `f` MHz makes in one detector window of 16 << wexp clocks."
rf_count(f, wexp; clk=50.0) = 2 * f * (16 << wexp) / clk
rf_stat(sim) = (v = hread!(sim, RF_STAT)[1];
                (cnt=Int(v & 0x1fff), det=(v >> 16) & 1 == 1, seen=(v >> 17) & 1 == 1, run=(v >> 18) & 1 == 1,
                 key=(v >> 19) & 1 == 1))

"Frequency (MHz, by the chip's own clock) of the ring oscillator at `tune`: the detector counts it for one window."
function rf_measure!(sim, tune; wexp=7, clk=50.0)
    hwrite!(sim, RF_TUNE, [tune])
    run!(sim, 2 * (16 << wexp) + 64)                    # hold-off, then one whole window
    return rf_stat(sim).cnt * clk / (2 * (16 << wexp))
end

"""Set TUNE so that the oscillator is as near `f` MHz as its steps allow; returns (tune, measured MHz). The frequency
falls as TUNE rises, so this is a bisection of 8 measurements and one more for the neighbour. Above half the sampling
rate (2 samples per clock) the count aliases: `f` must be below 0.8 of the clock frequency."""
function rf_tune!(sim, f; wexp=7, clk=50.0)
    f < 0.8 * clk || error("rf_tune!: $f MHz is too near the sampling limit")
    ctrl, win = hread!(sim, RF_CTRL)[1], hread!(sim, RF_WIN)[1]
    hwrite!(sim, RF_WIN, [wexp]); hwrite!(sim, RF_CTRL, [RF_OSC | RF_SRC_RO])
    lo, hi = 0, 255
    while lo < hi                                       # the smallest tune whose frequency is not above f
        mid = (lo + hi) >> 1
        rf_measure!(sim, mid; wexp=wexp, clk=clk) > f ? (lo = mid + 1) : (hi = mid)
    end
    best = lo; fb = rf_measure!(sim, lo; wexp=wexp, clk=clk)
    if lo > 0
        fa = rf_measure!(sim, lo - 1; wexp=wexp, clk=clk)
        abs(fa - f) < abs(fb - f) && ((best, fb) = (lo - 1, fa))
    end
    hwrite!(sim, RF_TUNE, [best]); hwrite!(sim, RF_WIN, [win]); hwrite!(sim, RF_CTRL, [ctrl])
    return best, fb
end

"""Configure the link: carrier on pad `p` (and its complement on pad `n`), keyed by pin `key` (inverted if `kinv`:
a UART line idles high, and the carrier is then off); receiver on input `rx` (0-7 uio, 8-15 ui) with a band of
+/- `tol` around `f` MHz, result on virtual pin 24 + `v` (inverted if `rinv`: high without carrier). With `mute` the
receiver ignores this chip's own carrier, and `hang` more windows after it (the ring-down of the antenna)."""
function rf_link!(sim; f, p=0, n=nothing, key=8, kinv=true, rx=8, v=1, rinv=true, wexp=1, tol=0.25, mute=true,
                  filt=false, tx=true, hang=4, clk=50.0)
    c = rf_count(f, wexp; clk=clk)
    hwrite!(sim, RF_PINS, [UInt32(p) | (UInt32(something(n, 0)) << 4) | (UInt32(key) << 8) | (UInt32(rx) << 16) |
                           (UInt32(v) << 20)])
    hwrite!(sim, RF_WIN, [UInt32(wexp) | (UInt32(hang) << 4), UInt32(floor(Int, c * (1 - tol))) | (UInt32(ceil(Int, c * (1 + tol))) << 16)])
    hwrite!(sim, RF_CTRL, [RF_OSC | (tx ? RF_TX : 0) | RF_RX | (kinv ? RF_KINV : 0) | (rinv ? RF_RINV : 0) |
                           (mute ? RF_MUTE : 0) | (filt ? RF_FILT : 0) | (n === nothing ? 0 : RF_NEN)])
    return sim
end

"Keep two chips in step: whenever one makes a clock edge the other has made all of its earlier ones."
pair!(a::PWSim, b::PWSim) = (a.partner = b; b.partner = a; nothing)

# ----------------------------------------------------------------------------------------------------- the air
# What one input pin of the receiving chip sees. Every transmitter adds the fundamental of its carrier (the antenna
# is a tuned circuit: it passes the fundamental, and its amplitude follows the key with the time constant `tau`),
# interferers add sine waves, and noise is added to every sample. The pin is a comparator: high when the sum is
# above `offset` (the input is biased that far below its threshold, so that noise alone does not cross it; with
# offset = 0 the input is at its threshold and noise alone toggles it). Amplitudes are in units of the threshold
# swing; this is a model of the detector's input, not of the field.
mutable struct RfAir
    rxbit::Int                                  # receive pin: 0-7 uio, 8-15 ui
    tx::Vector{Tuple{PWSim,Float64}}            # transmitters (the receiving chip itself may be one) and amplitudes
    env::Vector{Float64}
    offset::Float64
    sigma::Float64
    tau::Float64                                # ns
    interf::Vector{Tuple{Float64,Float64}}      # (amplitude, MHz)
    rng::MersenneTwister
    tlast::Float64
end
RfAir(rxbit, tx; offset=0.3, sigma=0.05, tau=700.0, interf=Tuple{Float64,Float64}[], seed=1) =
    RfAir(rxbit, [(c, Float64(a)) for (c, a) in tx], zeros(length(tx)), offset, sigma, tau, interf,
          MersenneTwister(seed), 0.0)

function rf_volt!(ch::RfAir, t::Float64)
    a = ch.tau > 0 ? 1 - exp(-max(t - ch.tlast, 0.0) / ch.tau) : 1.0
    ch.tlast = t
    v = 0.0
    for (k, (c, amp)) in enumerate(ch.tx)
        s, t0 = at_time(c, t)
        rp = radio_pads(s.radio)
        ch.env[k] += ((rp[3] && rp[1] != 0 ? 1.0 : 0.0) - ch.env[k]) * a
        s.radio.run && (v += amp * ch.env[k] * sinpi((t - t0) / ro_half(c, s.radio.tune)))
    end
    for (amp, f) in ch.interf
        v += amp * sinpi(2e-3 * f * t)
    end
    return v + ch.sigma * randn(ch.rng)
end

function (ch::RfAir)(sim)
    le = rf_volt!(ch, sim.t - sim.tclk / 2) > ch.offset         # the falling-edge sample
    ls = rf_volt!(ch, sim.t) > ch.offset
    b = ch.rxbit
    if b < 8
        m = 0x01 << b
        sim.peer_hi = ls ? sim.peer_hi | m : sim.peer_hi & ~m
        sim.peer_drv = ls ? sim.peer_drv & ~m : sim.peer_drv | m
    else
        m = 0x01 << (b - 8)
        sim.peer_ui = ls ? sim.peer_ui | m : sim.peer_ui & ~m
    end
    m16 = 0x0001 << b
    sim.emask |= m16
    sim.eval = le ? sim.eval | m16 : sim.eval & ~m16
    return nothing
end
