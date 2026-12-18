# Financial-market protocols (software only: state-machine programs on the frozen silicon).
#
#   itch_moldudp64_rx   NASDAQ TotalView-ITCH 5.0 over MoldUDP64: parse the packet header and the message blocks as
#                       the bytes arrive, track the sequence number (low 32 bits), report gaps, and forward to the
#                       host only the messages that pass a message-type / Stock Locate filter.
#   ouch_soupbin_tx     NASDAQ OUCH 4.2 Enter Order over SoupBinTCP ('U' unsequenced data packets) with a pre-trade
#                       risk gate in the spirit of SEC 15c3-5: max shares per order, an orders-per-window throttle
#                       (a second SM keeps the window), and a kill input; rejected orders never reach the wire.
#
# Wire formats, FIFO formats and rates: docs/FINANCE.md. Worked example: docs/USER_GUIDE.md#part-iii-with-the-protocol-compiler-itchmoldudp64-and-ouchsoupbintcp.
# Tests: jx/test_finance.jl (independent peers in jx/peers_finance.jl). Host tools: tools/pwfin.py and the codecs at
# the end of this file.

"Load a 16-bit constant into x, y or z (set takes 13 bits): 1 tick below 8192, else 2-3."
function ldc!(p::Pws, reg, v::Integer)
    0 <= v <= 0xffff || error("internal: constant $v")
    if v < 8192
        op!(p, "set $reg, $v")
    else
        op!(p, "set $reg, $(v >> 8)"); op!(p, "shl $reg, 8")
        v & 0xff != 0 && op!(p, "or $reg, $(v & 0xff)")
    end
    return v < 8192 ? 1 : (v & 0xff != 0 ? 3 : 2)
end

"Push a marker word 0x8000 | code (5 ticks)."
function marker!(p::Pws, code)
    op!(p, "mov isr, null"); op!(p, "or isr, 0x80"); op!(p, "shl isr, 8"); op!(p, "or isr, $code")
    op!(p, "push block")
end

as_list(v) = v === nothing ? Any[] : v isa AbstractVector ? collect(v) :
             v isa AbstractString ? [s for s in split(v, r"[\s,;/]+"; keepempty=false)] : Any[v]
function parse_int_any(v)
    v isa Integer && return Int(v)
    v isa AbstractFloat && isinteger(v) && return Int(v)
    s = strip(string(v))
    return startswith(lowercase(s), "0x") ? parse(Int, s[3:end]; base=16) : parse(Int, s)
end

const ITCH_MARK_GAP, ITCH_MARK_EOS, ITCH_MARK_FRAMING = 1, 2, 3

# ============================================================================================ ITCH over MoldUDP64
@protocol "itch_moldudp64_rx" """NASDAQ TotalView-ITCH 5.0 over MoldUDP64, receive side with a message filter and
sequence tracking. Input: the MoldUDP64 packets (UDP payloads) as a byte stream over a 4-phase handshake: 8 data pins
from `data` (data+0 = bit 0), `req` from the source, `ack` to it (data, then REQ up; ACK up; REQ down; ACK down), and
optionally `sop` (high with the first byte of every packet: lets the parser resynchronise). The SM parses the
header (Session 10 B, SequenceNumber 8 B, MessageCount 2 B) and each message block (2-byte length + ITCH message),
and pushes to the RX FIFO only the messages whose type is in `types` and whose Stock Locate (bytes 1-2) is in
`locates` or in [`locate_min`, `locate_max`]. It tracks the expected sequence number (low 32 bits) and reports a
mismatch with a marker and the optional sticky `gap` flag pin. A full FIFO stalls the handshake (never loses data).
pins: data, req, ack, sop (optional), gap (optional flag, usually a virtual pin).
params: types="all" (e.g. "AFEXPCU"), locates=[] (list), locate_min/locate_max (range), first_seq=1, clkdiv=1.
RX FIFO: per forwarded message the length word then the message bytes packed big-endian two per word (last word
padded with 0); markers 0x8001 + expected[31:16], expected[15:0], received[31:16], received[15:0] (sequence gap),
0x8002 + seq[31:16], seq[15:0] (end of session), 0x8003 (bytes outside a packet dropped until SOP).
Decode with PWC.itch_decode or tools/pwfin.py.""" function (c::Ctx)
    d0 = pin(c, "data")
    for k in 0:7
        can_read(d0 + k) || error("channel '$(c.ch.name)': data pin $(pin_name(d0 + k)) cannot be read (8 pins from data)")
    end
    req = pin(c, "req"); ack = pin(c, "ack"; out=true)
    sop = haskey(c.ch.pins, "sop") ? pin(c, "sop") : nothing
    gap = haskey(c.ch.pins, "gap") ? pin(c, "gap"; out=true) : nothing
    ack in d0:d0+7 && error("channel '$(c.ch.name)': ack overlaps the data pins")
    # ---- filter parameters
    tp = param(c, "types", "all")
    types = lowercase(string(tp)) in ("all", "*", "") ? UInt8[] : UInt8.(collect(replace(string(tp), r"[\s,]" => "")))
    locs = [parse_int_any(x) for x in as_list(param(c, "locates", nothing))]
    all(l -> 0 <= l <= 0xffff, locs) || error("channel '$(c.ch.name)': Stock Locate codes are 16-bit")
    lmin = param(c, "locate_min", nothing); lmax = param(c, "locate_max", nothing)
    (lmin === nothing) == (lmax === nothing) || error("channel '$(c.ch.name)': give both locate_min and locate_max")
    rng = lmin === nothing ? nothing : (parse_int_any(lmin), parse_int_any(lmax))
    rng !== nothing && !(0 <= rng[1] <= rng[2] <= 0xffff) && error("channel '$(c.ch.name)': bad locate range")
    first = parse_int_any(param(c, "first_seq", 1)) & 0xffffffff
    q = Float64(param(c, "clkdiv", 1.0))

    p = Pws(c.ch.name * "_itch", "generated by PWC: itch_moldudp64_rx '$(c.ch.name)'\n" *
            "G = get one byte (4-phase): wait 0 REQ ; wait 1 REQ side 0 (ACK low) ; in pins, 8 side 1 (ACK high)\n" *
            "registers: CRC (32 bit) = expected sequence number, Z = messages left (kept in OSR inside a message),\n" *
            "X = message bytes left, Y = first word (type, locate[15:8]), ISR = bytes being assembled")
    hd!(p, ".clkdiv $(fmtdiv(q))"); hd!(p, ".in $d0"); hd!(p, ".sideset $ack 1"); hd!(p, ".shift in=left")
    gap !== nothing && hd!(p, ".set $gap 1")
    sop !== nothing && hd!(p, ".jmp_pin $sop")
    outs = gap === nothing ? (ack,) : (ack, gap)
    hd!(p, ".init_pins $(pinmask(outs...)) 0"); d = uio_dirs(outs...); isempty(d) || hd!(p, d)
    G() = (op!(p, "wait 0 gpio $req"); op!(p, "wait 1 gpio $req side 0"); op!(p, "in pins, 8 side 1"))

    ldc!(p, "x", first & 0xffff); op!(p, "mov crc, x          ; expected sequence = first_seq")
    ldc!(p, "x", first >> 16);    op!(p, "mov crchi, x")
    # at start-up REQ may already be high (a transfer offered before the SM ran): skip the first `wait 0`
    sop !== nothing && op!(p, "set x, 0")
    op!(p, "jmp pkw")
    # ---- packet header: 20 bytes
    label!(p, "pkt")
    if sop !== nothing
        op!(p, "set x, 0                  ; no framing marker sent yet")
        label!(p, "p1"); op!(p, "wait 0 gpio $req"); label!(p, "pkw"); op!(p, "wait 1 gpio $req side 0")
        op!(p, "jmp pin, p2               ; SOP: the first byte of a packet")
        op!(p, "nop side 1                ; a byte outside a packet: acknowledge and drop it")
        op!(p, "jmp !x, ferr"); op!(p, "jmp p1")
        label!(p, "ferr"); op!(p, "set x, 1"); marker!(p, ITCH_MARK_FRAMING); op!(p, "jmp p1")
        label!(p, "p2"); op!(p, "in pins, 8 side 1         ; session byte 0")
    else
        op!(p, "wait 0 gpio $req"); label!(p, "pkw"); op!(p, "wait 1 gpio $req side 0"); op!(p, "in pins, 8 side 1")
    end
    op!(p, "set x, 12")
    raw!(p, "; header: 4 ticks per skipped byte; after the count: 10 ticks (no gap) or 24 (gap) + 5 to the next read")
    label!(p, "hs"); G(); op!(p, "jmp x--, hs              ; session 1-9, sequence bytes 0-3 (not tracked)")
    G(); G(); op!(p, "mov y, isr                ; Y = sequence[31:16]")
    G(); G(); op!(p, "mov x, isr                ; X = sequence[15:0]")
    G(); G(); op!(p, "mov z, isr                ; Z = message count")
    op!(p, "mov isr, z"); op!(p, "add isr, 1"); op!(p, "jmp nz, chk          ; 0xFFFF: end of session")
    marker!(p, ITCH_MARK_EOS); op!(p, "mov isr, y"); op!(p, "push block"); op!(p, "mov isr, x"); op!(p, "push block")
    op!(p, "set z, 0")
    label!(p, "chk"); op!(p, "mov isr, crchi"); op!(p, "cmp isr, y"); op!(p, "jmp nz, gap")
    op!(p, "mov isr, crc"); op!(p, "cmp isr, x"); op!(p, "jmp nz, gap")
    label!(p, "upd"); op!(p, "add x, z                  ; expected = sequence + count")
    op!(p, "jmp nc, u2"); op!(p, "add y, 1")
    label!(p, "u2"); op!(p, "mov crc, x"); op!(p, "mov crchi, y")
    # ---- message blocks
    label!(p, "msg"); op!(p, "jmp z--, m1                ; messages left?"); op!(p, "jmp pkt")
    label!(p, "m1"); op!(p, "mov osr, z                 ; keep the count; Z is scratch in the message")
    G(); G(); op!(p, "mov x, isr                ; X = L")
    op!(p, "cmp x, 3"); op!(p, "jmp c, short             ; shorter than type + locate: skip it")
    op!(p, "mov isr, null"); G(); op!(p, "; ISR = message type")
    # type filter: 2 ticks per listed type
    isempty(types) || raw!(p, "; type filter: 2 ticks per type")
    if !isempty(types)
        for (k, t) in enumerate(types)
            op!(p, "cmp isr, $(Int(t))      ; '$(Char(t))'")
            op!(p, k == length(types) ? "jmp nz, sk1" : "jmp z, tok")
        end
    end
    label!(p, "tok"); G(); op!(p, "mov y, isr                ; Y = type << 8 | locate[15:8]")
    G(); op!(p, "; ISR = Stock Locate")
    loc_ticks = 0
    if !isempty(locs) || rng !== nothing
        for l in locs
            if l < 256
                op!(p, "cmp isr, $l"); loc_ticks += 2
            else
                loc_ticks += ldc!(p, "z", l) + 1; op!(p, "cmp isr, z")
            end
            op!(p, "jmp z, lok"); loc_ticks += 1
        end
        if rng !== nothing
            loc_ticks += ldc!(p, "z", rng[1]); op!(p, "cmp isr, z"); op!(p, "jmp c, sk3     ; below locate_min")
            loc_ticks += ldc!(p, "z", rng[2]); op!(p, "cmp z, isr"); op!(p, "jmp c, sk3     ; above locate_max")
            loc_ticks += 4
        else
            op!(p, "jmp sk3"); loc_ticks += 1
        end
    end
    label!(p, "lok"); op!(p, "mov z, isr"); op!(p, "mov isr, x"); op!(p, "push block        ; length word")
    op!(p, "mov isr, y"); op!(p, "push block                ; type, locate[15:8]")
    op!(p, "mov isr, z                ; locate[7:0] waits in ISR for the next byte")
    op!(p, "sub x, 3                  ; X = bytes still to read")
    raw!(p, "; forward loop: 9 ticks per 2 bytes (jmp, G 3, push, jmp, G 3, jmp) + handshake waits")
    label!(p, "fw"); op!(p, "jmp x--, f1")
    op!(p, "in null, 8"); op!(p, "push block                ; odd length: last word padded"); op!(p, "jmp fin")
    label!(p, "f1"); G(); op!(p, "push block")
    op!(p, "jmp x--, f2"); op!(p, "jmp fin")
    label!(p, "f2"); G(); op!(p, "jmp fw")
    label!(p, "sk1"); op!(p, "sub x, 2                  ; type not wanted: L - 1 bytes left"); op!(p, "jmp sk")
    label!(p, "sk3"); op!(p, "sub x, 3                  ; locate not wanted: L - 3 bytes left")
    label!(p, "short"); op!(p, "jmp !x, fin"); op!(p, "sub x, 1")
    raw!(p, "; skip loop: 4 ticks per byte (G 3 + jmp) + handshake waits")
    label!(p, "sk"); G(); op!(p, "jmp x--, sk")
    label!(p, "fin"); op!(p, "mov z, osr"); op!(p, "jmp msg")
    label!(p, "gap")
    gap !== nothing && op!(p, "set pins, 1               ; sticky gap flag")
    marker!(p, ITCH_MARK_GAP)
    for s in ("mov isr, crchi", "mov isr, crc", "mov isr, y", "mov isr, x")
        op!(p, s); op!(p, "push block")
    end
    op!(p, "jmp upd")

    # Worst case between two byte reads (excluding FIFO back-pressure): the filter decision after the locate byte.
    # after the locate byte: checks + 7 (lok) + 1 (fw) + 3 (next read); after the type byte: checks + 3; after the
    # count byte of a header with a sequence gap: 4 + 6 + 14 (marker, 4 words) + 5 + 2 + 3 = 34
    worst = max(loc_ticks + 11, 2 * length(types) + 3, 34)
    rate = c.clock_hz / (4 * q)
    fifo = "per forwarded message: length word, then the ITCH message bytes big-endian two per word (last padded " *
           "with 0); markers 0x8001 E[31:16] E[15:0] S[31:16] S[15:0] (sequence gap: expected E, received S), " *
           "0x8002 S[31:16] S[15:0] (end of session), 0x8003 (bytes before SOP dropped)"
    Gen(programs=[("rx", text(p), nothing)], fifo=Dict("rx" => fifo),
        notes=["filter: types $(isempty(types) ? "all" : String(Char.(types))), locates " *
               "$(isempty(locs) && rng === nothing ? "all" : join(string.(locs), ",") * (rng === nothing ? "" : " range $(rng[1])-$(rng[2])"))",
               "SM at $(round(rate / 1e6, sigdigits=4)) M ticks/s; 3 ticks per byte read plus handshake latency; " *
               "worst case $(worst) ticks between two bytes outside back-pressure (filter decision)"])
end

# ============================================================================================ OUCH over SoupBinTCP
const OUCH_ENTER_LEN = 49
const OUCH_SENT, OUCH_REJ_QTY, OUCH_REJ_THROTTLE, OUCH_REJ_KILL, OUCH_REJ_TYPE = 1, 2, 3, 4, 5

@protocol "ouch_soupbin_tx" """NASDAQ OUCH 4.2 Enter Order over SoupBinTCP, transmit side with a pre-trade risk gate.
The host pushes 25 words per order (PWC.ouch_order_words / tools/pwfin.py): shares[31:16], shares[15:0], message
bytes 0-15 (type 'O', Order Token, Buy/Sell) and 20-48 (Stock .. Customer Type, last word padded), two bytes per
word big-endian. The SM checks, in order: the kill pin (code 4), type 'O' (5), shares <= max_shares (2), the
throttle (at most throttle_orders accepted orders per throttle_window_us window, kept by a second SM: 3). An accepted
order goes out as a SoupBinTCP Unsequenced Data packet: length 0x0032, 'U', the 49-byte Enter Order with the checked
shares at bytes 16-19. A rejected order is dropped from the FIFO and never reaches the wire; a max-shares or
throttle reject also sets the optional `flag` pin (point `kill` at the same pin to latch a kill switch).
Line: SPI mode 0 style: `frame` low (frame_active=0) for the packet, `width` data pins (1, 2 or 4) from `data`
(data+k = bit k of each beat, beats MSB first), `clk` idles low, data changes with the falling edge, sampled on the
rising edge; 2 ticks per beat. pins: clk, data, frame, kill (optional), flag (optional), tok + take (virtual,
required with the throttle). params: clk_hz (default: the fastest, clock / 8), width=1, frame_active=0,
max_shares=999999, throttle_orders, throttle_window_us. RX FIFO: one result word per order: 1 sent, 2 rejected
max shares, 3 rejected throttle, 4 rejected kill, 5 rejected not an Enter Order.""" function (c::Ctx)
    w = Int(param(c, "width", 1)); w in (1, 2, 4) || error("channel '$(c.ch.name)': width 1, 2 or 4")
    d0 = pin(c, "data"; out=true)
    for k in 0:w-1
        can_drive(d0 + k) || error("channel '$(c.ch.name)': data pin $(pin_name(d0 + k)) cannot be driven")
    end
    clk = pin(c, "clk"; out=true); frame = pin(c, "frame"; out=true)
    kill = haskey(c.ch.pins, "kill") ? pin(c, "kill") : nothing
    flag = haskey(c.ch.pins, "flag") ? pin(c, "flag"; out=true) : nothing
    fa = Int(param(c, "frame_active", 0)); fa in (0, 1) || error("frame_active 0 or 1")
    maxs = parse_int_any(param(c, "max_shares", 999_999)); 0 <= maxs <= 0xffffffff || error("max_shares is 32-bit")
    thr = haskey(c.ch.params, "throttle_orders")
    if thr
        haskey(c.ch.pins, "tok") && haskey(c.ch.pins, "take") ||
            error("channel '$(c.ch.name)': the throttle needs pins tok and take (virtual pins)")
    end
    fmax = c.clock_hz / 8
    clk_hz = Float64(param(c, "clk_hz", fmax))
    qd, act, err = divider(c, "clk_hz", clk_hz, 2; tol=5.0)

    p = Pws(c.ch.name * "_ouch", "generated by PWC: ouch_soupbin_tx '$(c.ch.name)'\n" *
            "beat = out pins, $w side 0 (CLK low, data) ; jmp !osre side 1 (CLK high: the receiver samples)\n" *
            "registers: Y:Z = checked shares, X = word counter / scratch, OSR = bits going out, ISR = result")
    hd!(p, ".clkdiv $(fmtdiv(qd))"); hd!(p, ".out $d0 $w"); hd!(p, ".sideset $clk 1"); hd!(p, ".set $frame 1")
    hd!(p, ".shift out=left")
    kill !== nothing && hd!(p, ".jmp_pin $kill")
    thr && hd!(p, ".in $(pin(c, "tok"))")
    outs = [clk, frame, (d0 + k for k in 0:w-1)...]
    flag !== nothing && push!(outs, flag)
    take = thr ? pin(c, "take"; out=true) : nothing
    thr && push!(outs, take)
    hd!(p, ".init_pins $(pinmask(outs...)) $(UInt32(1 - fa) << frame)")
    d = uio_dirs(outs...); isempty(d) || hd!(p, d)
    nl = Ref(0)
    function beats!()                         # send the rest of OSR (until 16 bits have gone)
        nl[] += 1; l = "b$(nl[])"
        label!(p, l); op!(p, "out pins, $w side 0"); op!(p, "jmp !osre, $l side 1")
    end
    label!(p, "idle")
    op!(p, "pull block"); op!(p, "mov y, osr                ; shares[31:16]")
    op!(p, "pull block"); op!(p, "mov z, osr                ; shares[15:0]")
    op!(p, "pull block                ; message bytes 0-1: type, token[0]")
    kill !== nothing && op!(p, "jmp pin, rkill")
    op!(p, "mov x, osr"); op!(p, "shr x, 8"); op!(p, "cmp x, 79                 ; 'O' Enter Order")
    op!(p, "jmp nz, rtype")
    ldc!(p, "x", maxs >> 16); op!(p, "cmp x, y"); op!(p, "jmp c, rqty               ; shares[31:16] above the limit")
    op!(p, "jmp nz, qok")
    ldc!(p, "x", maxs & 0xffff); op!(p, "cmp x, z"); op!(p, "jmp c, rqty")
    label!(p, "qok")
    if thr
        op!(p, "mov x, pins"); op!(p, "tst x, 1"); op!(p, "jmp z, rthr               ; no order left in this window")
        op!(p, "togp $take, 1             ; take one")
    end
    op!(p, "mov x, osr")
    op!(p, "set pins, $fa side 0        ; frame")
    op!(p, "mov isr, null"); op!(p, "or isr, $(OUCH_ENTER_LEN + 1)"); op!(p, "mov osr, isr   ; SoupBinTCP length")
    beats!()
    op!(p, "mov isr, null"); op!(p, "or isr, 85"); op!(p, "mov osr, isr"); op!(p, "out null, 8    ; 'U'")
    beats!()
    op!(p, "mov osr, x"); beats!()
    op!(p, "set x, 6")
    raw!(p, "; per word: $(16 ÷ w) beats of 2 ticks + 2 (pull, jmp; CLK stays high)")
    label!(p, "w1"); op!(p, "pull block                ; bytes 2-15"); beats!(); op!(p, "jmp x--, w1")
    op!(p, "mov osr, y"); beats!(); op!(p, "mov osr, z            ; shares, from the checked registers"); beats!()
    op!(p, "set x, 13")
    label!(p, "w2"); op!(p, "pull block                ; bytes 20-47"); beats!(); op!(p, "jmp x--, w2")
    op!(p, "pull block"); op!(p, "mov x, osr"); op!(p, "shr x, 8"); op!(p, "mov osr, x"); op!(p, "out null, 8   ; byte 48")
    beats!()
    op!(p, "set pins, $(1 - fa) side 0    ; end of frame, clock idles low")
    op!(p, "set y, $OUCH_SENT")
    label!(p, "res"); op!(p, "mov isr, y"); op!(p, "push block                ; result word"); op!(p, "jmp idle")
    # rejects: drop the remaining 22 words of the order, report
    for (l, code, risk) in (("rqty", OUCH_REJ_QTY, true), ("rthr", OUCH_REJ_THROTTLE, true),
                            ("rkill", OUCH_REJ_KILL, false), ("rtype", OUCH_REJ_TYPE, false))
        (l == "rthr" && !thr) && continue
        (l == "rkill" && kill === nothing) && continue
        label!(p, l)
        risk && flag !== nothing && op!(p, "setp $flag, 1             ; risk flag")
        op!(p, "set y, $code"); op!(p, "jmp drop")
    end
    label!(p, "drop"); op!(p, "set x, 21")
    label!(p, "dr"); op!(p, "pull block"); op!(p, "jmp x--, dr"); op!(p, "jmp res")

    progs = Any[("tx", text(p), nothing)]
    rates = Any[("clk_hz", clk_hz, act, err)]
    notes = String[]
    if thr
        n = Int(param(c, "throttle_orders")); 1 <= n <= 8191 || error("throttle_orders 1..8191")
        wus = Float64(param(c, "throttle_window_us"))
        tok = pin(c, "tok"; out=true); tk = pin(c, "take")
        T = round(Int, wus * 1e-6 * c.clock_hz / 4)            # window in ticks at clkdiv 1
        tp = Pws(c.ch.name * "_throttle", "generated by PWC: ouch_soupbin_tx '$(c.ch.name)' throttle window\n" *
                 "X = orders left in this window; Y:Z = window countdown (2 ticks per inner iteration);\n" *
                 "TOK = X > 0; each TAKE transition takes one; the code copy (l0 / l1) remembers TAKE's level")
        hd!(tp, ".clkdiv 1"); hd!(tp, ".set $tok 1"); hd!(tp, ".jmp_pin $tk")
        hd!(tp, ".init_pins $(pinmask(tok)) 0"); dd = uio_dirs(tok); isempty(dd) || hd!(tp, dd)
        # window ticks: Lw + 2 (Z0 + 1) + Y0 (3 + 2 * 65536) + 2, Lw = 2 + load(Y0) + load(Z0)
        lt(v) = v < 8192 ? 1 : (v & 0xff != 0 ? 3 : 2)
        best = nothing
        for y0 in max(0, div(T, 131075) - 1):div(T, 131075) + 1
            rest = T - y0 * 131075 - 4
            z0 = 0
            for _ in 1:3                                         # the load length depends on z0
                z0 = clamp(div(rest - lt(y0) - lt(z0), 2) - 1, 0, 65535)
            end
            tt = 2 + lt(y0) + lt(z0) + 2(z0 + 1) + y0 * 131075 + 2
            (best === nothing || abs(tt - T) < abs(best[3] - T)) && (best = (y0, z0, tt))
        end
        y0, z0, tt = best
        y0 <= 65535 || error("throttle window too long")
        for (lv, here, other) in ((0, "0", "1"), (1, "1", "0"))
            label!(tp, "w$here"); op!(tp, "set x, $n"); op!(tp, "set pins, 1          ; window start: $n orders")
            ldc!(tp, "y", y0); ldc!(tp, "z", z0)
            label!(tp, "l$here"); op!(tp, (lv == 0 ? "jmp pin, k$here" : "jmp !pin, k$here") * "    ; TAKE transition?")
            label!(tp, "c$here"); op!(tp, "jmp z--, l$here"); op!(tp, "jmp y--, r$here"); op!(tp, "jmp w$here")
            label!(tp, "r$here"); op!(tp, "mov z, ~null"); op!(tp, "jmp l$here")
            label!(tp, "k$here"); op!(tp, "sub x, 1"); op!(tp, "jmp nz, c$other")
            op!(tp, "set pins, 0          ; window used up"); op!(tp, "jmp c$other")
        end
        push!(progs, ("throttle", text(tp), nothing))
        push!(rates, ("throttle_window_us", wus, tt * 4 / c.clock_hz * 1e6, 100 * (tt - T) / max(T, 1)))
        push!(notes, "throttle: at most $n accepted orders per window of $(round(tt * 4 / c.clock_hz * 1e6, sigdigits=6)) us " *
                     "(fixed windows from start; each accepted order stretches its window by at most 4 ticks)")
    end
    push!(notes, "max_shares $maxs; packet 52 bytes ($(52 * 8 ÷ w) beats) at $(round(act / 1e6, sigdigits=4)) M beats/s")
    Gen(programs=progs, rates=rates, notes=notes,
        fifo=Dict("tx" => "25 words per order: shares[31:16], shares[15:0], Enter Order bytes 0-15 and 20-48 " *
                          "(two per word, big-endian, last padded); see PWC.ouch_order_words",
                  "rx" => "one result per order: 1 sent, 2 max shares, 3 throttle, 4 kill, 5 not an Enter Order"))
end

# ============================================================================================ host codecs
"""Decode the itch_moldudp64_rx RX FIFO words. Returns (events, rest): events are
(:msg, bytes::Vector{UInt8}), (:gap, expected, received), (:eos, seq), (:framing,); `rest` are the words of an
incomplete event (feed them again with the next words)."""
function itch_decode(words)
    ev = Any[]; w = collect(UInt16, words); k = 1
    while k <= length(w)
        h = w[k]
        if h & 0x8000 != 0
            code = h & 0x7fff
            need = code == ITCH_MARK_GAP ? 4 : code == ITCH_MARK_EOS ? 2 : 0
            k + need > length(w) && break
            v(i) = UInt32(w[k+i]) << 16 | w[k+i+1]
            code == ITCH_MARK_GAP ? push!(ev, (:gap, v(1), v(3))) :
            code == ITCH_MARK_EOS ? push!(ev, (:eos, v(1))) :
            code == ITCH_MARK_FRAMING ? push!(ev, (:framing,)) : push!(ev, (:unknown, h))
            k += need + 1
        else
            n = cld(Int(h), 2)
            k + n > length(w) && break
            b = UInt8[]
            for i in 1:n
                push!(b, w[k+i] >> 8, w[k+i] & 0xff)
            end
            push!(ev, (:msg, b[1:h])); k += n + 1
        end
    end
    return ev, w[k:end]
end

"""TX FIFO words for ouch_soupbin_tx from a 49-byte OUCH 4.2 Enter Order message (shares taken from bytes 16-19)."""
function ouch_order_words(msg::AbstractVector{UInt8})
    length(msg) == OUCH_ENTER_LEN || error("an Enter Order is 49 bytes")
    sh = UInt32(msg[17]) << 24 | UInt32(msg[18]) << 16 | UInt32(msg[19]) << 8 | msg[20]
    b = vcat(msg[1:16], msg[21:49], UInt8[0])
    return vcat(UInt32[sh >> 16, sh & 0xffff], [UInt32(b[i]) << 8 | b[i+1] for i in 1:2:length(b)])
end
const OUCH_RESULTS = Dict(1 => :sent, 2 => :max_shares, 3 => :throttle, 4 => :kill, 5 => :not_enter_order)
