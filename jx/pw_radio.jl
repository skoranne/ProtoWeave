# ProtoWeave radio mode: an on/off-keyed carrier from the ring oscillator of project.v on one or two pads, and a
# carrier detector on an input pin whose result appears on a virtual pin (docs/RADIO.md).
#
# The ring oscillator is the only part that is not in this file: it is a loop of standard cells (`pw_ro` in
# src/project.v), free-running and asynchronous to clk. The core switches it on, sets its length (TUNE), and gets
# its output back as two inputs: `ro` (the level now; it goes to the pads through `pad_out`, combinationally, so the
# carrier on the pad is the oscillator itself and not a 50 MHz sample of it) and `roe` (the level at the previous
# falling clock edge, sampled in project.v as `ein` is).
#
# Transmit: the key is any pin of the 32-pin space as it would leave the core (a state machine's or the lane's
# output, pad or virtual). While the key is on, pad P carries the oscillator and pad N (optional) its complement;
# both are low while it is off. Any protocol a state machine can bit-bang is thereby sent as on/off keying.
#
# Receive: the detector counts the level changes of one input pin (two samples per clock: the rising- and the
# falling-edge synchronisers of the core) over a window of 16 << WEXP clocks. A carrier of frequency f gives
# 2 f W / f_clk changes; the window result is "carrier" when the count is inside [LO, HI]. That is a frequency
# discriminator, not an activity detector: noise on an input biased at its threshold changes level more often than
# the carrier does, and another transmitter changes it at its own rate. The result drives a virtual pin, where a
# state machine reads it as it reads any pin (and can wait on it: carrier sense).
#
# The same counter with the oscillator as its source measures the oscillator against the clock: the host reads CNT
# and moves TUNE until the count is that of the wanted frequency (the ring's delay varies about 2 : 1 over process,
# voltage and temperature, so every chip is tuned this way before it transmits).
#
# Registers (host address 0x4C0 + r):
#   0 CTRL   [0] oscillator on  [1] transmit  [2] receive  [3] key inverted  [4] receive output inverted
#            [5] mute the receiver while this chip's key is on  [6] two equal windows before the result changes
#            [7] pad N on  [8] detector source = the oscillator (tuning)  [9] carrier on regardless of the key
#   1 TUNE   [7:0] ring length (delay units; larger = lower frequency)
#   2 PINS   [3:0] pad P (0-14)  [7:4] pad N  [12:8] key pin (0-31)  [19:16] receive pin: 0-7 uio, 8-15 ui
#            [22:20] virtual pin 24 + v that gets the result
#   3 WIN    [2:0] WEXP: window of 16 << WEXP clocks  [6:4] HANG: with MUTE, the receiver stays muted this many
#            windows after the key goes off (the antenna rings on after the carrier stops)
#   4 BAND   [12:0] LO  [28:16] HI
#   5 STAT   [12:0] CNT of the last window  [16] carrier  [17] carrier seen since the last write to STAT
#            [18] oscillator running  [19] key

struct Radio
    en::Bool           # CTRL bits
    txen::Bool
    rxen::Bool
    kinv::Bool
    rinv::Bool
    mute::Bool
    filt::Bool
    nen::Bool
    rsrc::Bool
    cw::Bool
    tune::UInt8
    ppin::UInt8        # 4 bits
    npin::UInt8        # 4 bits
    kpin::UInt8        # 5 bits
    rpin::UInt8        # 4 bits: index into {ui, uio}
    vpin::UInt8        # 3 bits
    wexp::UInt8        # 3 bits
    hang::UInt8        # 3 bits
    lo::UInt16         # 13 bits
    hi::UInt16         # 13 bits
    hold::UInt8        # the oscillator stays off this many clocks after a write to CTRL or TUNE (5 bits)
    run::Bool          # oscillator enable, from a flip-flop (the ring must not see a glitch)
    key::Bool          # registered key
    r1::Bool           # synchroniser of `ro`
    r2::Bool
    q1::Bool           # synchroniser of `roe`
    q2::Bool
    prev::Bool         # the later sample of the previous clock
    kw::Bool           # the key was on in this window
    mh::UInt8          # windows of mute left after the key went off (3 bits)
    wc::UInt16         # clock in the window (11 bits)
    acc::UInt16        # level changes so far in the window (13 bits)
    cnt::UInt16        # level changes of the last window
    raw::Bool          # the last window was in the band
    det::Bool          # carrier
    seen::Bool
end

radio_reset() = Radio(false, false, false, false, false, false, false, false, false, false, 0x00,
                      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0000, 0x0000, 0x00, false, false,
                      false, false, false, false, false, false, 0x00, 0x0000, 0x0000, 0x0000, false, false, false)

@inline is_radio(a::UInt16) = (a >> 4) == 0x004c          # 0x4C0-0x4CF

const RADIO_HOLD = 0x1f     # clocks: longer than the longest ring (TUNE = 255, slow corner: 181 ns)

function radio_read(r::Radio, a::UInt16)
    ctrl = UInt32(r.en) | (UInt32(r.txen) << 1) | (UInt32(r.rxen) << 2) | (UInt32(r.kinv) << 3) |
           (UInt32(r.rinv) << 4) | (UInt32(r.mute) << 5) | (UInt32(r.filt) << 6) | (UInt32(r.nen) << 7) |
           (UInt32(r.rsrc) << 8) | (UInt32(r.cw) << 9)
    pins = UInt32(r.ppin) | (UInt32(r.npin) << 4) | (UInt32(r.kpin) << 8) | (UInt32(r.rpin) << 16) |
           (UInt32(r.vpin) << 20)
    stat = UInt32(r.cnt) | (UInt32(r.det) << 16) | (UInt32(r.seen) << 17) | (UInt32(r.run) << 18) |
           (UInt32(r.key) << 19)
    return a == 0x0000 ? ctrl : a == 0x0001 ? UInt32(r.tune) : a == 0x0002 ? pins : a == 0x0003 ? (UInt32(r.wexp) | (UInt32(r.hang) << 4)) :
           a == 0x0004 ? (UInt32(r.lo) | (UInt32(r.hi) << 16)) : a == 0x0005 ? stat : 0x00000000
end

# One clock. s2 / e2: the synchronised rising- and falling-edge samples of {ui, uio}; ro / roe: the oscillator now
# and at the previous falling edge; kl: the level of the key pin; hw: host write of v to register a.
function radio_step(r::Radio, s2::UInt16, e2::UInt16, ro::Bool, roe::Bool, kl::Bool, hw::Bool, a::UInt16, v::UInt32)
    en = r.en; txen = r.txen; rxen = r.rxen; kinv = r.kinv; rinv = r.rinv; mute = r.mute; filt = r.filt
    nen = r.nen; rsrc = r.rsrc; cw = r.cw; tune = r.tune
    ppin = r.ppin; npin = r.npin; kpin = r.kpin; rpin = r.rpin; vpin = r.vpin; wexp = r.wexp; lo = r.lo; hi = r.hi
    hold = r.hold; seen = r.seen; hang = r.hang; mh = r.mh
    # ---- detector: level changes between consecutive half-clock samples ----
    ea = rsrc ? r.q2 : ((e2 >> r.rpin) & 0x0001) != 0x0000        # half a clock before ...
    sa = rsrc ? r.r2 : ((s2 >> r.rpin) & 0x0001) != 0x0000        # ... this sample
    t = ((ea ⊻ r.prev) ? 0x0001 : 0x0000) + ((sa ⊻ ea) ? 0x0001 : 0x0000)
    acc = r.acc + t
    wlast = r.wc == ((0x0010 << r.wexp) - 0x0001)
    kw = r.kw || r.key
    cnt = r.cnt; raw = r.raw; det = r.det
    if wlast
        cnt = acc
        inb = acc >= r.lo && acc <= r.hi && !(r.mute && (kw || r.mh != 0x00))
        mh = kw ? r.hang : r.mh != 0x00 ? r.mh - 0x01 : 0x00
        det = (r.filt && inb != r.raw) ? r.det : inb
        raw = inb
        acc = 0x0000; kw = false
    end
    wc = wlast ? 0x0000 : r.wc + 0x0001
    det = det && r.rxen
    seen = seen || det
    # ---- host writes ----
    if hw
        if a == 0x0000
            en = (v & 0x00000001) != 0x00000000; txen = (v & 0x00000002) != 0x00000000
            rxen = (v & 0x00000004) != 0x00000000; kinv = (v & 0x00000008) != 0x00000000
            rinv = (v & 0x00000010) != 0x00000000; mute = (v & 0x00000020) != 0x00000000
            filt = (v & 0x00000040) != 0x00000000; nen = (v & 0x00000080) != 0x00000000
            rsrc = (v & 0x00000100) != 0x00000000; cw = (v & 0x00000200) != 0x00000000
            hold = RADIO_HOLD
        elseif a == 0x0001
            tune = UInt8(v & 0x000000ff); hold = RADIO_HOLD
        elseif a == 0x0002
            ppin = UInt8(v & 0x0000000f); npin = UInt8((v >> 4) & 0x0000000f); kpin = UInt8((v >> 8) & 0x0000001f)
            rpin = UInt8((v >> 16) & 0x0000000f); vpin = UInt8((v >> 20) & 0x00000007)
        elseif a == 0x0003
            wexp = UInt8(v & 0x00000007); hang = UInt8((v >> 4) & 0x00000007); wc = 0x0000; acc = 0x0000
        elseif a == 0x0004
            lo = UInt16(v & 0x00001fff); hi = UInt16((v >> 16) & 0x00001fff)
        elseif a == 0x0005
            seen = false
        end
    elseif hold != 0x00
        hold = hold - 0x01
    end
    run = en && hold == 0x00
    key = r.txen && (r.cw || (kl ⊻ r.kinv))
    return Radio(en, txen, rxen, kinv, rinv, mute, filt, nen, rsrc, cw, tune, ppin, npin, kpin, rpin, vpin, wexp,
                 hang, lo, hi, hold, run, key, ro, r.r1, roe, r.q1, sa, kw, mh, wc, acc, cnt, raw, det, seen)
end

# The pads that carry the carrier: (mask of pad P, mask of pad N) over pads 0-14, and whether it is on.
@inline function radio_pads(r::Radio)
    pm = r.txen ? (0x00000001 << r.ppin) & 0x00007fff : 0x00000000
    nm = (r.txen && r.nen) ? (0x00000001 << r.npin) & 0x00007fff : 0x00000000
    return pm, nm, r.key && r.run
end

# The receive result on its virtual pin: (mask, value) in the 32-pin word.
@inline function radio_vpin(r::Radio)
    vm = r.rxen ? 0x01000000 << r.vpin : 0x00000000
    return vm, (r.det ⊻ r.rinv) ? vm : 0x00000000
end
