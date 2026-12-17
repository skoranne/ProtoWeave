# Learned protocol engine (LPE): a responder that learns a protocol from examples, written in JuliaXLS style (one
# pure function `lpe_step(s::Lpe, i::LpeIn) -> (Lpe, LpeOut)`, fixed-width types, no allocation), so the same code
# is the cycle-accurate model and the hardware (jx/learn/build_lpe.jl compiles it to Verilog).
#
# Idea. Many "device side" protocol behaviours are a function of where we are in the frame and what was just seen:
# an I2C target ACKs its address and every written byte, a CAN node drives the ACK slot, a USB function answers a
# DATA packet with ACK and an IN token with NAK. The engine cuts the bus into slots (symbols), keeps a few features
# of the history, and learns a table  context -> what to drive in the next slot  from training traffic in which a
# teacher device does the responding. In run mode it looks the table up and drives the bus itself.
#
# What the chip learns by itself, in hardware:
#   mode 1  the slot period: the shortest interval between edges, then the mean of blocks of 16 one-slot
#           intervals, which is the period in 1/16 clock with no divider (per pin; the host picks the clock pin);
#   mode 2  a sync pattern: the first 8 symbols of every frame, kept only if all frames agree (USB SYNC; CAN and I2C
#           have none). A match starts a segment (positions restart) only at the frame start or after a symbol that
#           never occurs in the pattern (USB: SE0, the end of a packet), so data that looks like SYNC does not;
#   mode 3  the response table: for every slot, (context of the previous slot) -> (teacher drives?, levels).
#           A context seen with two different answers is marked as a conflict and gives no answer.
# What the host chooses (a small search, scored on held-out examples; see lpe_sim.jl): the bit-stuffing run
# length, the position of a 4-bit header field (CAN DLC, USB PID), the history window and the table priority.
#
# Features of a slot (sampled in the middle of the slot; slots restart at every edge, so the clock is recovered):
#   sym    the pin levels (1 or 2 pins)                    hist  the last 16 symbols
#   eq     symbols since the last change                   pos   symbols since the frame / segment start
#   posd   the same without stuff symbols                  field 4 levels of pin A at destuffed positions foff..+3
#   rsp / rpos / skey  while driving: slots since the response started and the context that started it
# Tables, in two SRAM quarters of stopped state machines (512 words of 32 bits):
#   T0 (words 256-511) every slot, direct index (field, posd), 2048 nibbles: 0 empty, 01xx conflict, 1avv learned
#                      (a = drive, vv = levels: bit 0 pin A, bit 1 pin B). Looked up first.
#   T1 (words 0-255)   the exceptions to T0: a 20-bit hash of the context (or of skey, rpos while responding),
#                      2-way set associative (256 sets, a word holds both ways), 16-bit entries [15] valid
#                      [14] conflict [13:12] levels [11:0] tag. A drive is stored only where T0 (after this slot)
#                      would not predict it; a slot that contradicts an entry turns it into a conflict. Training is
#                      run three times, so that drives T0 got wrong before it saw its conflict, and "no drive" slots
#                      seen before the drive, are learned too.
# Prediction: the first table (T1, or T0 when cfg[6]) with a usable entry; none -> do not drive.

struct Lpe
    mode::UInt8        # 0 idle, 1 learn timing, 2 learn sync, 3 learn table, 4 run, 5 clear the tables
    cfg::UInt16        # [4:0] K history symbols (0-16), [5] pos in the context key, [6] T0 before T1, [7] pin B
                       # used, [8] clock from pin B only, [9] open drain (drive = pull pin A low), [10] field on,
                       # [12:11] first SRAM quarter (the tables use this one and the next)
    stuff::UInt8       # a symbol after this many equal ones is a stuff symbol (0 = no stuffing)
    foff::UInt8        # field start (destuffed position)
    idle::UInt8        # this many equal symbols end a frame
    per::UInt16        # slot period, 1/16 clock
    syncw::UInt16      # learned frame start: 8 symbols, 2 bits each
    syncm::UInt16      # bits of syncw that agreed in every frame
    nfr::UInt8         # frames seen while learning the sync pattern
    entries::UInt16    # table entries written (training)
    conflicts::UInt16  # entries that became conflicts
    misses::UInt16     # slots whose table work had not finished when the next slot came
    qa::Bool           # pin levels at the previous clock (edge detection)
    qb::Bool
    ta::UInt16         # clocks since the last edge of pin A / B
    tb::UInt16
    pa::UInt16         # shortest edge interval seen on pin A / B
    pb::UInt16
    pacc::UInt16       # sum of the last one-slot intervals (16 of them = the period in 1/16 clock)
    pn::UInt8
    act::Bool          # in a frame
    c::UInt16          # time within the slot, 1/16 clock (0 = slot boundary, per/2 = sample point)
    sym::UInt8         # last symbol
    eq::UInt8          # equal symbols up to and including the last one
    pos::UInt8         # position of the last symbol in the segment (0xff: the next symbol is 0)
    posd::UInt8        # the same, stuff symbols not counted
    field::UInt8
    hist::UInt32       # last 16 symbols, newest in bits [1:0]
    nsym::UInt8        # symbols in this frame (saturates at 8; sync learning)
    armed::Bool        # a sync match may start a segment
    rsp::Bool          # the slot being sampled is driven (by the teacher in training, by us in run mode)
    rpos::UInt8        # driven slots so far in this response
    skey::UInt16       # the context key that started the response (low 16 bits)
    k1::UInt32         # keys computed at the last sample (they predict the slot after it); T1 key 20 bits
    k0::UInt16
    kv::Bool
    cur::UInt8         # output being driven: [2] drive, [1:0] levels
    nxt::UInt8         # predicted output for the next slot (applied at the slot boundary)
    ms::UInt8          # table sequencer state
    mtr::UInt8         # training target nibble
    mk1::UInt32
    mk0::UInt16
    e1::UInt8          # T0 nibble (after training)
    mw::UInt32         # word being modified
    sl::UInt8          # SRAM access slot (one clock in four is ours)
    clr::UInt16        # clear pointer
    smpd::Bool         # a slot was sampled last clock (the keys are computed now)
    tgq::UInt8         # the teacher in that slot (1avv)
    stq::Bool          # that slot was a stuff slot
    hw::Bool           # registered host write
    hwr::UInt8
    hwd::UInt16
    pins::UInt16       # chip integration: [4:0] pin A, [9:5] pin B, [14:10] teacher-drives pin (pin space 0-31)
end

lpe_reset() = Lpe(0x00, 0x0000, 0x00, 0x00, 0x08, 0x0000, 0x0000, 0x0000, 0x00, 0x0000, 0x0000, 0x0000,
                  true, true, 0x0000, 0x0000, 0xffff, 0xffff, 0x0000, 0x00, false, 0x0000, 0x00, 0x00, 0x00, 0x00, 0x00,
                  0x00000000, 0x00, false, false, 0x00, 0x0000, 0x00000000, 0x0000, false, 0x00, 0x00, 0x00, 0x00,
                  0x00000000, 0x0000, 0x00, 0x00000000, 0x00, 0x0000, false, 0x00, false, false, 0x00, 0x0000,
                  0x0000)

struct LpeIn
    a::Bool            # bus pin A (synchronised)
    b::Bool            # bus pin B
    tact::Bool         # teacher drives the bus now (training)
    tval::UInt8        # teacher levels [1:0]
    m::UInt32          # SRAM read data (read issued last clock)
    hw::Bool           # host register write
    hreg::UInt8
    hdata::UInt16
    g::Bool            # the SRAM access requested by the state (lpe_req) is granted this clock
end

struct LpeOut
    oea::Bool          # pin A output enable / level
    outa::Bool
    oeb::Bool
    outb::Bool
    mre::Bool          # SRAM port
    mwe::Bool
    maddr::UInt16      # 10 bits: quarter << 8 | word
    mdin::UInt32
    hrd::UInt16        # host read data for register hreg
end

@inline lbit(x::UInt16, k) = ((x >> k) & 0x0001) != 0x0000
@inline sat8(x::UInt8, m::UInt8) = x >= m ? m : x + 0x01
@inline function hmask(k::UInt8)                 # history mask: the newest k symbols (2 bits each)
    m = 0x00000000
    for j in 0:15
        m = UInt8(j) < k ? m | (UInt32(3) << (2 * j)) : m
    end
    return m
end
@inline fold20(x::UInt32) = (x ⊻ (x >> 20)) & 0x000fffff
@inline mix32(x::UInt32) = x ⊻ ((x << 7) | (x >> 25)) ⊻ ((x << 19) | (x >> 13))
@inline nib(w::UInt32, k::UInt16) = UInt8((w >> ((k & 0x0007) << 2)) & 0x0000000f)
@inline function setnib(w::UInt32, k::UInt16, v::UInt8)
    sh = (k & 0x0007) << 2
    return (w & ~(0x0000000f << sh)) | (UInt32(v & 0x0f) << sh)
end
@inline function train_nib(n::UInt8, t::UInt8)    # t = 1avv
    return n == 0x00 ? t : ((n & 0x08) != 0x00 && n != t) ? 0x04 : n
end

function lpe_step(s::Lpe, i::LpeIn)
    cfg = s.cfg
    K = UInt8(cfg & 0x001f)
    useb = lbit(cfg, 7); clkb = lbit(cfg, 8); od = lbit(cfg, 9); fen = lbit(cfg, 10)
    qbase = UInt16((cfg >> 11) & 0x0003)
    b = useb && i.b
    pins = s.pins
    mode = s.mode; per = s.per; syncw = s.syncw; syncm = s.syncm; nfr = s.nfr
    entries = s.entries; conflicts = s.conflicts; misses = s.misses
    stuff = s.stuff; foff = s.foff; idle = s.idle
    clr = s.clr; ms = s.ms

    # ---- host registers ----
    # a host write is registered first and takes effect a clock later
    hr = i.hreg & 0x0f
    wr = s.hwr & 0x0f
    newmode = s.hw && wr == 0x00
    if s.hw
        if wr == 0x00
            mode = UInt8(s.hwd & 0x0007)
        elseif wr == 0x01
            cfg = s.hwd
        elseif wr == 0x02
            stuff = UInt8(s.hwd & 0x00ff); foff = UInt8(s.hwd >> 8)
        elseif wr == 0x03
            idle = UInt8(s.hwd & 0x00ff)
        elseif wr == 0x04
            per = s.hwd
        elseif wr == 0x05
            syncw = s.hwd
        elseif wr == 0x06
            syncm = s.hwd
        elseif wr == 0x07
            entries = 0x0000; conflicts = 0x0000; misses = 0x0000
        elseif wr == 0x0a
            nfr = UInt8(s.hwd & 0x00ff)
        elseif wr == 0x0b
            pins = s.hwd
        end
    end

    # ---- edges and timing ----
    driving = mode == 0x04 ? (s.cur & 0x04) != 0x00 : (mode == 0x03 && i.tact)
    ea = i.a != s.qa
    eb = b != s.qb
    ta = ea ? 0x0000 : (s.ta >= 0xfffe ? s.ta : s.ta + 0x0001)
    tb = eb ? 0x0000 : (s.tb >= 0xfffe ? s.tb : s.tb + 0x0001)
    pa = s.pa; pb = s.pb; pacc = s.pacc; pn = s.pn
    if newmode && mode == 0x01                           # the first edge after this only starts the count
        pa = 0xffff; pb = 0xffff; ta = 0xffff; tb = 0xffff; per = 0x0000; pacc = 0x0000; pn = 0x00
    elseif !newmode && s.mode == 0x01                     # = `mode == 0x01` here (no new mode); from registers
        da = s.ta + 0x0001; db = s.tb + 0x0001             # clocks since the previous edge
        pa = (ea && da >= 0x0004 && da < pa) ? da : pa
        pb = (eb && db >= 0x0004 && db < pb) ? db : pb
        mn = clkb ? pb : (useb && pb < pa ? pb : pa)
        # sum 16 intervals of about one slot (shortest .. 1.5 x shortest): the sum is the period in 1/16 clock
        ue = clkb ? eb : (ea || eb)
        d = clkb ? db : (ea ? da : db)
        # timing: both sums from registers, the late edge selects (`d` depends on the pin muxes behind ea / eb)
        sa = pacc + da; sb = pacc + db
        sum = clkb ? sb : (ea ? sa : sb)
        if ue && mn != 0xffff && d >= mn && d < mn + (mn >> 1) && d < 0x0fff
            per = pn == 0x0f ? sum : per
            pacc = pn == 0x0f ? 0x0000 : sum
            pn = (pn + 0x01) & 0x0f
        end
    end
    # edges that resynchronise the slots: in run mode not on a pin we drive
    eav = ea && !(driving && mode == 0x04 && !clkb)
    ebv = eb && !(driving && mode == 0x04 && useb && !od)
    rs = clkb ? ebv : (eav || ebv)

    # ---- slots ----
    act = s.act; c = s.c; sym = s.sym; eq = s.eq; pos = s.pos; posd = s.posd; field = s.field; hist = s.hist
    nsym = s.nsym; armed = s.armed; rsp = s.rsp; rpos = s.rpos; skey = s.skey; k1 = s.k1; k0 = s.k0; kv = s.kv
    cur = s.cur; nxt = s.nxt; mtr = s.mtr; mk1 = s.mk1; mk0 = s.mk0
    slotting = mode == 0x02 || mode == 0x03 || mode == 0x04
    if newmode
        act = false; kv = false; rsp = false; cur = 0x00; nxt = 0x00
        nfr = mode == 0x02 ? 0x00 : nfr
        clr = 0x0000
        ms = mode == 0x05 ? 0x07 : 0x00
    end
    smp = false; tgq = s.tgq; stq = s.stq
    if slotting && !newmode
        if !act
            if ea || eb                                  # a frame starts
                act = true; c = 0x0000
                sym = (s.qa ? 0x01 : 0x00) | (s.qb ? 0x02 : 0x00)
                eq = 0x00; pos = 0xff; posd = 0xff; field = 0x00; nsym = 0x00; armed = true
                rsp = false; kv = false; cur = 0x00; nxt = 0x00
            end
        else
            nc = c + 0x0010
            wrap = nc >= s.per                           # the registered period (a host write takes a clock)
            half = s.per >> 1
            smp = !rs && !wrap && c < half && nc >= half
            c = rs ? 0x0000 : (wrap ? nc - s.per : nc)
            if (rs || wrap) && mode == 0x04
                cur = nxt                                # slot boundary: drive the prediction
            end
        end
    end
    if smp
        sn = (i.a ? 0x01 : 0x00) | (b ? 0x02 : 0x00)
        chg = sn != sym
        isstuff = stuff != 0x00 && eq >= stuff
        eq = chg ? 0x01 : sat8(eq, 0x3f)
        pos = pos == 0xff ? 0x00 : sat8(pos, 0x7f)
        posd = isstuff ? posd : (posd == 0xff ? 0x00 : sat8(posd, 0x7f))
        if fen && !isstuff && posd >= foff && posd < foff + 0x04
            field = ((field << 1) | (i.a ? 0x01 : 0x00)) & 0x0f
        end
        hist = (hist << 2) | UInt32(sn)
        sym = sn
        nsym = sat8(nsym, 0x08)
        # sync learning: the first 8 symbols of every frame
        if mode == 0x02 && nsym == 0x08 && s.nsym == 0x07
            fw = UInt16(hist & 0x0000ffff)
            syncm = nfr == 0x00 ? 0xffff : syncm & ~(syncw ⊻ fw)
            syncw = nfr == 0x00 ? fw : syncw
            nfr = sat8(nfr, 0xff)
        end
        syncen = syncm == 0xffff && nfr >= 0x02
        alpha = 0x00                                     # symbols that occur in the sync pattern
        for j in 0:7
            alpha = alpha | (0x01 << UInt8((syncw >> (2 * j)) & 0x0003))
        end
        armed = armed || (alpha & (0x01 << sn)) == 0x00
        if syncen && armed && UInt16(hist & 0x0000ffff) == syncw   # segment start: the next symbol is position 0
            pos = 0xff; posd = 0xff; field = 0x00; armed = false
        end
        tgq = i.tact ? (0x0c | (i.tval & 0x03)) : 0x08  # what the teacher does in this slot
        stq = isstuff
        if idle != 0x00 && eq >= idle                    # the frame ends
            act = false; kv = false; rsp = false; cur = 0x00; nxt = 0x00
            if mode == 0x02
                nsym = 0x00
            end
        end
    end
    smpd = smp && act

    # ---- keys, one clock after the sample (from the registered slot state) ----
    if s.smpd && act
        isstuff = s.stq
        # who drives this slot
        drv = mode == 0x03 ? (s.tgq & 0x04) != 0x00 : (cur & 0x04) != 0x00
        if drv
            skey = rsp ? skey : UInt16(k1 & 0x0000ffff)
            rpos = rsp ? sat8(rpos, 0x7f) : 0x00
        end
        rsp = drv
        # keys for the next slot
        ctx = (hist & hmask(K)) ⊻ mix32(UInt32(eq & 0x0f) | (UInt32(field) << 4) |
                                         (lbit(cfg, 5) ? UInt32(pos) << 8 : 0x00000000) | 0x00100000)
        n1 = rsp ? fold20(mix32((UInt32(skey) << 8) | UInt32(rpos) | 0x80000000)) : fold20(ctx)
        # T0: a stuff slot has no position of its own (a bit that only looks stuffed, such as CAN's ACK after a
        # CRC ending in four recessive bits, must not share the key of the slot before it)
        n0 = (UInt16(field & 0x0f) << 7) | (isstuff ? 0x007f : UInt16(posd & 0x7f))
        tgt = s.tgq
        if mode == 0x03
            if kv                                        # train: (context of the last slot) -> this slot
                if ms != 0x00
                    misses = misses == 0xffff ? misses : misses + 0x0001
                else
                    ms = 0x01; mk1 = k1; mk0 = k0; mtr = tgt
                end
            end
        elseif mode == 0x04
            if ms != 0x00
                misses = misses == 0xffff ? misses : misses + 0x0001
            else
                ms = 0x01; mk1 = n1; mk0 = n0
            end
        end
        k1 = n1; k0 = n0; kv = true
    end

    # ---- table sequencer (the SRAM is ours when sl == 0) ----
    free = i.g
    mre = false; mwe = false; maddr = 0x0000; mdin = 0x00000000
    e1 = s.e1; mw = s.mw
    train = mode == 0x03
    t1set = UInt16(mk1 & 0x000000ff)
    t0addr = 0x0100 | (mk0 >> 3)
    if ms == 0x01 && free                                # T0 first: T1 only learns where T0 is wrong
        mre = true; maddr = t0addr; ms = 0x02
    elseif ms == 0x02
        n = nib(i.m, mk0)
        nn = train_nib(n, mtr)
        mw = setnib(i.m, mk0, nn)
        e1 = train ? nn : n                              # T0 as it stands after this slot
        if train && nn != n
            entries = n == 0x00 ? entries + 0x0001 : entries
            conflicts = nn == 0x04 ? conflicts + 0x0001 : conflicts
            ms = 0x03
        else
            ms = 0x04
        end
    elseif ms == 0x03 && free
        mwe = true; maddr = t0addr; mdin = mw; ms = 0x04
    elseif ms == 0x04 && free
        mre = true; maddr = t1set; ms = 0x05
    elseif ms == 0x05
        tag = UInt16((mk1 >> 8) & 0x00000fff)
        w0 = UInt16(i.m & 0x0000ffff); w1 = UInt16(i.m >> 16)
        m0 = lbit(w0, 15) && (w0 & 0x0fff) == tag
        m1 = lbit(w1, 15) && (w1 & 0x0fff) == tag
        wm = m0 ? w0 : w1
        hit = m0 || m1
        p1 = (hit && !lbit(wm, 14)) ? (0x0c | UInt8((wm >> 12) & 0x0003)) : 0x00
        tact = (mtr & 0x04) != 0x00
        tv = UInt16(mtr & 0x03)
        t0ok = (e1 & 0x08) != 0x00 && (e1 & 0x07) == (mtr & 0x07)
        # training: a drive that T0 gets wrong is stored; a slot that contradicts an entry makes it a conflict
        mkc = hit && !lbit(wm, 14) && (!tact || ((wm >> 12) & 0x0003) != tv)
        nw = mkc ? (wm | 0x4000) : (0x8000 | (tv << 12) | tag)
        ins = tact && !t0ok && !hit && (!lbit(w0, 15) || !lbit(w1, 15))
        lost = tact && !t0ok && !hit && lbit(w0, 15) && lbit(w1, 15)
        put0 = (mkc && m0) || (ins && !lbit(w0, 15))
        mw = put0 ? ((i.m & 0xffff0000) | UInt32(nw)) : ((i.m & 0x0000ffff) | (UInt32(nw) << 16))
        if train
            entries = ins ? entries + 0x0001 : entries
            conflicts = (mkc || lost) ? conflicts + 0x0001 : conflicts
            ms = (mkc || ins) ? 0x06 : 0x00
        else
            u1 = p1 != 0x00; u0 = (e1 & 0x08) != 0x00
            t0first = lbit(cfg, 6)
            pick = t0first ? (u0 ? e1 : (u1 ? p1 : 0x00)) : (u1 ? p1 : (u0 ? e1 : 0x00))
            nxt = act ? (pick & 0x07) : 0x00
            ms = 0x00
        end
    elseif ms == 0x06 && free
        mwe = true; maddr = t1set; mdin = mw; ms = 0x00
    elseif ms == 0x07 && free                            # clear both tables
        mwe = true; maddr = clr; mdin = 0x00000000
        clr = clr + 0x0001
        if clr == 0x0200
            ms = 0x00; mode = 0x00
        end
    end
    maddr = (qbase << 8) + (maddr & 0x01ff)

    # ---- outputs ----
    drive = mode == 0x04 && (cur & 0x04) != 0x00
    va = (cur & 0x01) != 0x00; vb = (cur & 0x02) != 0x00
    oea = od ? (drive && !va) : drive
    outa = od ? false : va
    oeb = drive && useb && !od
    outb = vb
    hrd = lpe_read(s, hr)

    ns = Lpe(mode, cfg, stuff, foff, idle, per, syncw, syncm, nfr, entries, conflicts, misses,
             i.a, b, ta, tb, pa, pb, pacc, pn, act, c, sym, eq, pos, posd, field, hist, nsym, armed, rsp, rpos, skey, k1, k0, kv,
             cur, nxt, ms, mtr, mk1, mk0, e1, mw, (s.sl + 0x01) & 0x03, clr, smpd, tgq, stq, i.hw, i.hreg, i.hdata,
             pins)
    return ns, LpeOut(oea, outa, oeb, outb, mre, mwe, maddr, mdin, hrd)
end

# Host register read (from the registered state).
@inline function lpe_read(s::Lpe, hr::UInt8)
    return hr == 0x00 ? (UInt16(s.mode) | (s.act ? 0x0010 : 0x0000) | (s.rsp ? 0x0020 : 0x0000)) :
           hr == 0x01 ? s.cfg : hr == 0x02 ? (UInt16(s.stuff) | (UInt16(s.foff) << 8)) : hr == 0x03 ? UInt16(s.idle) :
           hr == 0x04 ? s.per : hr == 0x05 ? s.syncw : hr == 0x06 ? s.syncm : hr == 0x07 ? s.entries :
           hr == 0x08 ? s.conflicts : hr == 0x09 ? s.misses : hr == 0x0b ? s.pins : UInt16(s.nfr)
end

# The SRAM access the sequencer wants this clock, from the registered state: (valid, 10-bit address, write, data).
@inline function lpe_req(s::Lpe)
    qb = UInt16((s.cfg >> 11) & 0x0003) << 8
    t0 = qb + (0x0100 | (s.mk0 >> 3))
    t1 = qb + UInt16(s.mk1 & 0x000000ff)
    v = s.ms == 0x01 || s.ms == 0x03 || s.ms == 0x04 || s.ms == 0x06 || s.ms == 0x07
    a = (s.ms == 0x01 || s.ms == 0x03) ? t0 : (s.ms == 0x07 ? qb + (s.clr & 0x01ff) : t1)
    return v, a & 0x03ff, s.ms == 0x03 || s.ms == 0x06 || s.ms == 0x07, s.ms == 0x07 ? 0x00000000 : s.mw
end

# Pin drive from the registered state: (A enable, A level, B enable, B level).
@inline function lpe_drive(s::Lpe)
    drive = s.mode == 0x04 && (s.cur & 0x04) != 0x00
    od = ((s.cfg >> 9) & 0x0001) != 0x0000; useb = ((s.cfg >> 7) & 0x0001) != 0x0000
    va = (s.cur & 0x01) != 0x00
    return od ? (drive && !va) : drive, od ? false : va, drive && useb && !od, (s.cur & 0x02) != 0x00
end
