# Radio mode (silicon 4.8, docs/RADIO.md): the register settings of the link. It uses no state machine: the carrier
# is keyed by a pin that another channel drives, and the detector's result is a virtual pin that another channel
# reads, so every protocol of this compiler that needs one line per direction can be sent this way.

const RADIO_DOC = """Radio link (silicon 4.8): an on/off-keyed carrier from the chip's ring oscillator, and a carrier
detector. Uses no state machine. pins: p (pad that carries the carrier), n (optional, its complement: a loop or a
dipole between p and n gets twice the swing), key (the pin whose level keys the carrier: the output of another
channel, pad or virtual), rx (input from the antenna: uio or ui0-4), out (virtual pin that gets the result; give it
to the receiving channel as its input). p / key and rx / out may be left out for a receive-only or transmit-only link.
params: carrier_hz; key_active=0 (carrier while the key pin is low: a UART line idles high), out_carrier=0 (level of
`out` while a carrier is present), window_clocks=32 (16 << k; a level change of `out` is at most two windows late),
tolerance_pct=25 (the band of the detector around carrier_hz), mute=true (ignore this chip's own carrier), hang=4
(windows of mute after it stops), filter=false (two equal windows before `out` changes), tune (0-255; if absent the
host tunes the oscillator before it loads the image: rf_tune! / pwradio.tune, since the ring's delay differs from chip
to chip)."""

@protocol "radio" RADIO_DOC function (c::Ctx)
    f = Float64(param(c, "carrier_hz"))
    f < 0.8 * c.clock_hz || error("channel '$(c.ch.name)': carrier_hz must be below 0.8 x the clock (2 samples per clock)")
    w = Int(param(c, "window_clocks", 32))
    wexp = findfirst(k -> 16 << k == w, 0:7)
    wexp === nothing && error("channel '$(c.ch.name)': window_clocks must be 16, 32, ... 2048")
    wexp -= 1
    tol = Float64(param(c, "tolerance_pct", 25.0)) / 100
    cnt = 2 * f * w / c.clock_hz
    lo = floor(Int, cnt * (1 - tol)); hi = ceil(Int, cnt * (1 + tol))
    lo >= 3 || error("channel '$(c.ch.name)': $(round(cnt, digits=1)) level changes per window is too few to tell a " *
                     "carrier from none: use a longer window")
    hi < 2w || error("channel '$(c.ch.name)': the band reaches the sampling limit")
    hang = Int(param(c, "hang", 4)); 0 <= hang <= 7 || error("hang 0..7")
    tx = haskey(c.ch.pins, "p"); rx = haskey(c.ch.pins, "rx")
    tx || rx || error("channel '$(c.ch.name)': a radio link needs p and key, or rx and out, or all four")
    ctrl = 0x001; pins = UInt32(0)
    notes = String["carrier $(round(f / 1e6, sigdigits=5)) MHz: $(round(cnt, digits=1)) level changes per window of $w clocks, band $lo..$hi"]
    if tx
        p = pin(c, "p"; out=true); p <= 14 || error("channel '$(c.ch.name)': p must be a pad (uio, uo0-6)")
        key = c.ch.pins["key"]
        pins |= UInt32(p) | (UInt32(key) << 8)
        ctrl |= 0x002 | (Int(param(c, "key_active", 0)) == 0 ? 0x008 : 0)
        if haskey(c.ch.pins, "n")
            n = pin(c, "n"; out=true); n <= 14 || error("channel '$(c.ch.name)': n must be a pad (uio, uo0-6)")
            pins |= UInt32(n) << 4; ctrl |= 0x080
        end
    end
    if rx
        r = pin(c, "rx"); (r < 8 || 16 <= r <= 20) || error("channel '$(c.ch.name)': rx must be an input (uio, ui0-4)")
        o = c.ch.pins["out"]; o >= 24 || error("channel '$(c.ch.name)': out must be a virtual pin")
        pins |= (UInt32(r < 8 ? r : r - 8) << 16) | (UInt32(o - 24) << 20)
        ctrl |= 0x004 | (Int(param(c, "out_carrier", 0)) == 0 ? 0x010 : 0) | (param(c, "mute", true) == true ? 0x020 : 0) |
                (param(c, "filter", false) == true ? 0x040 : 0)
    end
    hw = Any[(0x4c2, UInt32[pins, UInt32(wexp) | (UInt32(hang) << 4), UInt32(lo) | (UInt32(hi) << 16)])]
    if haskey(c.ch.params, "tune")
        tune = Int(param(c, "tune")); 0 <= tune <= 255 || error("channel '$(c.ch.name)': tune 0..255")
        push!(hw, (0x4c1, UInt32[tune]))
    else
        push!(notes, "TUNE is not in the image: tune the oscillator to the carrier first (it stays as it is)")
    end
    push!(hw, (0x4c0, UInt32[ctrl]))
    Gen(host_writes=hw, notes=notes, rates=[("carrier_hz", f, f, 0.0)])
end
