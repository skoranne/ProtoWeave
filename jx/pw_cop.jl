# Coprocessor beside the ring (included by pw_core.jl): it works on words of the program SRAM in the quarters of
# stopped state machines, in the fetch slots the fast lane leaves free (one access per stopped quarter every 4 clocks).
#
# Vector multiply-accumulate mod 2^32: acc[j] = acc[j] + w * src[j] (mod 2^32) over n words. It is what the linear
# part of an LWE homomorphic scheme needs: with ciphertexts (a_0 .. a_{n-1}, b) mod q = 2^32 it adds ciphertexts and
# multiplies them by plaintext weights without the key (encrypted sums, weighted sums). It does not multiply two
# ciphertexts (that would need relinearisation or bootstrapping keys of megabytes), and it checks nothing: it is
# arithmetic, not authentication. The multiply is shift-add, 2 bits a clock (16 clocks a word, overlapped with the
# SRAM reads).
#
# The FIX tag=value engine that sat here up to version 4.6 was removed in 4.7: it was fixed-function logic for one
# message format (15 % of the flip-flops, 18 % of the cell area), and a chip judged on what it can be reprogrammed to do is better
# served by the area. Its registers (globals 22 to 31) read 0 and ignore writes.

struct Cop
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
end

cop_reset() = Cop(0x0000, 0x0000, 0x00000000, 0x00, 0x0000, 0x0000, 0x0000, false, false,
                  0x00000000, 0x00000000, 0x00000000, 0x00, 0x00000000)

# SRAM request, from the registered state only: (valid, address, write, data)
@inline function cop_req(c::Cop)
    hv = c.hst == 0x01 || c.hst == 0x03 || c.hst == 0x06
    return hv, (c.hst == 0x01 ? c.hsp : c.hap) & 0x03ff, c.hst == 0x06, c.ha
end

# One clock. m: SRAM read data (for a read granted last clock); gh: this clock's request was granted.
function cop_step(c::Cop, m::UInt32, gh::Bool)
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
    return Cop(c.hacc, c.hsrc, c.hw, hst, hn, hap, hsp, c.hinit, hdone, hx, hm, hp, hk, ha)
end

# Host register read, global r = 19..31 (22..31 were the FIX engine: they read 0).
function cop_read(c::Cop, r::UInt16)
    return r == 0x0013 ? (UInt32(c.hacc) | (UInt32(c.hsrc) << 16)) : r == 0x0014 ? c.hw :
           r == 0x0015 ? (UInt32(c.hn) | (c.hst != 0x00 ? 0x00010000 : 0x00000000) |
                          (c.hdone ? 0x00020000 : 0x00000000)) : 0x00000000
end

# Host register write, global r = 19..21.
function cop_cmd(c::Cop, hw::Bool, r::UInt16, v::UInt32)
    (hw && (r == 0x0013 || r == 0x0014 || r == 0x0015)) || return c
    hacc = r == 0x0013 ? UInt16(v & 0x000003ff) : c.hacc
    hsrc = r == 0x0013 ? UInt16((v >> 16) & 0x000003ff) : c.hsrc
    hwt = r == 0x0014 ? v : c.hw
    go = r == 0x0015 && bit(v, 31) && (v & 0x000007ff) != 0x00000000
    return Cop(hacc, hsrc, hwt, go ? 0x01 : c.hst, go ? UInt16(v & 0x000007ff) : c.hn, go ? c.hacc : c.hap,
               go ? c.hsrc : c.hsp, go ? bit(v, 30) : c.hinit, go ? false : c.hdone,
               c.hx, c.hm, c.hp, c.hk, c.ha)
end
