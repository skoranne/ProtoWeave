# Clock-level testbench for the learned protocol engine: the SRAM, the bus (open drain or push-pull), protocol
# traffic generators with a teacher device (I2C target, CAN node, USB low-speed function), end-to-end checks of
# what the master sees, and the host-side training procedure with its small hyper-parameter search.
using Random

include(joinpath(@__DIR__, "lpe.jl"))

const FCLK = 45_454_545.0          # the submission clock (22 ns)

# ------------------------------------------------------------------------------------------------------- chip
mutable struct Chip
    s::Lpe
    mem::Vector{UInt32}            # the two SRAM quarters (512 words)
    md::UInt32
    o::LpeOut
end
Chip() = Chip(lpe_reset(), zeros(UInt32, 512), 0x00000000,
              LpeOut(false, false, false, false, false, false, 0x0000, 0x00000000, 0x0000))

function step!(ch::Chip, a::Bool, b::Bool, tact::Bool, tval::UInt8; hw=false, hreg=0x00, hdata=0x0000)
    s, o = lpe_step(ch.s, LpeIn(a, b, tact, tval, ch.md, hw, UInt8(hreg), UInt16(hdata), ch.s.sl == 0x00))
    k = Int(o.maddr & 0x01ff) + 1
    o.mwe && (ch.mem[k] = o.mdin)
    o.mre && (ch.md = ch.mem[k])
    ch.s = s; ch.o = o
    return o
end
function hwrite!(ch, r, v)                         # the write is registered, then applied
    step!(ch, ch.s.qa, ch.s.qb, false, 0x00; hw=true, hreg=r, hdata=v)
    step!(ch, ch.s.qa, ch.s.qb, false, 0x00)
end
function hread(ch, r)
    _, o = lpe_step(ch.s, LpeIn(ch.s.qa, ch.s.qb, false, 0x00, ch.md, false, UInt8(r), 0x0000, false))
    return o.hrd
end

# ------------------------------------------------------------------------------------------------- waveforms
# A stream: per clock the master's pin levels (for open drain: 0 = the master pulls low), the teacher's drive and
# levels, and check points (clock, pin, expected bus level) plus per-transaction ids for scoring.
mutable struct Stream
    a::Vector{Bool}; b::Vector{Bool}
    tact::Vector{Bool}; tval::Vector{UInt8}
    chk::Vector{Tuple{Int,Int,Bool,Int}}       # (clock, pin 0 = A / 1 = B, expected, transaction)
    usb::Vector{Tuple{Int,Int,Int}}            # USB: (host EOP end clock, expected PID or -1, transaction)
    ntr::Int
    tag::Vector{String}                        # per transaction, for reports
end
Stream() = Stream(Bool[], Bool[], Bool[], UInt8[], Tuple{Int,Int,Bool,Int}[], Tuple{Int,Int,Int}[], 0, String[])
Base.length(w::Stream) = length(w.a)
function hold!(w::Stream, n, a, b; tact=false, tval=0x00)
    for _ in 1:n
        push!(w.a, a); push!(w.b, b); push!(w.tact, tact); push!(w.tval, UInt8(tval))
    end
end

const SYNC_DELAY = 2               # input synchronisers

# Bus model. od: pin A is open drain (wired AND of the master and whoever pulls low); otherwise the responder's
# drive overrides the master (USB: the host does not drive while the function answers).
@inline function bus(od::Bool, ma, mb, da::Bool, va::Bool, db::Bool, vb::Bool)
    od && return (ma & !da, mb)
    return (da ? va : ma, db ? vb : mb)
end

"""Play a stream. mode :teach (the teacher answers; the LPE is in training or idle) or :run (the LPE answers).
Returns the bus levels seen per clock."""
function play!(ch::Chip, w::Stream, mode::Symbol, od::Bool)
    n = length(w)
    A = Vector{Bool}(undef, n); B = Vector{Bool}(undef, n)
    qa = fill(w.a[1], SYNC_DELAY); qb = fill(w.b[1], SYNC_DELAY)
    qt = fill(false, SYNC_DELAY); qv = fill(0x00, SYNC_DELAY)
    for t in 1:n
        if mode == :teach
            ta = w.tact[t]; tv = w.tval[t]
            ba, bb = bus(od, w.a[t], w.b[t], ta && (od ? (tv & 0x01) == 0 : true), (tv & 0x01) != 0,
                         ta && !od, (tv & 0x02) != 0)
        else
            o = ch.o
            ba, bb = bus(od, w.a[t], w.b[t], o.oea, o.outa, o.oeb, o.outb)
        end
        A[t] = ba; B[t] = bb
        # the chip sees the pins (and the teacher wires) through two flip-flops
        sa = qa[1]; sb = qb[1]; st = qt[1]; sv = qv[1]
        qa[1] = qa[2]; qa[2] = ba; qb[1] = qb[2]; qb[2] = bb
        qt[1] = qt[2]; qt[2] = mode == :teach ? w.tact[t] : false; qv[1] = qv[2]
        qv[2] = (ba ? 0x01 : 0x00) | (bb ? 0x02 : 0x00)          # the teacher's levels are what the bus shows
        step!(ch, sa, sb, st, sv)
    end
    return A, B
end

"""Score a run: the set of failed transactions (a check point where the bus differs from what the real device
would have produced)."""
function failures(w::Stream, A, B)
    bad = Set{Int}()
    for (t, p, e, tr) in w.chk
        (p == 0 ? A[t] : B[t]) == e || push!(bad, tr)
    end
    for (te, pid, tr) in w.usb
        usb_check(A, B, te, pid) || push!(bad, tr)
    end
    return bad
end

# --------------------------------------------------------------------------------------------------------- I2C
# 100 kHz, 7-bit target at DEV, reads return RD (a ROM, the same bytes every time).
const I2C_DEV = 0x50
const I2C_RD = UInt8[0xA5, 0x3C, 0x96, 0x0F]

function i2c_txn!(w::Stream, rng, addr, rd::Bool, nbytes)
    tr = (w.ntr += 1); push!(w.tag, string(addr == I2C_DEV ? "dev " : "other ", rd ? "rd" : "wr", nbytes))
    T = round(Int, FCLK / 100_000); H = T ÷ 2; Q = T ÷ 4; D = 20
    hold!(w, 8T, true, true)                              # idle
    hold!(w, H, false, true)                              # START: SDA falls while SCL is high
    sda = false
    # one bit: SCL low (master changes SDA at Q), SCL high; `dev`: the teacher drives `v` instead
    function bitc!(v::Bool, dev::Bool)
        t0 = length(w)
        if dev
            hold!(w, D, sda, false)
            hold!(w, H - D, true, false; tact=true, tval=v ? 0x01 : 0x00)
            hold!(w, H, true, true; tact=true, tval=v ? 0x01 : 0x00)
            sda = true
        else
            hold!(w, Q, sda, false); sda = v
            hold!(w, H - Q, sda, false)
            hold!(w, H, sda, true)
        end
        push!(w.chk, (t0 + H + Q, 0, v, tr))
    end
    function bytec!(x, dev)
        for k in 7:-1:0
            bitc!(((x >> k) & 1) == 1, dev)
        end
    end
    match = addr == I2C_DEV
    bytec!((addr << 1) | (rd ? 1 : 0), false)
    bitc!(!match, match)                                  # address ACK / NACK
    if match
        for k in 1:nbytes
            if rd
                bytec!(I2C_RD[k], true)
                bitc!(k == nbytes, false)                 # master ACK, NACK on the last byte
            else
                bytec!(rand(rng, UInt8), false)
                bitc!(false, true)                        # target ACK
            end
        end
    end
    # STOP: SDA low while SCL low, SCL high, then SDA high
    hold!(w, Q, sda, false); hold!(w, H - Q, false, false)
    hold!(w, Q, false, true); hold!(w, 4T, true, true)
end

function i2c_stream(rng, n; addrs=UInt8[0x50, 0x50, 0x50, 0x21, 0x3C, 0x68, 0x51, 0x48])
    w = Stream()
    for _ in 1:n
        a = rand(rng, addrs)
        i2c_txn!(w, rng, a, rand(rng, Bool), rand(rng, 1:3))
    end
    return w
end

# --------------------------------------------------------------------------------------------------------- CAN
function crc15(bits)
    crc = 0
    for b in bits
        nx = b ⊻ ((crc >> 14) & 1); crc = (crc << 1) & 0x7fff
        nx == 1 && (crc ⊻= 0x4599)
    end
    crc
end
tob(v, n) = [(v >> (n - 1 - k)) & 1 for k in 0:n-1]
function stuff5(bits)
    out = Int[]; run = 0; last = -1
    for b in bits
        push!(out, b); run = b == last ? run + 1 : 1; last = b
        if run == 5
            push!(out, 1 - b); last = 1 - b; run = 1
        end
    end
    out
end

"""One CAN 2.0A frame at `rate` from a transmitter whose clock is off by `ppm`; the teacher ACKs."""
function can_frame!(w::Stream, rng, id, data; rate=500_000, ppm=0.0)
    tr = (w.ntr += 1); push!(w.tag, "dlc$(length(data))")
    Tb = FCLK / rate * (1 + ppm * 1e-6)
    f = vcat([0], tob(id, 11), [0, 0, 0], tob(length(data), 4))
    for x in data; append!(f, tob(x, 8)); end
    f = vcat(f, tob(crc15(f), 15))
    bits = vcat(stuff5(f), [1, 1, 1], fill(1, 7), fill(1, 3))   # CRC delim, ACK slot, ACK delim, EOF, IFS
    ack = length(stuff5(f)) + 2
    t0 = length(w)
    for (k, bt) in enumerate(bits)
        s = t0 + round(Int, (k - 1) * Tb); e = t0 + round(Int, k * Tb)
        n = e - length(w)
        if k == ack
            hold!(w, 6, true, true); hold!(w, n - 6, true, true; tact=true, tval=0x00)
        elseif k == ack + 1
            hold!(w, 6, true, true; tact=true, tval=0x00); hold!(w, n - 6, true, true)
        else
            hold!(w, n, bt == 1, true)
        end
        push!(w.chk, (s + round(Int, 0.75Tb), 0, k == ack ? false : bt == 1, tr))
    end
    hold!(w, round(Int, rand(rng, 0:8) * Tb), true, true)
end

function can_stream(rng, n; dlcs=0:8)
    w = Stream()
    hold!(w, 2000, true, true)
    for k in 1:n
        dlc = dlcs[mod1(k, length(dlcs))]
        can_frame!(w, rng, rand(rng, 0:2047), rand(rng, UInt8, dlc); ppm=rand(rng, -1500:1500))
    end
    return w
end

# --------------------------------------------------------------------------------------------- USB low speed
# Pin A = D+, pin B = D-. Low speed: J = (D+ 0, D- 1), K = (1, 0), SE0 = (0, 0).
const PID = Dict(:OUT => 0xE1, :IN => 0x69, :SETUP => 0x2D, :DATA0 => 0xC3, :ACK => 0xD2, :NAK => 0x5A)
lsb(v, n) = [(v >> k) & 1 for k in 0:n-1]
function crc5(bits)
    c = 0x1f
    for b in bits
        fb = (c & 1) ⊻ b; c >>= 1; fb == 1 && (c ⊻= 0x14)
    end
    c ⊻ 0x1f
end
function crc16(bits)
    c = 0xffff
    for b in bits
        fb = (c & 1) ⊻ b; c >>= 1; fb == 1 && (c ⊻= 0xA001)
    end
    c ⊻ 0xffff
end
"""Line symbols (0 J, 1 K, 2 SE0) of one packet: SYNC, PID, payload, stuffing, NRZI, EOP."""
function usb_packet(pid, payload=Int[])
    bits = vcat(lsb(0x80, 8), lsb(pid, 8), payload)
    st = Int[]; ones = 0
    for b in bits
        push!(st, b); ones = b == 1 ? ones + 1 : 0
        if ones == 6
            push!(st, 0); ones = 0
        end
    end
    sy = Int[]; lv = 0
    for b in st
        b == 0 && (lv = 1 - lv); push!(sy, lv)
    end
    return vcat(sy, [2, 2, 0])
end
usb_token(pid, addr, ep) = usb_packet(pid, vcat(lsb(addr, 7), lsb(ep, 4), lsb(crc5(vcat(lsb(addr, 7), lsb(ep, 4))), 5)))
function usb_data(pid, bytes)
    b = reduce(vcat, [lsb(x, 8) for x in bytes]; init=Int[])
    usb_packet(pid, vcat(b, lsb(crc16(b), 16)))
end
lev(s) = s == 0 ? (false, true) : s == 1 ? (true, false) : (false, false)

const USB_TB = FCLK / 1_500_000
"""Symbols from the host (teacher=false) or the function (teacher=true) at bit time Tb."""
function usb_syms!(w::Stream, syms, Tb; teacher=false)
    t0 = length(w)
    for (k, s) in enumerate(syms)
        n = t0 + round(Int, k * Tb) - length(w)
        a, b = lev(s)
        if teacher
            hold!(w, n, false, true; tact=true, tval=(a ? 0x01 : 0x00) | (b ? 0x02 : 0x00))
        else
            hold!(w, n, a, b)
        end
    end
    return length(w)
end
idleJ!(w, nbits, Tb) = hold!(w, round(Int, nbits * Tb), false, true)

function usb_txn!(w::Stream, rng, kind)
    tr = (w.ntr += 1); push!(w.tag, string(kind))
    Tb = USB_TB * (1 + rand(rng, -1000:1000) * 1e-6)
    Td = USB_TB                                           # the function's clock
    idleJ!(w, 30, Tb)
    if kind == :IN
        te = usb_syms!(w, usb_token(PID[:IN], 3, rand(rng, 0:1)), Tb)
        idleJ!(w, 3, Td); usb_syms!(w, usb_packet(PID[:NAK]), Td; teacher=true)
        push!(w.usb, (te, PID[:NAK], tr))
    else
        tok = kind == :SETUP ? :SETUP : :OUT
        te = usb_syms!(w, usb_token(PID[tok], 3, kind == :SETUP ? 0 : rand(rng, 0:1)), Tb)
        push!(w.usb, (te, -1, tr))                        # no answer to the token
        idleJ!(w, 4, Tb)
        nb = kind == :SETUP ? 8 : rand(rng, 0:8)
        te = usb_syms!(w, usb_data(PID[:DATA0], rand(rng, UInt8, nb)), Tb)
        idleJ!(w, 3, Td); usb_syms!(w, usb_packet(PID[:ACK]), Td; teacher=true)
        push!(w.usb, (te, PID[:ACK], tr))
    end
    idleJ!(w, 30, Tb)
end
usb_stream(rng, n) = (w = Stream(); for _ in 1:n; usb_txn!(w, rng, rand(rng, [:IN, :OUT, :OUT, :SETUP])); end; w)

"""What the host sees after its packet ending at clock te: a packet must start (J -> K) within 7.5 bit times, and
decode (sampled at bit centres, resynchronised on transitions) to SYNC + `pid` + EOP. pid = -1: nothing may come
before the host's next packet (3 bit times)."""
function usb_check(A, B, te, pid)
    Tb = USB_TB; n = length(A)
    sym(t) = A[t] ? 1 : B[t] ? 0 : 2
    lim = min(n, te + round(Int, (pid < 0 ? 3 : 7.5) * Tb))
    t = te + 1
    while t <= lim && sym(t) != 1
        t += 1
    end
    pid < 0 && return t > lim
    t > lim && return false
    lvls = Int[]; cur = t + Tb / 2
    while cur < n && length(lvls) < 40
        s = sym(round(Int, cur)); push!(lvls, s)
        s == 2 && break
        # next transition inside the next bit: resynchronise
        nx = cur + Tb; e = 0
        for u in round(Int, cur)+1:min(n, round(Int, cur + Tb))
            if sym(u) != s
                e = u; break
            end
        end
        cur = e > 0 ? e + Tb / 2 : nx
    end
    isempty(lvls) || lvls[end] == 2 || return false
    bits = Int[]; prev = 0; ones = 0
    for s in lvls[1:end-1]
        bt = s == prev ? 1 : 0; prev = s
        if ones == 6
            ones = 0; continue                            # stuffed zero
        end
        push!(bits, bt); ones = bt == 1 ? ones + 1 : 0
    end
    length(bits) >= 16 || return false
    bits[1:8] == lsb(0x80, 8) || return false
    return sum(bits[9+k] << k for k in 0:7) == pid
end

# ------------------------------------------------------------------------------------------- host procedure
struct Hyper
    K::Int; posk::Bool; t0first::Bool; stuff::Int; field::Int   # field = -1 off, else the destuffed start
end
Base.show(io::IO, h::Hyper) = print(io, "K=$(h.K) pos=$(Int(h.posk)) T0first=$(Int(h.t0first)) stuff=$(h.stuff) ",
                                    h.field < 0 ? "field=off" : "field=$(h.field)..$(h.field+3)")

"""Train the chip on `train` (timing, sync, then the table with hyper-parameters h) and return the trained chip."""
function train_chip(base::UInt16, idle, train::Stream, h::Hyper; od, timing=nothing)
    ch = Chip()
    cfg = base | UInt16(h.K) | (h.posk ? 0x0020 : 0x0000) | (h.t0first ? 0x0040 : 0x0000) |
          (h.field >= 0 ? 0x0400 : 0x0000)
    hwrite!(ch, 0x01, cfg); hwrite!(ch, 0x03, idle)
    hwrite!(ch, 0x02, UInt16(h.stuff) | (UInt16(max(h.field, 0)) << 8))
    if timing === nothing
        hwrite!(ch, 0x00, 0x01); play!(ch, train, :teach, od)          # mode 1: slot period
        hwrite!(ch, 0x00, 0x02); play!(ch, train, :teach, od)          # mode 2: sync pattern
    else
        hwrite!(ch, 0x04, timing[1]); hwrite!(ch, 0x05, timing[2]); hwrite!(ch, 0x06, timing[3])
        ch.s = Lpe(ch.s.mode, ch.s.cfg, ch.s.stuff, ch.s.foff, ch.s.idle, ch.s.per, ch.s.syncw, ch.s.syncm,
                   timing[4], ch.s.entries, ch.s.conflicts, ch.s.misses, ch.s.qa, ch.s.qb, ch.s.ta, ch.s.tb,
                   ch.s.pa, ch.s.pb, ch.s.pacc, ch.s.pn, ch.s.act, ch.s.c, ch.s.sym, ch.s.eq, ch.s.pos, ch.s.posd, ch.s.field,
                   ch.s.hist, ch.s.nsym, ch.s.armed, ch.s.rsp, ch.s.rpos, ch.s.skey, ch.s.k1, ch.s.k0, ch.s.kv, ch.s.cur,
                   ch.s.nxt, ch.s.ms, ch.s.mtr, ch.s.mk1, ch.s.mk0, ch.s.e1, ch.s.mw, ch.s.sl, ch.s.clr,
                   ch.s.smpd, ch.s.tgq, ch.s.stq, ch.s.hw, ch.s.hwr, ch.s.hwd, ch.s.pins)
    end
    hwrite!(ch, 0x00, 0x05)                                            # clear the tables
    while ch.s.mode == 0x05
        step!(ch, true, true, false, 0x00)
    end
    hwrite!(ch, 0x07, 0x0000)
    for _ in 1:3                                                       # mode 3: learn the tables (3 passes)
        hwrite!(ch, 0x00, 0x03); play!(ch, train, :teach, od)
    end
    return ch
end
timing_of(ch) = (ch.s.per, ch.s.syncw, ch.s.syncm, ch.s.nfr)

function evaluate(ch::Chip, w::Stream; od)
    hwrite!(ch, 0x00, 0x04)
    A, B = play!(ch, w, :run, od)
    hwrite!(ch, 0x00, 0x00)
    return failures(w, A, B)
end

"""Hyper-parameter search on the host: coordinate descent (the history length K with "position in the key" as one
coordinate, then the field, the table order and the stuffing rule; from the second round also K and the field
together), started once per stuffing rule. Score: failed
validation transactions, then table entries (the smaller table generalises better)."""
function search(base, idle, train, val; od, twopin, log=stdout)
    t = timing_of(train_chip(base, idle, train, Hyper(0, false, false, 0, -1); od=od))
    memo = Dict{Hyper,Tuple{Int,Int}}()
    score(h) = get!(memo, h) do
        ch = train_chip(base, idle, train, h; od=od, timing=t)
        (length(evaluate(ch, val; od=od)), Int(ch.s.entries))
    end
    opts = [h -> [Hyper(k, p, h.t0first, h.stuff, h.field) for k in (0, 2, 4, 6, 8, 12, 16) for p in (false, true)],
            h -> [Hyper(h.K, h.posk, h.t0first, h.stuff, f) for f in -1:24],
            h -> [Hyper(h.K, h.posk, f, h.stuff, h.field) for f in (false, true)],
            h -> [Hyper(h.K, h.posk, h.t0first, s, h.field) for s in (0, 5, 7)]]
    # when stuck: K and the field together (the field can help only with the right history, and the reverse)
    joint = h -> [Hyper(k, h.posk, h.t0first, h.stuff, f) for k in (0, 2, 4, 6, 8, 12, 16) for f in -1:24]
    hb = Hyper(0, false, false, 0, -1); best = score(hb)
    for st in (0, 5, 7)
        h = Hyper(0, false, false, st, -1); cur = score(h)
        for round in 1:4
            improved = false
            for o in (round == 1 ? opts : vcat(opts, [joint])), c in o(h)
                sc = score(c)
                if sc < cur
                    cur = sc; h = c; improved = true
                end
            end
            cur[1] == 0 && break
            improved || round > 1 || continue
            improved || break
        end
        if cur < best
            best = cur; hb = h
        end
        best[1] == 0 && break
    end
    println(log, "  search: $(length(memo)) candidates, best $hb (validation failures $(best[1]), entries $(best[2]))")
    return hb, t
end
