# Coprocessors beside the ring (included by pw_core.jl): both work on words of the program SRAM in the quarters of
# stopped state machines, in the fetch slots the fast lane leaves free (one access per stopped quarter every 4 clocks).
#
# HE (linear homomorphic encryption): acc[j] = acc[j] + w * src[j] (mod 2^32) over n words. With LWE ciphertexts
#   (a_0 .. a_{n-1}, b) mod q = 2^32 this adds ciphertexts and multiplies them by plaintext weights without the key:
#   encrypted sums, weighted sums, positions. It does not multiply two ciphertexts (that would need relinearisation
#   or bootstrapping keys of megabytes). The multiply is shift-add, 2 bits a clock (16 clocks a word, overlapped with
#   the SRAM reads).
#
# FIX (Financial Information eXchange, tag=value): a byte engine over a message buffer (bytes LSB first in words, as
#   the lane stores them).
#   parse:    BodyLength (9), CheckSum (10: sum of the bytes up to the SOH before "10=" mod 256), MsgType (35),
#             MsgSeqNum (34) against the expected inbound number, and one host-chosen tag (offset, length, decimal
#             value, and its first 16 bytes kept for an echo). Can start by itself at the end of each lane frame.
#   finalize: a template message without its trailer gets its BodyLength digits (a fixed-width, zero-padded
#             placeholder after "9="), its MsgSeqNum digits (placeholder after "34=", from a BCD counter that then
#             counts up), optionally the kept tag value and SOH, then "10=ddd" SOH, and optionally the lane sends it.
#   auto-reply: a parsed message that is complete, with correct body length and checksum, and of a chosen MsgType
#             (e.g. "1", TestRequest) finalizes the template (e.g. a Heartbeat ending in "112=") with the kept value
#             (the TestReqID) appended, and sends it.

struct Cop
    # ---- HE ----
    hacc::UInt16       # accumulator start word
    hsrc::UInt16       # source start word
    hw::UInt32         # weight
    hst::UInt8         # 0 idle, 1 read src, 2 src arrives, 3 read acc, 4 acc arrives, 5 wait for the product, 6 write
    hn::UInt16         # words left
    hap::UInt16        # accumulator pointer
    hsp::UInt16        # source pointer
    hinit::Bool        # acc = w * src (no add)
    hdone::Bool
    hx::UInt32         # multiplicand (shifts left 2 a clock)
    hm::UInt32         # multiplier (shifts right 2 a clock)
    hp::UInt32         # product
    hk::UInt8          # multiply steps left
    ha::UInt32         # accumulator word, then the result
    # ---- FIX configuration ----
    fbuf::UInt16       # receive buffer start word
    flen::UInt16       # receive length, bytes
    ftag::UInt16       # tag to extract
    fapar::Bool        # parse at the end of each lane frame
    farep::Bool        # auto-reply
    ftxgo::Bool        # the lane sends a finalized message
    fhecho::Bool       # a host finalize appends the kept value
    ftpl::UInt16       # template start word
    ftlen::UInt16      # template length, bytes
    fauto::UInt16      # MsgType that triggers the auto-reply
    # ---- FIX engine ----
    fst::UInt8         # 0 idle, 1 read, 2 word arrives, 3 bytes, 4 write, 5 add the echo length to the body length
    fpass::UInt8       # 0 parse, 1 finalize (scan), 2 finalize (write)
    fwa::UInt16        # word address
    fw::UInt32         # word read
    fo::UInt32         # word being written (pass 2)
    fbi::UInt8         # byte in the word
    fpos::UInt16       # byte position from the buffer start
    fend::UInt16       # bytes to process in this pass
    fph::Bool          # in a value (else in a tag)
    ftg::UInt16        # tag number
    fnum::UInt32       # decimal value of the field
    fcnt::UInt8        # value bytes (saturates)
    ftst::UInt16       # position of the first byte of the current tag
    fsum::UInt8        # byte sum
    fck::UInt8         # byte sum up to and including the last SOH
    fckf::UInt8        # the checksum the trailer should carry
    fbl::UInt16        # BodyLength value
    fbs::UInt16        # body start (after the SOH of the BodyLength field)
    fbe::UInt16        # body end (the first byte of "10=")
    frck::UInt8        # CheckSum value
    fmt::UInt16        # MsgType (last two characters)
    fseq::UInt32       # MsgSeqNum
    fexp::UInt32       # expected inbound MsgSeqNum
    ftoff::UInt16      # extracted tag: value offset, length, decimal value
    ftln::UInt8
    ftv::UInt32
    fflags::UInt16     # FSTAT [10:1]
    fe0::UInt32        # first 16 bytes of the extracted value (byte k in fe[k >> 2], bits 8 (k & 3))
    fe1::UInt32
    fe2::UInt32
    fe3::UInt32
    fecho::Bool        # this finalize appends the kept value
    p9::UInt16         # BodyLength placeholder: first digit, digits
    w9::UInt8
    p34::UInt16        # MsgSeqNum placeholder
    w34::UInt8
    fbcd::UInt16       # body length, BCD
    ftxs::UInt32       # outbound MsgSeqNum, BCD
    fbump::UInt8       # echo bytes still to add to fbcd
    frd::Bool          # lane "frame done" last clock
end

cop_reset() = Cop(0x0000, 0x0000, 0x00000000, 0x00, 0x0000, 0x0000, 0x0000, false, false,
                  0x00000000, 0x00000000, 0x00000000, 0x00, 0x00000000,
                  0x0000, 0x0000, 0x0000, false, false, false, false, 0x0000, 0x0000, 0x0000,
                  0x00, 0x00, 0x0000, 0x00000000, 0x00000000, 0x00, 0x0000, 0x0000, false, 0x0000, 0x00000000, 0x00,
                  0x0000, 0x00, 0x00, 0x00, 0x0000, 0x0000, 0x0000, 0x00, 0x0000, 0x00000000, 0x00000001,
                  0x0000, 0x00, 0x00000000, 0x0000, 0x00000000, 0x00000000, 0x00000000, 0x00000000, false,
                  0x0000, 0x00, 0x0000, 0x00, 0x0000, 0x00000001, 0x00, false)

# SRAM requests, from the registered state only: (FIX valid, address, write, data, HE valid, address, write, data)
@inline function cop_req(c::Cop)
    fv = c.fst == 0x01 || c.fst == 0x04
    hv = c.hst == 0x01 || c.hst == 0x03 || c.hst == 0x06
    return fv, c.fwa & 0x03ff, c.fst == 0x04, c.fo, hv, (c.hst == 0x01 ? c.hsp : c.hap) & 0x03ff, c.hst == 0x06, c.ha
end

@inline function bcd_inc(x::UInt32)
    r = x; cy = true
    for k in 0:7
        d = (r >> (4 * k)) & 0x0000000f
        nd = cy ? (d == 0x00000009 ? 0x00000000 : d + 0x00000001) : d
        cy = cy && d == 0x00000009
        r = (r & ~(0x0000000f << (4 * k))) | (nd << (4 * k))
    end
    return r
end

@inline byte_of(w::UInt32, k::UInt8) = UInt8((w >> ((k & 0x03) << 3)) & 0x000000ff)
@inline set_byte(w::UInt32, k::UInt8, b::UInt8) =
    (w & ~(0x000000ff << ((k & 0x03) << 3))) | (UInt32(b) << ((k & 0x03) << 3))
@inline isdig(b::UInt8) = b >= 0x30 && b <= 0x39

# checksum digit k (0 = hundreds) of an 8-bit sum
@inline function ck_digit(s::UInt8, k::UInt8)
    h = s >= 0xc8 ? 0x02 : (s >= 0x64 ? 0x01 : 0x00)
    r = s - h * 0x64
    t = 0x00
    for j in 1:9
        t = t + (r >= UInt8(10 * j) ? 0x01 : 0x00)
    end
    o = r - t * 0x0a
    return 0x30 | (k == 0x00 ? h : k == 0x01 ? t : o)
end

# Start a FIX pass over `n` bytes from word `w`.
@inline function fix_start(c::Cop, pass::UInt8, w::UInt16, n::UInt16, echo::Bool, rst::Bool)
    return Cop(c.hacc, c.hsrc, c.hw, c.hst, c.hn, c.hap, c.hsp, c.hinit, c.hdone, c.hx, c.hm, c.hp, c.hk, c.ha,
               c.fbuf, c.flen, c.ftag, c.fapar, c.farep, c.ftxgo, c.fhecho, c.ftpl, c.ftlen, c.fauto,
               n == 0x0000 ? 0x00 : 0x01, pass, w & 0x03ff, c.fw, c.fo, 0x00, 0x0000, n & 0x0fff,
               false, 0x0000, 0x00000000, 0x00, 0x0000, 0x00, 0x00, rst ? 0x00 : c.fckf,
               rst ? 0x0000 : c.fbl, 0xffff, rst ? 0x0000 : c.fbe, rst ? 0x00 : c.frck,
               rst ? 0x0000 : c.fmt, rst ? 0x00000000 : c.fseq, c.fexp,
               rst ? 0x0000 : c.ftoff, rst ? 0x00 : c.ftln, rst ? 0x00000000 : c.ftv,
               rst ? 0x0000 : (c.fflags & ~0x0002), c.fe0, c.fe1, c.fe2, c.fe3, echo,
               0xffff, 0x00, 0xffff, 0x00, 0x0000, c.ftxs, 0x00, c.frd)
end

# One clock. m: SRAM read data (for a read granted last clock); gf / gh: this clock's requests were granted;
# ldone / lbits: the lane's "frame done" and received bits. Returns (state, lane TX start, start word, bytes).
function cop_step(c::Cop, m::UInt32, gf::Bool, gh::Bool, ldone::Bool, lbits::UInt16)
    # ================= HE =================
    hst = c.hst; hn = c.hn; hap = c.hap; hsp = c.hsp; hdone = c.hdone
    hx = c.hx; hm = c.hm; hp = c.hp; hk = c.hk; ha = c.ha
    if c.hk != 0x00                                      # shift-add, 2 bits a clock
        t1 = (c.hm & 0x00000001) != 0x00000000 ? c.hx : 0x00000000
        t2 = (c.hm & 0x00000002) != 0x00000000 ? (c.hx << 1) : 0x00000000
        hp = c.hp + t1 + t2
        hx = c.hx << 2; hm = c.hm >> 2; hk = c.hk - 0x01
    end
    if c.hst == 0x01 && gh
        hst = 0x02
    elseif c.hst == 0x02                                 # the source word: start the product
        hx = m; hm = c.hw; hp = 0x00000000; hk = 0x10; hst = 0x03
    elseif c.hst == 0x03 && gh
        hst = 0x04
    elseif c.hst == 0x04
        ha = m; hst = 0x05
    elseif c.hst == 0x05 && c.hk == 0x00
        ha = c.hinit ? c.hp : c.ha + c.hp; hst = 0x06
    elseif c.hst == 0x06 && gh
        hap = c.hap + 0x0001; hsp = c.hsp + 0x0001; hn = c.hn - 0x0001
        hst = c.hn == 0x0001 ? 0x00 : 0x01
        hdone = c.hn == 0x0001
    end

    # ================= FIX =================
    fst = c.fst; fwa = c.fwa; fw = c.fw; fo = c.fo; fbi = c.fbi; fpos = c.fpos
    fph = c.fph; ftg = c.ftg; fnum = c.fnum; fcnt = c.fcnt; ftst = c.ftst; fsum = c.fsum; fck = c.fck
    fckf = c.fckf; fbl = c.fbl; fbs = c.fbs; fbe = c.fbe; frck = c.frck; fmt = c.fmt; fseq = c.fseq
    fexp = c.fexp; ftoff = c.ftoff; ftln = c.ftln; ftv = c.ftv; fflags = c.fflags
    fe0 = c.fe0; fe1 = c.fe1; fe2 = c.fe2; fe3 = c.fe3
    p9 = c.p9; w9 = c.w9; p34 = c.p34; w34 = c.w34; fbcd = c.fbcd; ftxs = c.ftxs; fbump = c.fbump
    pass = c.fpass; fend = c.fend
    txgo = false; txw = c.ftpl; txn = 0x0000
    fin = false                                          # the pass ends this clock
    if c.fst == 0x01 && gf
        fst = 0x02
    elseif c.fst == 0x02
        fw = m; fo = m; fbi = 0x00; fst = 0x03
    elseif c.fst == 0x03
        b = byte_of(c.fw, c.fbi)
        p = c.fpos
        if pass == 0x02                                  # ---- finalize, write: placeholders and the trailer ----
            L = c.ftlen
            eext = c.fecho ? UInt16(c.ftln) + 0x0001 : 0x0000
            nb = b
            add = false
            if p < L
                if p >= c.p9 && p < c.p9 + UInt16(c.w9)
                    k = c.p9 + UInt16(c.w9) - 0x0001 - p
                    nb = k >= 0x0004 ? 0x30 : 0x30 | UInt8((c.fbcd >> (k << 2)) & 0x000f)
                    add = true
                elseif p >= c.p34 && p < c.p34 + UInt16(c.w34)
                    k = c.p34 + UInt16(c.w34) - 0x0001 - p
                    nb = k >= 0x0008 ? 0x30 : 0x30 | UInt8((c.ftxs >> (k << 2)) & 0x0000000f)
                    add = true
                end
            else
                q = p - L
                if q < eext
                    ek = UInt8(q & 0x000f)
                    ew = (ek >> 2) == 0x00 ? c.fe0 : (ek >> 2) == 0x01 ? c.fe1 : (ek >> 2) == 0x02 ? c.fe2 : c.fe3
                    nb = q == eext - 0x0001 ? 0x01 : byte_of(ew, ek)
                    add = true
                else
                    r = q - eext
                    nb = r == 0x0000 ? 0x31 : r == 0x0001 ? 0x30 : r == 0x0002 ? 0x3d :
                         r == 0x0006 ? 0x01 : ck_digit(c.fsum, UInt8(r - 0x0003))
                end
            end
            fsum = add ? c.fsum + nb : c.fsum
            fo = set_byte(c.fo, c.fbi, nb)
        else                                             # ---- parse, or the finalize scan ----
            dg = isdig(b)
            d = UInt32(b - 0x30)
            ph9 = c.ftg == 0x0009 && c.fph; ph34 = c.ftg == 0x0022 && c.fph
            hold = pass == 0x01 && (ph9 || ph34) && b != 0x01        # placeholder digits are not summed yet
            fsum = hold ? c.fsum : c.fsum + b
            if pass == 0x01 && p >= c.fbs
                fbcd = UInt16(bcd_inc(UInt32(c.fbcd)) & 0x0000ffff)
            end
            if !c.fph
                if b == 0x3d                             # '=': the value starts
                    fph = true; fnum = 0x00000000; fcnt = 0x00
                    if pass == 0x00 && c.ftg == 0x000a   # the trailer: the checksum covers up to the last SOH
                        fckf = c.fck; fbe = c.ftst
                    end
                    if pass == 0x00 && c.ftg == 0x0023
                        fmt = 0x0000
                    end
                    if pass == 0x01 && c.ftg == 0x0009
                        p9 = p + 0x0001
                    end
                    if pass == 0x01 && c.ftg == 0x0022
                        p34 = p + 0x0001
                    end
                    if pass == 0x00 && c.ftg == c.ftag
                        ftoff = p + 0x0001
                    end
                elseif dg
                    ftg = (c.ftg << 3) + (c.ftg << 1) + UInt16(d)
                end
            elseif b == 0x01                             # SOH: the field ends
                fph = false; ftg = 0x0000; ftst = p + 0x0001; fck = fsum
                if c.ftg == 0x0009
                    fbs = p + 0x0001
                    if pass == 0x00
                        fbl = UInt16(c.fnum & 0x0000ffff)
                    else
                        w9 = c.fcnt
                    end
                end
                if pass == 0x01 && c.ftg == 0x0022
                    w34 = c.fcnt
                end
                if pass == 0x00
                    if c.ftg == 0x0022
                        fseq = c.fnum
                    end
                    if c.ftg == 0x000a
                        frck = UInt8(c.fnum & 0x000000ff); fflags = fflags | 0x0004     # complete
                    end
                    if c.ftg == c.ftag
                        ftv = c.fnum; ftln = c.fcnt; fflags = fflags | 0x0100            # found
                    end
                end
            else                                         # a value byte
                fnum = dg ? (c.fnum << 3) + (c.fnum << 1) + d : c.fnum
                fcnt = c.fcnt == 0xff ? 0xff : c.fcnt + 0x01
                if pass == 0x00 && c.ftg == 0x0023
                    fmt = (c.fmt << 8) | UInt16(b)
                end
                if pass == 0x00 && c.ftg == c.ftag && c.fcnt < 0x10
                    k = c.fcnt
                    fe0 = (k >> 2) == 0x00 ? set_byte(c.fe0, k, b) : c.fe0
                    fe1 = (k >> 2) == 0x01 ? set_byte(c.fe1, k, b) : c.fe1
                    fe2 = (k >> 2) == 0x02 ? set_byte(c.fe2, k, b) : c.fe2
                    fe3 = (k >> 2) == 0x03 ? set_byte(c.fe3, k, b) : c.fe3
                end
            end
        end
        fpos = c.fpos + 0x0001; fbi = c.fbi + 0x01
        last = c.fpos + 0x0001 >= c.fend
        if pass == 0x02
            fst = (last || c.fbi == 0x03) ? 0x04 : 0x03
        elseif last
            fin = true
        elseif c.fbi == 0x03
            fst = 0x01; fwa = c.fwa + 0x0001
        end
    elseif c.fst == 0x04 && gf
        fwa = c.fwa + 0x0001
        if c.fpos >= c.fend                              # the message is written
            fst = 0x00
            ftxs = bcd_inc(c.ftxs)
            fflags = fflags | 0x0002
            txgo = c.ftxgo; txw = c.ftpl; txn = c.fend
        else
            fst = 0x01
        end
    elseif c.fst == 0x05                                 # body length += echo bytes, then the write pass
        if c.fbump != 0x00
            fbcd = UInt16(bcd_inc(UInt32(c.fbcd)) & 0x0000ffff); fbump = c.fbump - 0x01
        else
            eext = c.fecho ? UInt16(c.ftln) + 0x0001 : 0x0000
            fst = 0x01; pass = 0x02; fwa = c.ftpl & 0x03ff; fpos = 0x0000; fbi = 0x00
            fend = c.ftlen + eext + 0x0007
        end
    end

    nc = Cop(c.hacc, c.hsrc, c.hw, hst, hn, hap, hsp, c.hinit, hdone, hx, hm, hp, hk, ha,
             c.fbuf, c.flen, c.ftag, c.fapar, c.farep, c.ftxgo, c.fhecho, c.ftpl, c.ftlen, c.fauto,
             fst, pass, fwa, fw, fo, fbi, fpos, fend, fph, ftg, fnum, fcnt, ftst, fsum, fck, fckf,
             fbl, fbs, fbe, frck, fmt, fseq, fexp, ftoff, ftln, ftv, fflags, fe0, fe1, fe2, fe3, c.fecho,
             p9, w9, p34, w34, fbcd, ftxs, fbump, ldone)
    if fin
        if pass == 0x00                                  # parse done: check, sequence, auto-reply
            comp = (fflags & 0x0004) != 0x0000
            blok = fbs != 0xffff && fbe >= fbs && fbe - fbs == fbl
            ckok = comp && frck == fckf
            good = comp && blok && ckok
            fl = fflags | 0x0002 | (blok ? 0x0008 : 0x0000) | (ckok ? 0x0010 : 0x0000)
            nexp = fexp
            if good
                fl = fl | (fseq == fexp ? 0x0020 : fseq > fexp ? 0x0040 : 0x0080)
                nexp = fseq == fexp ? fexp + 0x00000001 : fexp
            end
            long = (fflags & 0x0100) != 0x0000 && ftln > 0x10
            rep = good && c.farep && fmt == c.fauto
            fl = (fl & ~0x0600) | (long ? 0x0400 : 0x0000) | ((rep && !long) ? 0x0200 : 0x0000)
            nc = Cop(nc.hacc, nc.hsrc, nc.hw, nc.hst, nc.hn, nc.hap, nc.hsp, nc.hinit, nc.hdone, nc.hx, nc.hm,
                     nc.hp, nc.hk, nc.ha, nc.fbuf, nc.flen, nc.ftag, nc.fapar, nc.farep, nc.ftxgo, nc.fhecho,
                     nc.ftpl, nc.ftlen, nc.fauto, 0x00, nc.fpass, nc.fwa, nc.fw, nc.fo, nc.fbi, nc.fpos, nc.fend,
                     nc.fph, nc.ftg, nc.fnum, nc.fcnt, nc.ftst, nc.fsum, nc.fck, nc.fckf, nc.fbl, nc.fbs, nc.fbe,
                     nc.frck, nc.fmt, nc.fseq, nexp, nc.ftoff, nc.ftln, nc.ftv, fl, nc.fe0, nc.fe1, nc.fe2, nc.fe3,
                     nc.fecho, nc.p9, nc.w9, nc.p34, nc.w34, nc.fbcd, nc.ftxs, nc.fbump, nc.frd)
            if rep && !long
                nc = fix_start(nc, 0x01, c.ftpl, c.ftlen, (fflags & 0x0100) != 0x0000, false)
            end
        else                                             # finalize scan done: add the echo, then write
            fe = c.fecho ? c.ftln + 0x01 : 0x00
            nc = Cop(nc.hacc, nc.hsrc, nc.hw, nc.hst, nc.hn, nc.hap, nc.hsp, nc.hinit, nc.hdone, nc.hx, nc.hm,
                     nc.hp, nc.hk, nc.ha, nc.fbuf, nc.flen, nc.ftag, nc.fapar, nc.farep, nc.ftxgo, nc.fhecho,
                     nc.ftpl, nc.ftlen, nc.fauto, 0x05, nc.fpass, nc.fwa, nc.fw, nc.fo, nc.fbi, nc.fpos, nc.fend,
                     nc.fph, nc.ftg, nc.fnum, nc.fcnt, nc.ftst, nc.fsum, nc.fck, nc.fckf, nc.fbl, nc.fbs, nc.fbe,
                     nc.frck, nc.fmt, nc.fseq, nc.fexp, nc.ftoff, nc.ftln, nc.ftv, nc.fflags, nc.fe0, nc.fe1,
                     nc.fe2, nc.fe3, nc.fecho, nc.p9, nc.w9, nc.p34, nc.w34, nc.fbcd, nc.ftxs, fe, nc.frd)
        end
    end
    # a lane frame has just ended: parse it (when enabled and idle)
    if c.fapar && ldone && !c.frd && nc.fst == 0x00
        nc = fix_start(nc, 0x00, c.fbuf, lbits >> 3, false, true)
    end
    return nc, txgo, txw, txn
end

# Host register read, global r = 19..31.
function cop_read(c::Cop, r::UInt16)
    busy = c.fst != 0x00
    return r == 0x0013 ? (UInt32(c.hacc) | (UInt32(c.hsrc) << 16)) : r == 0x0014 ? c.hw :
           r == 0x0015 ? (UInt32(c.hn) | (c.hst != 0x00 ? 0x00010000 : 0x00000000) |
                          (c.hdone ? 0x00020000 : 0x00000000)) :
           r == 0x0016 ? (UInt32(c.fbuf) | (UInt32(c.flen) << 16)) :
           r == 0x0017 ? (UInt32(c.ftag) | (c.fapar ? 0x00010000 : 0x00000000) | (c.farep ? 0x00020000 : 0x00000000) |
                          (c.ftxgo ? 0x00040000 : 0x00000000) | (c.fhecho ? 0x00080000 : 0x00000000)) :
           r == 0x0018 ? (UInt32(c.ftpl) | (UInt32(c.ftlen) << 16)) : r == 0x0019 ? UInt32(c.fauto) :
           r == 0x001a ? (UInt32(c.fflags) | (busy ? 0x00000001 : 0x00000000) | (UInt32(c.fmt) << 16)) :
           r == 0x001b ? c.fseq : r == 0x001c ? c.fexp : r == 0x001d ? c.ftxs :
           r == 0x001e ? (UInt32(c.ftoff & 0x0fff) | (UInt32(c.ftln) << 16)) : c.ftv
end

# Host register write, global r = 19..31.
function cop_cmd(c::Cop, hw::Bool, r::UInt16, v::UInt32)
    hw || return c
    n = c
    if r == 0x0013 || r == 0x0014 || r == 0x0015
        hacc = r == 0x0013 ? UInt16(v & 0x000003ff) : c.hacc
        hsrc = r == 0x0013 ? UInt16((v >> 16) & 0x000003ff) : c.hsrc
        hwt = r == 0x0014 ? v : c.hw
        go = r == 0x0015 && bit(v, 31) && (v & 0x000007ff) != 0x00000000
        n = Cop(hacc, hsrc, hwt, go ? 0x01 : c.hst, go ? UInt16(v & 0x000007ff) : c.hn, go ? c.hacc : c.hap,
                go ? c.hsrc : c.hsp, go ? bit(v, 30) : c.hinit, go ? false : c.hdone,
                c.hx, c.hm, c.hp, c.hk, c.ha,
                c.fbuf, c.flen, c.ftag, c.fapar, c.farep, c.ftxgo, c.fhecho, c.ftpl, c.ftlen, c.fauto,
                c.fst, c.fpass, c.fwa, c.fw, c.fo, c.fbi, c.fpos, c.fend, c.fph, c.ftg, c.fnum, c.fcnt, c.ftst,
                c.fsum, c.fck, c.fckf, c.fbl, c.fbs, c.fbe, c.frck, c.fmt, c.fseq, c.fexp, c.ftoff, c.ftln, c.ftv,
                c.fflags, c.fe0, c.fe1, c.fe2, c.fe3, c.fecho, c.p9, c.w9, c.p34, c.w34, c.fbcd, c.ftxs, c.fbump,
                c.frd)
    else
        fbuf = r == 0x0016 ? UInt16(v & 0x000003ff) : c.fbuf
        flen = r == 0x0016 ? UInt16((v >> 16) & 0x00000fff) : c.flen
        isc = r == 0x0017
        ftpl = r == 0x0018 ? UInt16(v & 0x000003ff) : c.ftpl
        ftlen = r == 0x0018 ? UInt16((v >> 16) & 0x00000fff) : c.ftlen
        n = Cop(c.hacc, c.hsrc, c.hw, c.hst, c.hn, c.hap, c.hsp, c.hinit, c.hdone, c.hx, c.hm, c.hp, c.hk, c.ha,
                fbuf, flen, isc ? UInt16(v & 0x0000ffff) : c.ftag, isc ? bit(v, 16) : c.fapar,
                isc ? bit(v, 17) : c.farep, isc ? bit(v, 18) : c.ftxgo, isc ? bit(v, 19) : c.fhecho, ftpl, ftlen,
                r == 0x0019 ? UInt16(v & 0x0000ffff) : c.fauto,
                c.fst, c.fpass, c.fwa, c.fw, c.fo, c.fbi, c.fpos, c.fend, c.fph, c.ftg, c.fnum, c.fcnt, c.ftst,
                c.fsum, c.fck, c.fckf, c.fbl, c.fbs, c.fbe, c.frck, c.fmt, c.fseq,
                r == 0x001c ? v : c.fexp, c.ftoff, c.ftln, c.ftv, c.fflags, c.fe0, c.fe1, c.fe2, c.fe3, c.fecho,
                c.p9, c.w9, c.p34, c.w34, c.fbcd, r == 0x001d ? v : c.ftxs, c.fbump, c.frd)
        if isc && bit(v, 31) && c.fst == 0x00
            n = fix_start(n, 0x00, fbuf, flen, false, true)
        elseif isc && bit(v, 30) && c.fst == 0x00
            n = fix_start(n, 0x01, ftpl, ftlen, bit(v, 19) && (c.fflags & 0x0100) != 0x0000 && c.ftln <= 0x10, false)
        end
    end
    return n
end
