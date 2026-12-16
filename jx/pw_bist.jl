# Built-in self-test and repair (docs/DFT.md).
#
#   MBIST   March C- over a word range of the program SRAM with a host-chosen data background. One SRAM operation per
#           grant; the requests come from registers and share the HE engine's leg of the SRAM multiplexer (the two
#           never run together), so the SRAM address path gets no new multiplexer input. A read granted in one clock
#           is compared with the SRAM output in the next (a one-stage pipeline). Failures go to a 32-bit map of bad
#           32-word blocks, a failure count, and the first failing address and syndrome (read XOR expected).
#   Repair  QMAP maps each state machine to a physical SRAM quarter (identity at reset). The quarter of the SM in the
#           fetch slot is a register (q3), loaded one clock ahead, so the remap adds no logic to the fetch address.
#           FENCE holds marked state machines stopped: SMEN cannot enable them, so they never drive a pin.
#   LBIST   A 32-bit MISR compacts the architectural state of the selected, running state machines (MMASK) once per
#           barrel turn, taken from the ring stage after the commit (registered state, not the commit logic). A self-test
#           program runs on the chip; the expected signature comes from this golden model.
struct Bist
    act::Bool          # march running
    done::Bool
    el::UInt8          # march element 0-5
    op::UInt8          # operation within the element
    a::UInt16          # current word
    lo::UInt16         # range
    hi::UInt16
    bg::UInt32         # data background ("0"); "1" is its complement
    pv::Bool           # a read was granted last clock: compare now
    pexp::UInt32
    pa::UInt16
    nf::UInt16         # failing reads (saturating)
    fa::UInt16         # first failing word
    syn::UInt32        # first syndrome
    bmap::UInt32       # bad 32-word blocks
    qmap::UInt8        # [2k+1:2k] physical quarter of SM k
    fence::UInt8       # [3:0] state machines held stopped
    misr::UInt32
    mmask::UInt8       # [3:0] state machines compacted into the MISR
end

bist_reset() = Bist(false, false, 0x00, 0x00, 0x0000, 0x0000, 0x03ff, 0x00000000, false, 0x00000000, 0x0000,
                    0x0000, 0x0000, 0x00000000, 0x00000000, 0xe4, 0x00, 0x00000000, 0x00)

@inline is_bist(a::UInt16) = (a >> 4) == 0x004b           # 0x4B0-0x4BF

# March C-: {w0} up(r0,w1) up(r1,w0) down(r0,w1) down(r1,w0) {r0}
@inline march_nops(el::UInt8) = (el == 0x00 || el == 0x05) ? 0x01 : 0x02
@inline march_read(el::UInt8, op::UInt8) = el == 0x05 || (el != 0x00 && op == 0x00)
@inline march_one(el::UInt8, op::UInt8) = (el == 0x01 || el == 0x03) ? op == 0x01 : (el == 0x02 || el == 0x04) ? op == 0x00 : false
@inline march_down(el::UInt8) = el == 0x03 || el == 0x04

# The SRAM request, from registers: (valid, 10-bit address, write, data).
@inline function bist_req(b::Bist)
    d = march_one(b.el, b.op) ? ~b.bg : b.bg
    return b.act, b.a & 0x03ff, b.act && !march_read(b.el, b.op), d
end

# One clock: g = the request was granted, m = SRAM output (the read granted last clock).
function bist_step(b::Bist, g::Bool, m::UInt32)
    act = b.act; done = b.done; el = b.el; op = b.op; a = b.a
    nf = b.nf; fa = b.fa; syn = b.syn; bmap = b.bmap
    # compare stage
    if b.pv && m != b.pexp
        if nf == 0x0000
            fa = b.pa; syn = m ⊻ b.pexp
        end
        nf = nf == 0xffff ? nf : nf + 0x0001
        bmap = bmap | (0x00000001 << ((b.pa >> 5) & 0x001f))
    end
    # issue stage
    pv = g && march_read(b.el, b.op)
    pexp = march_one(b.el, b.op) ? ~b.bg : b.bg
    pa = b.a
    if g
        if op + 0x01 < march_nops(el)
            op = op + 0x01
        else
            op = 0x00
            last = march_down(el) ? a == b.lo : a == b.hi
            if !last
                a = march_down(el) ? a - 0x0001 : a + 0x0001
            elseif el == 0x05
                act = false; done = true
            else
                el = el + 0x01
                a = march_down(el) ? b.hi : b.lo
            end
        end
    end
    return Bist(act, done, el, op, a, b.lo, b.hi, b.bg, pv, pexp, pa, nf, fa, syn, bmap, b.qmap, b.fence, b.misr,
                b.mmask)
end

# Compact one state machine's architectural state (ring stage 4: the SM that committed last clock).
@inline function sm_sig(s::SM)
    return (UInt32(s.x) | (UInt32(s.y) << 16)) ⊻ (UInt32(s.isr) << 5) ⊻ (UInt32(s.osr) << 11) ⊻
           (UInt32(s.pc) << 24) ⊻ (UInt32(s.z) << 2) ⊻ s.crc ⊻ (s.fz ? 0x00000001 : 0x00000000) ⊻
           (s.fc ? 0x80000000 : 0x00000000) ⊻ (UInt32(s.isrc) << 19) ⊻ (UInt32(s.osrc) << 27)
end

@inline function misr_step(misr::UInt32, d::UInt32)
    return ((misr >> 1) ⊻ ((misr & 0x00000001) != 0x00000000 ? 0xEDB88320 : 0x00000000)) ⊻ d
end

function bist_read(b::Bist, r::UInt16)
    return r == 0x0000 ? (UInt32(b.act) | (UInt32(b.done) << 1) | (UInt32(b.nf != 0x0000) << 2) |
                          (UInt32(b.el) << 4) | (UInt32(b.a) << 16)) :
           r == 0x0001 ? b.bg : r == 0x0002 ? (UInt32(b.lo) | (UInt32(b.hi) << 16)) : r == 0x0003 ? b.bmap :
           r == 0x0004 ? (UInt32(b.nf) | (UInt32(b.fa) << 16)) : r == 0x0005 ? b.syn :
           r == 0x0006 ? UInt32(b.qmap) : r == 0x0007 ? UInt32(b.fence) : r == 0x0008 ? b.misr : UInt32(b.mmask)
end

# Host writes (0x4B0 + r) and the MISR update.
function bist_cmd(b::Bist, hw::Bool, r::UInt16, v::UInt32, sigv::Bool, sig::UInt32)
    act = b.act; done = b.done; el = b.el; op = b.op; a = b.a; lo = b.lo; hi = b.hi; bg = b.bg
    nf = b.nf; fa = b.fa; syn = b.syn; bmap = b.bmap; qmap = b.qmap; fence = b.fence; misr = b.misr
    mmask = b.mmask
    misr = sigv ? misr_step(misr, sig) : misr
    if hw
        if r == 0x0000 && (v & 0x00000001) != 0x00000000            # start a march: clear the results
            act = true; done = false; el = 0x00; op = 0x00; a = lo
            nf = 0x0000; fa = 0x0000; syn = 0x00000000; bmap = 0x00000000
        elseif r == 0x0001
            bg = v
        elseif r == 0x0002
            lo = UInt16(v & 0x000003ff); hi = UInt16((v >> 16) & 0x000003ff)
        elseif r == 0x0003
            bmap = v
        elseif r == 0x0006
            qmap = UInt8(v & 0x000000ff)
        elseif r == 0x0007
            fence = UInt8(v & 0x0000000f)
        elseif r == 0x0008
            misr = v
        elseif r == 0x0009
            mmask = UInt8(v & 0x0000000f)
        end
    end
    return Bist(act, done, el, op, a, lo, hi, bg, b.pv, b.pexp, b.pa, nf, fa, syn, bmap, qmap, fence, misr, mmask)
end
