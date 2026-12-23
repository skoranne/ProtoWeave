# ProtoWeave (barrel build): a reprogrammable protocol engine for Tiny Tapeout IHP SG13CMOS5L, written in JuliaXLS
# style.
#
# The whole core (4 state machines with FIFOs, CRC units and ALUs, the pin logic, the host SPI target) is ONE pure
# Julia function `pw_step(s::Top, i::TopIn) -> (Top, TopOut)`. JuliaXLS (`JuliaCompiler.clocked`) compiles it to an
# XLS proc and Verilog with the registers; the same function, run in Julia, is the cycle-accurate golden model.
#
# Barrel organisation: the NSM state machines share ONE execute datapath. Their states sit in a ring of registers;
# each clock the head of the ring (SM `slot`) executes one step and goes to the tail, so every SM steps once every
# NSM clocks (cycle-exact at clk / NSM). The ring has no per-SM multiplexers. One 1024x32 program SRAM
# (IHP RM_IHPSG13_1P_1024x32_c2_bm_bist, address = sm << 8 | pc) is read every clock for the SM two places behind
# the head; its output is registered (`ir`), so the instruction is ready when that SM reaches the head and the SRAM
# access time (7.7 ns at the slow corner) is not in the execute path. Host accesses to an SM's registers, FIFOs
# and program memory are held in one pending slot and applied when that SM comes round (at most NSM clocks later).
#
# Datapath: 16-bit X, Y, Z, ISR, OSR and FIFO words; 32-bit CRC; 32-entry pin space (24 pads + 8 virtual pins).
# The ISA and register map are documented in docs/ISA.md and docs/ARCHITECTURE.md of the TT repository.

const NSM = 4          # ring length (the slot counter and the address map are 2 bits wide: NSM must be 4)

# ------------------------------------------------------------------------------------------------------------------
# State
# ------------------------------------------------------------------------------------------------------------------
struct Fifo
    d::NTuple{4,UInt16}
    rp::UInt8          # read pointer (2 bits)
    wp::UInt8          # write pointer (2 bits)
    n::UInt8           # occupancy 0..4
end

struct SM
    en::Bool           # running
    valid::Bool        # the SRAM output holds instr[pc]
    stalled::Bool      # last attempted instruction stalled
    pc::UInt8
    dly::UInt8         # remaining delay ticks
    divcnt::UInt16     # clock divider counter
    divacc::UInt8      # fractional accumulator
    x::UInt16
    y::UInt16
    z::UInt16
    isr::UInt16
    isrc::UInt8        # 0..16 bits shifted into ISR
    osr::UInt16
    osrc::UInt8        # 0..16 bits shifted out of OSR
    crc::UInt32
    fz::Bool           # ALU zero flag
    fc::Bool           # ALU carry / borrow flag, WAIT timeout flag
    tx::Fifo           # host -> SM
    rx::Fifo           # SM -> host
    divint::UInt16     # clock divider integer part (0 = 1)
    divfrac::UInt8     # clock divider fraction / 256
    pinctrl::UInt32
    wrap::UInt16       # [7:0] wrap_bottom, [15:8] wrap_top
    emisc::UInt8       # [4:0] jmp_pin, [5] side-set drives pindirs
    shiftctrl::UInt16
    crcpoly::UInt32
    crcmsb::Bool       # MSB-first CRC form (left-aligned)
    crcchk::UInt32     # residue compared by JMP CRCOK
end

struct Host
    sck_q::Bool        # previous synchronised SCK
    phase::UInt8       # 0 cmd, 1 addr, 2 dummy, 3 data, 4 ignore
    bitc::UInt8
    cmd::UInt8
    addr::UInt16
    sh::UInt32         # MOSI shift register
    tsh::UInt32        # MISO shift register (MISO = tsh[31])
    rbuf::UInt32       # prefetched read word (program memory or SM register)
    rcap::Bool         # capture the SRAM read data into rbuf this cycle
    ppop::UInt8        # bit 2: RX FIFO word of SM (ppop & 3) is on MISO; pop it when the host clocks its first bit
    pw::Bool           # pending host write (SM register / FIFO push / program memory) ...
    pwa::UInt16        # ... its address
    pwd::UInt32        # ... and data (also the SRAM write data)
    pr::Bool           # pending host read prefetch (SM register / program memory) ...
    pra::UInt16        # ... its address
    pp::UInt8          # bit 2: pending RX FIFO pop of SM (pp & 3)
end

# The fast serial lane ("loom"): a bit-level serialiser / deserialiser that runs at the full clock rate, for line
# rates the state machines cannot reach (10BASE-T Manchester, USB full-speed NRZI). Programmable line code (NRZ,
# NRZI, Manchester), unit period in clocks, bit stuffing, sync-word match, CRC (reflected, any polynomial up to 32
# bits), end-of-packet line states and pins. Frames live in the program SRAM: any quarter whose SM is stopped is a
# 256-word buffer, which the lane reads and writes in that SM's idle fetch slot (once every 4 clocks).
struct Loom
    mode::UInt32       # [1:0] code (0 NRZ, 1 NRZI, 2 Manchester), [2] invert, [3] bit stuffing, [4] TX appends CRC,
                       # [7:5] CRC bytes (1-4, 0 = 4), [11:8] TX bytes not covered by the CRC, [15:12] RX bytes after
                       # the sync word not covered by the CRC, [23:16] unit period - 1
                       # (clocks; a Manchester half-bit, else a bit), [31:24] RX in half-clocks: Manchester, the
                       # earliest an edge counts as the next mid-bit edge, after the predicted previous one (between
                       # the bit boundary and mid-bit: 3/4 bit); NRZ / NRZI, the sample point after an edge
    pinsel::UInt32     # [4:0] TX P pin, [9:5] TX N pin, [10] N = !P, [11] drive output enables, [20:16] RX pin,
                       # [28:24] RX second pin (SE0 end of packet), [29] SE0 detection on
    sync::UInt32       # RX starts after (last 32 decoded bits & smask) == sync (newest bit in bit 31)
    smask::UInt32
    eop::UInt32        # [1:0] (N,P) level 1, [7:2] units, [9:8] level 2, [15:10] units, [31:16] RX end: no edge
                       # for this many clocks
    crcpoly::UInt32
    crcinit::UInt32
    crcchk::UInt32     # RX: CRC register after the whole frame (the residue) when the frame is good
    # transmit
    tst::UInt8         # 0 idle, 1 loading, 2 data / CRC, 3 end level 1, 4 end level 2
    taddr::UInt16      # next buffer word to fetch
    tbits::UInt16      # data bits still to take from the buffer
    tskip::UInt16      # data bits before the CRC starts
    tsh::UInt32        # bits being sent (LSB first)
    tshn::UInt8        # bits left in tsh
    tnext::UInt32      # prefetched buffer word
    tnv::Bool
    tcap::Bool         # the buffer read issued last clock: capture the SRAM output into tnext
    tcrcph::Bool       # sending the CRC
    tcrc::UInt32
    tcnt::UInt8        # clocks left in the current unit
    thalf::Bool        # Manchester: the second half of the bit is next
    tbit::Bool
    tlev::Bool         # NRZI line level
    tones::UInt8       # consecutive ones (stuffing)
    tecnt::UInt8       # end-of-packet units left
    tp::Bool           # TX P level
    tn::Bool           # TX N level
    # receive
    rarm::Bool
    ract::Bool         # in a frame (sync seen)
    rdone::Bool
    rcrcok::Bool
    rovf::Bool         # buffer full or a write could not be made in time
    rserr::Bool        # bit-stuffing error
    raddr::UInt16      # next buffer word to write
    rlim::UInt16       # buffer end (exclusive)
    rsh::UInt32        # last 32 decoded bits (sync search)
    rw::UInt32         # word being assembled
    rwn::UInt8
    rq::UInt32         # full word waiting for a buffer write
    rqv::Bool
    rfin::Bool         # the last, partial word (rw) waits for a buffer write
    rbits::UInt16
    rcrc::UInt32
    rcnt::UInt16       # half-clocks since the last accepted edge (Manchester) / bit phase (NRZ, NRZI)
    ridle::UInt16      # clocks since the last edge
    rprev::Bool
    rlev::Bool         # NRZI previous level
    rones::UInt8
    tstart::UInt16     # latched LTX start word (for SM-started transmits)
    rend::Bool         # the frame ended in the last clock: `rdone` and `rcrcok` are set in this one, the CRC check
                       # from the registered `rcrc` (not through this clock's decode and CRC step)
end

include(joinpath(@__DIR__, "pw_cop.jl"))          # coprocessor: vector multiply-accumulate mod 2^32 (linear HE)
include(joinpath(@__DIR__, "learn", "lpe.jl"))    # learned protocol engine (docs/LEARNED_PROTOCOLS.md)
include(joinpath(@__DIR__, "pw_bist.jl"))         # built-in self-test and repair (docs/DFT.md)
include(joinpath(@__DIR__, "pw_radio.jl"))        # radio mode: ring-oscillator carrier, carrier detector (docs/RADIO.md)

struct Top
    sm::NTuple{NSM,SM} # the ring: sm[1] is the head (SM number `slot`), sm[k] is SM (slot + k - 1) mod NSM
    slot::UInt8
    ir::UInt32         # registered SRAM output: the instruction of the head SM
    irb::UInt32        # a second copy, stored inverted (~ir) so synthesis keeps it apart: it feeds the operand
                       # field of IN / OUT / MOV / ALU (shift counts, source selects), splitting the fanout of ir
    irc::UInt8         # a third copy of bits 0-4 (reset to 0x1f, unlike ir, so synthesis keeps it apart): the
                       # low operand bits of JMP (target), WAIT and PIN (pin index) and SET (immediate)
    host::Host
    s1::UInt16         # first synchroniser stage {ui_in, uio_in}
    s2::UInt16         # second stage
    e1::UInt16         # first stage for the falling-edge sample of {ui_in, uio_in} (taken in project.v)
    e2::UInt16
    pout::UInt32       # pin output register (pins 0-14 drive pads, 24-31 are virtual pins)
    poe::UInt8         # output enables of the bidirectional pins 0-7
    od::UInt8          # open-drain mask of pins 0-7
    time::UInt32       # free-running cycle counter
    loom::Loom
    cop::Cop
    lpe::Lpe
    bist::Bist
    q3::UInt8          # physical SRAM quarter of the SM in the fetch slot (QMAP, loaded one clock ahead)
    radio::Radio
end

struct TopIn
    ui::UInt8
    uio::UInt8
    m::UInt32          # program SRAM read data
    ein::UInt16        # {ui_in, uio_in} sampled at the previous falling clock edge (project.v)
    ro::Bool           # ring oscillator output (project.v), asynchronous: it reaches the pads combinationally
    roe::Bool          # the same, sampled at the previous falling clock edge (project.v)
end

struct TopOut
    uo::UInt8
    uio_out::UInt8
    uio_oe::UInt8
    mwe::Bool          # program SRAM write enable
    maddr::UInt16      # program SRAM address (10 bits: sm << 8 | index)
    mdin::UInt32       # SRAM write data (shared)
    men::Bool          # program SRAM enable: off in a clock with no access the core will use (the macro then draws
                       # no access power and holds its output)
    ro_en::Bool        # ring oscillator enable (from a flip-flop)
    ro_tune::UInt8     # ring length
end

# ------------------------------------------------------------------------------------------------------------------
# Constants and reset
# ------------------------------------------------------------------------------------------------------------------
const PW_ID = 0x4A585057               # "JXPW"
const PW_VERSION = 0x00040900          # 4.9: 16-bit datapath, 4 state machines in a barrel, fast serial lane,
                                       # multiply-accumulate coprocessor, learned protocol engine, BIST and repair,
                                       # SRAM enable gating; XCHG (OUT that also shifts in), RX FIFO level in
                                       # the RX read word; lane RX done / CRC-good flags one clock after the frame end;
                                       # 4.8: radio mode (ring-oscillator carrier, carrier detector);
                                       # 4.9: four defects of 4.8 fixed (docs/VERIFICATION.md, section 6)

const WRAP_RESET = 0xFF00                                     # wrap_top 255, wrap_bottom 0
const SHIFTCTRL_RESET = 0x0003                                # shift right, thresholds 16 (field 0)

fifo0() = Fifo((0x0000, 0x0000, 0x0000, 0x0000), 0x00, 0x00, 0x00)
sm_reset() = SM(false, false, false, 0x00, 0x00, 0x0000, 0x00, 0x0000, 0x0000, 0x0000, 0x0000, 0x00, 0x0000, 0x10,
                0x00000000, false, false, fifo0(), fifo0(), 0x0001, 0x00, 0x00000000, WRAP_RESET, 0x00,
                SHIFTCTRL_RESET, 0xEDB88320, false, 0xDEBB20E3)
host_reset() = Host(false, 0x00, 0x00, 0x00, 0x0000, 0x00000000, 0x00000000, 0x00000000, false, 0x00,
                     false, 0x0000, 0x00000000, false, 0x0000, 0x00)
loom_reset() = Loom(0x00000000, 0x00000000, 0x00000000, 0x00000000, 0x00000000, 0xEDB88320, 0xFFFFFFFF, 0xDEBB20E3,
                    0x00, 0x0000, 0x0000, 0x0000, 0x00000000, 0x00, 0x00000000, false, false, false, 0x00000000,
                    0x00, false, false, false, 0x00, 0x00, false, false,
                    false, false, false, false, false, false, 0x0000, 0x0000, 0x00000000, 0x00000000, 0x00,
                    0x00000000, false, false, 0x0000, 0x00000000, 0x0000, 0x0000, false, false, 0x00, 0x0000, false)
top_reset() = Top((sm_reset(), sm_reset(), sm_reset(), sm_reset()), 0x00, 0x00000000, 0xffffffff, 0x1f, host_reset(), 0x0000, 0x0000, 0x0000, 0x0000,
                  0x00000000, 0x00,
                  0x00, 0x00000000, loom_reset(), cop_reset(), lpe_reset(), bist_reset(), 0x02, radio_reset())

# ------------------------------------------------------------------------------------------------------------------
# Bit helpers
# ------------------------------------------------------------------------------------------------------------------
# thermometer masks of the n low bits (a comparator per bit, cheaper than a shifter)
@inline function mask32(n::UInt8)
    m = 0x00000000
    for k in 0:31
        m = UInt8(k) < n ? m | (UInt32(1) << k) : m
    end
    return m
end
@inline function mask16(n::UInt8)
    m = 0x0000
    for k in 0:15
        m = UInt8(k) < n ? m | (UInt16(1) << k) : m
    end
    return m
end
# rotl32(mask32(n), b) without a shifter: bit k is set when (k - b) mod 32 < n, i.e. the thermometer of the end
# b + n minus the thermometer of the start b (wrapping past bit 31). Three comparator banks, no shifter. Not used in
# pw_step: in the full design it saves no area after synthesis (docs/OPERATOR_SHARING.md); jx/why_shifter.jl.
@inline function rotmask32(n::UInt8, b::UInt8)
    bb = b & 0x1f
    n >= 0x20 && return 0xffffffff
    e = bb + n                                   # <= 62
    lo = mask32(bb)
    return e <= 0x20 ? mask32(e) & ~lo : ~lo | mask32(e - 0x20)
end
@inline rotl32(x::UInt32, b::UInt8) = (x << (b & 0x1f)) | (x >> ((0x20 - (b & 0x1f)) & 0x3f))
@inline rotr32(x::UInt32, b::UInt8) = (x >> (b & 0x1f)) | (x << ((0x20 - (b & 0x1f)) & 0x3f))
@inline bit(x::UInt32, k) = ((x >> k) & 0x00000001) != 0x00000000
@inline bit16(x::UInt16, k) = ((x >> k) & 0x0001) != 0x0000

@inline function brev16(x::UInt16)
    x = ((x >> 1) & 0x5555) | ((x & 0x5555) << 1)
    x = ((x >> 2) & 0x3333) | ((x & 0x3333) << 2)
    x = ((x >> 4) & 0x0F0F) | ((x & 0x0F0F) << 4)
    return (x >> 8) | (x << 8)
end

@inline function parity16(x::UInt16)
    x = x ⊻ (x >> 8); x = x ⊻ (x >> 4); x = x ⊻ (x >> 2); x = x ⊻ (x >> 1)
    return x & 0x0001
end

# One CRC step. Reflected form (LSB-first, register shifts right, CRC right-aligned) or MSB-first form with the CRC
# left-aligned in the 32-bit register (poly, init and result are `<< (32 - width)`).
@inline function crc_bit(crc::UInt32, b::Bool, poly::UInt32, msb::Bool)
    if msb
        fb = bit(crc, 31) ⊻ b
        c2 = crc << 1
        return fb ? c2 ⊻ poly : c2
    else
        fb = bit(crc, 0) ⊻ b
        c2 = crc >> 1
        return fb ? c2 ⊻ poly : c2
    end
end

# ------------------------------------------------------------------------------------------------------------------
# FIFO
# ------------------------------------------------------------------------------------------------------------------
@inline fifo_head(f::Fifo) = f.d[Int(f.rp & 0x03) + 1]

# Apply one push and/or one pop (callers check full / empty against the current occupancy).
@inline function fifo_update(f::Fifo, push::Bool, pdata::UInt16, pop::Bool, clear::Bool)
    d = push ? Base.setindex(f.d, pdata, Int(f.wp & 0x03) + 1) : f.d
    wp = push ? (f.wp + 0x01) & 0x03 : f.wp
    rp = pop ? (f.rp + 0x01) & 0x03 : f.rp
    n = f.n + (push ? 0x01 : 0x00) - (pop ? 0x01 : 0x00)
    return clear ? Fifo(d, 0x00, 0x00, 0x00) : Fifo(d, rp, wp, n)
end

# ------------------------------------------------------------------------------------------------------------------
# One state machine, one clock
# ------------------------------------------------------------------------------------------------------------------
struct SMOut
    pv::UInt32         # pin value write data
    pm::UInt32         # pin value write mask
    dv::UInt32         # pin direction write data
    dm::UInt32         # pin direction write mask
    rxpush::Bool
    rxdata::UInt16
    txpop::Bool
    lcmd::Bool         # MOV LCMD: a command for the fast serial lane
    lval::UInt16
end

@inline function gpr(s::SM, code::UInt16)
    c = code & 0x0003
    return c == 0x0000 ? s.x : c == 0x0001 ? s.y : c == 0x0002 ? s.z : s.isr
end

# Field-wise SM constructor with the dynamic fields replaced (the configuration and FIFOs are carried over).
@inline smdyn(s::SM, en, valid, stalled, pc, dly, divcnt, divacc, x, y, z, isr, isrc, osr, osrc, crc, fz, fc) =
    SM(en, valid, stalled, pc, dly, divcnt, divacc, x, y, z, isr, isrc, osr, osrc, crc, fz, fc, s.tx, s.rx, s.divint,
       s.divfrac, s.pinctrl, s.wrap, s.emisc, s.shiftctrl, s.crcpoly, s.crcmsb, s.crcchk)

function sm_step(s::SM, ins::UInt32, insb::UInt32, insc::UInt8, pins::UInt32, pout::UInt32, time::UInt32, lstat::UInt16, llen::UInt16)
    nop = SMOut(0x00000000, 0x00000000, 0x00000000, 0x00000000, false, 0x0000, false, false, 0x0000)
    # ---- clock divider ----
    tick = s.divcnt == 0x0000
    acc2 = s.divacc + s.divfrac
    carry = acc2 < s.divacc
    reload = (s.divint == 0x0000 ? 0x0000 : s.divint - 0x0001) + (carry ? 0x0001 : 0x0000)
    divcnt = tick ? reload : s.divcnt - 0x0001
    divacc = tick ? acc2 : s.divacc
    if !s.en || !s.valid || !tick || s.dly != 0x00
        # stopped: nothing; first cycle after start: the SRAM reads instr[pc]; between ticks: count; delay: count down
        run = s.en && s.valid
        return smdyn(s, s.en, s.en, s.stalled, s.pc, (run && tick && s.dly != 0x00) ? s.dly - 0x01 : s.dly,
                     run ? divcnt : s.divcnt, run ? divacc : s.divacc, s.x, s.y, s.z, s.isr, s.isrc, s.osr, s.osrc,
                     s.crc, s.fz, s.fc), nop
    end

    # ---- configuration ----
    pc_ = s.pinctrl
    out_base = UInt8(pc_ & 0x1f); out_count = UInt8((pc_ >> 5) & 0x3f)
    set_base = UInt8((pc_ >> 11) & 0x1f); set_count = UInt8((pc_ >> 16) & 0x07)
    side_base = UInt8((pc_ >> 19) & 0x1f); side_count = UInt8((pc_ >> 24) & 0x07)
    in_base = UInt8((pc_ >> 27) & 0x1f)
    wrap_bottom = UInt8(s.wrap & 0x00ff); wrap_top = UInt8(s.wrap >> 8)
    jmp_pin = s.emisc & 0x1f; side_pindir = (s.emisc & 0x20) != 0x00
    sc = s.shiftctrl
    in_right = bit16(sc, 0); out_right = bit16(sc, 1); autopush = bit16(sc, 2); autopull = bit16(sc, 3)
    pth = UInt8((sc >> 4) & 0x001f); push_th = (pth == 0x00 || pth > 0x10) ? 0x10 : pth
    lth = UInt8((sc >> 9) & 0x001f); pull_th = (lth == 0x00 || lth > 0x10) ? 0x10 : lth

    # ---- decode ----
    op = UInt8((ins >> 27) & 0x1f)
    se = bit(ins, 26)
    sv = (ins >> 21) & 0x0000001f
    dl = UInt8((ins >> 16) & 0x1f)
    f = UInt16(ins & 0x0000ffff)
    fb = UInt16(~insb & 0x0000ffff)                 # the same field from the duplicate register
    fl = (f & 0xffe0) | UInt16(insc & 0x1f)         # bits 0-4 from the third copy (JMP, WAIT, SET, PIN)
    seqpc = s.pc == wrap_top ? wrap_bottom : s.pc + 0x01

    in_pins = UInt16(rotr32(pins, in_base) & 0x0000ffff)
    txe = s.tx.n == 0x00; rxf = s.rx.n == 0x04

    x = s.x; y = s.y; z = s.z
    isr = s.isr; isrc = s.isrc; osr = s.osr; osrc = s.osrc
    crc = s.crc; fz = s.fz; fc = s.fc
    npc = seqpc
    stall = false
    halt = false
    wsel = 0x00; wdata = 0x0000; wbase = 0x00; wcount = 0x00   # the shared pin-write port (1 pins, 2 pindirs)
    rxpush = false; rxdata = 0x0000; txpop = false
    lcmd = false; lval = 0x0000
    crc_go = false; crc_b = false
    ydec = false                                                # Y-- (JMP Y-- or WAIT timeout count)

    if op == 0x00                                   # JMP cond, target
        cond = (f >> 12) & 0x000f
        tgt = UInt8(fl & 0x00ff)
        take = cond == 0x0 ? true :
               cond == 0x1 ? x == 0x0000 :
               cond == 0x2 ? x != 0x0000 :
               cond == 0x3 ? y == 0x0000 :
               cond == 0x4 ? y != 0x0000 :
               cond == 0x5 ? x != y :
               cond == 0x6 ? bit(pins, jmp_pin) :
               cond == 0x7 ? osrc < pull_th :
               cond == 0x8 ? !bit(pins, jmp_pin) :
               cond == 0x9 ? fz :
               cond == 0xa ? !fz :
               cond == 0xb ? fc :
               cond == 0xc ? !fc :
               cond == 0xd ? !txe :
               cond == 0xe ? z != 0x0000 : crc == s.crcchk
        x = cond == 0x2 ? x - 0x0001 : x
        ydec = cond == 0x4
        z = cond == 0xe ? z - 0x0001 : z
        npc = take ? tgt : seqpc
    elseif op == 0x01                               # WAIT pol, src, idx [, timeout on Y]
        pol = bit16(f, 15)
        rel = bit16(f, 13)
        tmo = bit16(f, 12)
        idx = UInt8(fl & 0x001f)
        pval = bit(rel ? rotr32(pins, in_base) : pins, idx)
        if pval == pol
            fc = tmo ? false : fc
        elseif tmo && y == 0x0000
            fc = true
        else
            stall = true
            ydec = tmo
        end
    elseif op == 0x02                               # IN src, count
        src = (fb >> 13) & 0x0007
        cnt = UInt8(fb & 0x000f); n = cnt == 0x00 ? 0x10 : cnt
        d = src == 0x0 ? in_pins : src == 0x1 ? x : src == 0x2 ? y : src == 0x3 ? 0x0000 :
            src == 0x4 ? z : src == 0x5 ? UInt16(time & 0x0000ffff) : src == 0x6 ? isr : osr
        dm_ = d & mask16(n)
        nisr = n == 0x10 ? dm_ : in_right ? (isr >> n) | (dm_ << (0x10 - n)) : (isr << n) | dm_
        nc = isrc + n; nc = nc > 0x10 ? 0x10 : nc
        crc_go = bit16(fb, 12); crc_b = bit16(dm_, 0)
        if autopush && nc >= push_th
            if rxf
                stall = true; crc_go = false
            else
                rxpush = true; rxdata = nisr; isr = 0x0000; isrc = 0x00
            end
        else
            isr = nisr; isrc = nc
        end
    elseif op == 0x03                               # OUT dst, count [, exchange: also shift `count` bits in]
        dst = (fb >> 13) & 0x0007
        cnt = UInt8(fb & 0x000f); n = cnt == 0x00 ? 0x10 : cnt
        xin = bit16(fb, 11)                         # XCHG: the pins are sampled in the same step (as they were
                                                    # before this step's own write), into ISR, without autopush
        refill = autopull && osrc >= pull_th
        if refill && txe
            stall = true
        else
            o0 = refill ? fifo_head(s.tx) : osr
            c0 = refill ? 0x00 : osrc
            txpop = refill
            data = n == 0x10 ? o0 : out_right ? o0 & mask16(n) : o0 >> (0x10 - n)
            osr = n == 0x10 ? 0x0000 : out_right ? o0 >> n : o0 << n
            nc = c0 + n; osrc = nc > 0x10 ? 0x10 : nc
            crc_go = bit16(fb, 12); crc_b = bit16(data, 0)
            if dst == 0x0
                wsel = 0x01; wdata = data; wbase = out_base; wcount = out_count
            elseif dst == 0x1
                x = data
            elseif dst == 0x2
                y = data
            elseif dst == 0x4
                wsel = 0x02; wdata = data; wbase = out_base; wcount = out_count
            elseif dst == 0x5
                npc = UInt8(data & 0x00ff)
            elseif dst == 0x6
                isr = data; isrc = n
            elseif dst == 0x7
                z = data
            end
            if xin
                dmx = in_pins & mask16(n)
                isr = n == 0x10 ? dmx : in_right ? (isr >> n) | (dmx << (0x10 - n)) : (isr << n) | dmx
                ncx = isrc + n; isrc = ncx > 0x10 ? 0x10 : ncx
            end
        end
    elseif op == 0x04                               # PUSH [iffull] [block]
        iffull = bit16(f, 6); blk = bit16(f, 5)
        if iffull && isrc < push_th
        elseif rxf
            stall = blk
            isr = blk ? isr : 0x0000; isrc = blk ? isrc : 0x00
        else
            rxpush = true; rxdata = isr; isr = 0x0000; isrc = 0x00
        end
    elseif op == 0x05                               # PULL [ifempty] [block]
        ifempty = bit16(f, 6); blk = bit16(f, 5)
        if ifempty && osrc < pull_th
        elseif txe
            stall = blk
            osr = blk ? osr : x; osrc = blk ? osrc : 0x00
        else
            txpop = true; osr = fifo_head(s.tx); osrc = 0x00
        end
    elseif op == 0x06                               # MOV dst, op, src
        dst = (fb >> 12) & 0x000f
        mop = (fb >> 10) & 0x0003
        src = fb & 0x000f
        st = UInt16(s.tx.n) | (UInt16(s.rx.n) << 4) | (fz ? 0x0100 : 0x0000) | (fc ? 0x0200 : 0x0000)
        d = src == 0x0 ? in_pins : src == 0x1 ? x : src == 0x2 ? y : src == 0x3 ? z : src == 0x4 ? UInt16(pins >> 16) :
            src == 0x5 ? isr : src == 0x6 ? osr : src == 0x7 ? 0x0000 : src == 0x8 ? st :
            src == 0x9 ? UInt16(crc & 0x0000ffff) : src == 0xa ? UInt16(time & 0x0000ffff) :
            src == 0xb ? UInt16(pins & 0x0000ffff) : src == 0xc ? UInt16(s.pc) : src == 0xe ? lstat : src == 0xf ? llen : UInt16(crc >> 16)
        v = mop == 0x1 ? ~d : mop == 0x2 ? brev16(d) : mop == 0x3 ? bswap(d) : d
        if dst == 0x0
            wsel = 0x01; wdata = v; wbase = out_base; wcount = out_count
        elseif dst == 0x1
            x = v
        elseif dst == 0x2
            y = v
        elseif dst == 0x3
            z = v
        elseif dst == 0x5
            isr = v; isrc = 0x00
        elseif dst == 0x6
            osr = v; osrc = 0x00
        elseif dst == 0x7
            npc = UInt8(v & 0x00ff)
        elseif dst == 0x8
            wsel = 0x02; wdata = v; wbase = out_base; wcount = out_count
        elseif dst == 0x9
            crc = UInt32(v)
        elseif dst == 0xa
            crc = (crc & 0x0000ffff) | (UInt32(v) << 16)
        elseif dst == 0xb
            lcmd = true; lval = v
        end
    elseif op == 0x07                               # SET dst, imm13
        dst = (f >> 13) & 0x0007
        imm = fl & 0x1fff
        if dst == 0x0
            wsel = 0x01; wdata = imm; wbase = set_base; wcount = set_count
        elseif dst == 0x1
            x = imm
        elseif dst == 0x2
            y = imm
        elseif dst == 0x3
            z = imm
        elseif dst == 0x5
            wsel = 0x02; wdata = imm; wbase = set_base; wcount = set_count
        end
    elseif op == 0x08                               # PIN kind, pin, value (absolute pin index)
        kind = (f >> 14) & 0x0003
        p = UInt8(fl & 0x001f)
        wbase = p; wcount = 0x01
        wsel = kind == 0x1 ? 0x02 : 0x01
        wdata = kind == 0x2 ? (bit(pout, p) ? 0x0000 : 0x0001) : (bit16(f, 8) ? 0x0001 : 0x0000)
    elseif op == 0x09                               # ALU aop, dst, src|imm8
        aop = (fb >> 12) & 0x000f
        dsel = (fb >> 10) & 0x0003
        a = gpr(s, dsel)
        b = bit16(fb, 9) ? (fb & 0x00ff) : gpr(s, fb)
        sum = a + b
        dif = a - b
        r = aop == 0x0 ? sum : aop == 0x1 ? dif : aop == 0x2 ? a & b : aop == 0x3 ? a | b :
            aop == 0x4 ? a ⊻ b : aop == 0x5 ? a << (b & 0x000f) : aop == 0x6 ? a >> (b & 0x000f) :
            aop == 0x7 ? dif : aop == 0x8 ? a & b : aop == 0x9 ? parity16(b) : aop == 0xa ? b : a
        cy = aop == 0x0 ? sum < a : (aop == 0x1 || aop == 0x7) ? a < b :
             aop == 0x5 ? bit16(a, 0x10 - (b & 0x000f)) && (b & 0x000f) != 0x0000 :
             aop == 0x6 ? bit16(a, (b & 0x000f) - 0x0001) && (b & 0x000f) != 0x0000 : false
        wr = !(aop == 0x7 || aop == 0x8) && aop <= 0xa
        fz = r == 0x0000
        fc = cy
        x = (wr && dsel == 0x0) ? r : x
        y = (wr && dsel == 0x1) ? r : y
        z = (wr && dsel == 0x2) ? r : z
        isr = (wr && dsel == 0x3) ? r : isr
    elseif op == 0x0a                               # CRC src  (feeds bit 0 of src)
        src = (f >> 13) & 0x0007
        crc_go = true
        crc_b = bit16(src == 0x0 ? x : src == 0x1 ? y : src == 0x2 ? z : src == 0x3 ? isr : src == 0x4 ? osr :
                      src == 0x5 ? in_pins : 0x0000, 0)
    elseif op == 0x0b                               # HALT
        halt = true
        npc = s.pc
    end

    crc = crc_go ? crc_bit(s.crc, crc_b, s.crcpoly, s.crcmsb) : crc
    y = ydec ? s.y - 0x0001 : y

    # the shared pin-write port: one rotator pair for OUT / MOV / SET / PIN
    wm = rotl32(mask32(wcount) & 0x0000ffff, wbase)
    wv = rotl32(UInt32(wdata), wbase) & wm
    pv = wsel == 0x01 ? wv : 0x00000000; pm = wsel == 0x01 ? wm : 0x00000000
    dv = wsel == 0x02 ? wv : 0x00000000; dm = wsel == 0x02 ? wm : 0x00000000

    # side-set (applied on every attempt, even when stalled; overrides the instruction's own pin write)
    if se && side_count != 0x00
        smask = rotl32(mask32(side_count), side_base)
        sval = rotl32(sv, side_base) & smask
        if side_pindir
            dv = (dv & ~smask) | sval; dm = dm | smask
        else
            pv = (pv & ~smask) | sval; pm = pm | smask
        end
    end

    if stall
        # a stalled instruction applies only its side-set and the WAIT timeout count (no stalling instruction
        # writes pins itself)
        return smdyn(s, true, true, true, s.pc, 0x00, divcnt, divacc, s.x, y, s.z, s.isr, s.isrc, s.osr, s.osrc,
                     s.crc, s.fz, s.fc), SMOut(pv, pm, dv, dm, false, 0x0000, false, false, 0x0000)
    end
    return smdyn(s, !halt, !halt, false, npc, dl, divcnt, divacc, x, y, z, isr, isrc, osr, osrc, crc, fz, fc),
           SMOut(pv, pm, dv, dm, rxpush, rxdata, txpop, lcmd, lval)
end

# ------------------------------------------------------------------------------------------------------------------
# Fast serial lane, one clock
# ------------------------------------------------------------------------------------------------------------------
struct LoomMem
    rd::Bool           # read buffer word `addr` (data in the next clock)
    wr::Bool           # write `data` to buffer word `addr`
    addr::UInt16       # 10-bit SRAM word address
    data::UInt32
end

@inline sat16(x::UInt16) = x == 0xffff ? x : x + 0x0001
@inline crcmask(nb::UInt8) = nb == 0x01 ? 0x000000ff : nb == 0x02 ? 0x0000ffff : nb == 0x03 ? 0x00ffffff : 0xffffffff

# pins: synchronised pin space (sampled at the rising edge); epins: the same sampled half a clock earlier, at the
# falling edge (the receiver works in half-clock steps); m: SRAM read data (for a read issued last clock); id3: the
# program quarter whose fetch slot this is; free: that quarter's SM is stopped and the host is not using the slot.
function loom_step(l::Loom, pins::UInt32, epins::UInt32, m::UInt32, id3::UInt8, free::Bool)
    md = l.mode
    code = UInt8(md & 0x00000003)
    inv = bit(md, 2); stuff = bit(md, 3); tcrcen = bit(md, 4)
    cb = UInt8((md >> 5) & 0x00000007); cbytes = cb == 0x00 ? 0x04 : cb
    per = UInt8((md >> 16) & 0x000000ff)
    win = UInt16((md >> 24) & 0x000000ff)
    manch = code == 0x02; nrzi = code == 0x01
    ev = l.eop
    lv1 = UInt8(ev & 0x00000003); u1 = UInt8((ev >> 2) & 0x0000003f)
    lv2 = UInt8((ev >> 8) & 0x00000003); u2 = UInt8((ev >> 10) & 0x0000003f)
    tmo = UInt16(ev >> 16)

    # ---- transmit ----
    tst = l.tst; taddr = l.taddr; tbits = l.tbits; tskip = l.tskip; tsh = l.tsh; tshn = l.tshn
    tnext = l.tcap ? m : l.tnext
    tnv = l.tcap ? true : l.tnv
    tcrcph = l.tcrcph; tcrc = l.tcrc; tcnt = l.tcnt; thalf = l.thalf; tbit = l.tbit; tlev = l.tlev
    tones = l.tones; tecnt = l.tecnt; tp = l.tp; tn = l.tn
    if tst == 0x01 && tnv                                # loading: start once the first word is in (the first
        tsh = tnext; tshn = 0x20; tnv = false; tst = 0x02; tcnt = 0x00; thalf = false   # unit goes out now)
    end
    if tst == 0x02                                       # data and CRC
        if tcnt != 0x00
            tcnt = tcnt - 0x01
        else
            tcnt = per
            if manch && thalf                            # second half of a Manchester bit: the bit itself
                tp = tbit ⊻ inv; tn = !tp; thalf = false
            else
                b = false; send = true
                if stuff && tones == 0x06                # a stuffed zero
                    tones = 0x00
                else
                    if !tcrcph && tbits == 0x0000 && tcrcen
                        tcrcph = true; tsh = ~tcrc & crcmask(cbytes); tshn = cbytes << 3
                    end
                    if (tcrcph && tshn == 0x00) || (!tcrcph && tbits == 0x0000)
                        send = false                     # done: end-of-packet states
                        tst = u1 != 0x00 ? 0x03 : u2 != 0x00 ? 0x04 : 0x00
                        tecnt = u1 != 0x00 ? u1 - 0x01 : u2 - 0x01
                        lvx = u1 != 0x00 ? lv1 : lv2
                        tp = (lvx & 0x01) != 0x00; tn = (lvx & 0x02) != 0x00
                    else
                        if !tcrcph && tshn == 0x00
                            tsh = tnext; tshn = 0x20; tnv = false
                        end
                        b = bit(tsh, 0); tsh = tsh >> 1; tshn = tshn - 0x01
                        if !tcrcph
                            tbits = tbits - 0x0001
                            if tskip == 0x0000
                                tcrc = crc_bit(tcrc, b, l.crcpoly, false)
                            else
                                tskip = tskip - 0x0001
                            end
                        end
                        tones = b ? (tones == 0x07 ? tones : tones + 0x01) : 0x00
                    end
                end
                if send
                    tlev = nrzi ? (b ? tlev : !tlev) : tlev
                    line = manch ? !b : nrzi ? tlev : b
                    tp = line ⊻ inv; tn = !tp; tbit = b; thalf = manch
                end
            end
        end
    elseif tst == 0x03 || tst == 0x04                    # end-of-packet line states, in units
        if tcnt != 0x00
            tcnt = tcnt - 0x01
        else
            tcnt = per
            if tecnt != 0x00
                tecnt = tecnt - 0x01
            elseif tst == 0x03 && u2 != 0x00
                tst = 0x04; tecnt = u2 - 0x01
                tp = (lv2 & 0x01) != 0x00; tn = (lv2 & 0x02) != 0x00
            else
                tst = 0x00
            end
        end
    end

    # ---- receive ----
    ps = l.pinsel
    rpin = UInt8((ps >> 16) & 0x0000001f); rpin2 = UInt8((ps >> 24) & 0x0000001f)
    rraw = bit(pins, rpin)
    r = rraw ⊻ inv                                       # late half (rising-edge sample)
    re = bit(epins, rpin) ⊻ inv                          # early half (falling-edge sample)
    se0 = bit(ps, 29) && !rraw && !bit(pins, rpin2)
    e1 = re != l.rprev; e2 = r != re
    ridle = (e1 || e2) ? 0x0000 : sat16(l.ridle)
    # timing: `ridle >= tmo` with the compare taken from registers (0 >= tmo only when tmo == 0), so the 16-bit
    # compare runs beside the RX pin mux and edge detect instead of after them
    idle_hit = (e1 || e2) ? (tmo == 0x0000) : (sat16(l.ridle) >= tmo)
    # counters in half-clock steps: the early sample, then the late one. A bit is decided in at most one half.
    perh = (UInt16(per) + 0x0001) << 1
    bitv = false; b = false; rlev = l.rlev
    if manch
        # rcnt = 0x0100 + half-clocks since the predicted mid-bit edge. An edge at least `win` after the prediction
        # is the next mid-bit edge (the bit is the level after it); the prediction then moves by half the error
        # (a first-order clock recovery loop, so one jittered edge does not shift the next window by its full error).
        pb = (UInt16(per) + 0x0001) << 2                 # bit period in half-clocks
        c1 = l.rcnt >= 0x7fff ? 0x7fff : l.rcnt + 0x0001
        a1 = e1 && c1 >= 0x0100 + win
        n1 = (c1 + 0x0100 - pb) >> 1
        c1b = a1 ? (n1 > 0x0100 + pb ? 0x0100 + pb : n1) : c1
        c2 = c1b >= 0x7fff ? 0x7fff : c1b + 0x0001
        a2 = e2 && c2 >= 0x0100 + win
        n2 = (c2 + 0x0100 - pb) >> 1
        bitv = a1 || a2
        b = a2 ? r : re
        rcnt = a2 ? (n2 > 0x0100 + pb ? 0x0100 + pb : n2) : c2
    else                                                 # restart the bit phase at each edge, sample at win
        c1 = e1 ? 0x0000 : (l.rcnt + 0x0001 == perh ? 0x0000 : l.rcnt + 0x0001)
        s1 = c1 == win
        c2 = e2 ? 0x0000 : (c1 + 0x0001 == perh ? 0x0000 : c1 + 0x0001)
        s2 = c2 == win
        bitv = s1 || s2
        lvl = s2 ? r : re
        b = nrzi ? lvl == l.rlev : lvl
        rlev = bitv ? lvl : l.rlev
        rcnt = c2
    end
    rarm = l.rarm; ract = l.ract; rdone = l.rdone; rcrcok = l.rcrcok; rovf = l.rovf; rserr = l.rserr
    raddr = l.raddr; rsh = l.rsh; rw = l.rw; rwn = l.rwn; rq = l.rq; rqv = l.rqv; rfin = l.rfin
    rbits = l.rbits; rcrc = l.rcrc; rones = l.rones
    # Frame end, second clock: the done flag and the CRC verdict, from registers. (They used to be set in the clock
    # of the frame end from that clock's CRC step: line decode -> destuffing -> CRC -> 32-bit compare -> flag was the
    # longest path into any flag, and its endpoint also needed hold padding.)
    if l.rend
        rdone = true; rcrcok = l.rcrc == l.crcchk
    end
    rend = false

    # ---- buffer port: RX write first, then TX prefetch ----
    # Decided from the state at the start of the clock only, so the SRAM address, data and enables come from
    # registers through a few gates (they used to depend on this clock's receive decode, the longest path on the
    # chip). A word completed in this clock is written in a later slot of its quarter (every 4 clocks).
    mine_r = UInt8((l.raddr >> 8) & 0x0003) == id3
    wpend = l.rqv || (l.rfin && !l.ract)
    wreq = wpend && mine_r && free
    full = l.raddr >= l.rlim                             # past the buffer: the word is dropped, which needs no slot
    wdata = l.rqv ? l.rq : l.rw                          # the last, partial word was right-aligned at the frame end
    mwr = wreq && !full
    if wreq || (wpend && full)
        rovf = rovf || full
        if l.rqv
            rqv = false
        else
            rfin = false
        end
        raddr = full ? raddr : raddr + 0x0001
    end
    mine_t = UInt8((l.taddr >> 8) & 0x0003) == id3
    mrd = (l.tst == 0x01 || l.tst == 0x02) && !l.tnv && !l.tcap && !l.tcrcph && mine_t && free && !wreq
    maddr = mrd ? (l.taddr & 0x03ff) : (l.raddr & 0x03ff)
    taddr = mrd ? taddr + 0x0001 : taddr

    if rarm && bitv
        if stuff && rones == 0x06                        # drop a stuffed zero
            rserr = rserr || (b && ract)
            rones = 0x00
        else
            rones = b ? (rones == 0x07 ? rones : rones + 0x01) : 0x00
            if !ract
                rsh = (rsh >> 1) | (b ? 0x80000000 : 0x00000000)
                if (rsh & l.smask) == l.sync
                    ract = true; rw = 0x00000000; rwn = 0x00; rbits = 0x0000; rcrc = l.crcinit; rones = 0x00
                end
            else
                rcrc = rbits >= (UInt16((md >> 12) & 0x0000000f) << 3) ? crc_bit(rcrc, b, l.crcpoly, false) : rcrc
                rw = (rw >> 1) | (b ? 0x80000000 : 0x00000000)
                rwn = rwn + 0x01; rbits = sat16(rbits)
                if rwn == 0x20
                    rovf = rovf || rqv
                    rq = rqv ? rq : rw
                    rqv = true; rwn = 0x00
                end
            end
        end
    end
    if rarm && ract && (idle_hit || se0)                 # end of frame
        ract = false; rarm = false; rend = true; rfin = rwn != 0x00
        rw = rw >> ((0x20 - rwn) & 0x1f)                 # right-align the partial word for its buffer write
    end

    nl = Loom(l.mode, l.pinsel, l.sync, l.smask, l.eop, l.crcpoly, l.crcinit, l.crcchk,
              tst, taddr, tbits, tskip, tsh, tshn, tnext, tnv, mrd, tcrcph, tcrc, tcnt, thalf, tbit, tlev, tones,
              tecnt, tp, tn,
              rarm, ract, rdone, rcrcok, rovf, rserr, raddr, l.rlim, rsh, rw, rwn, rq, rqv, rfin, rbits, rcrc,
              rcnt, ridle, r, rlev, rones, l.tstart, rend)
    return nl, LoomMem(mrd, mwr, maddr, wdata)
end

@inline loom_status(l::Loom) = UInt32(l.tst != 0x00) | (UInt32(l.rarm) << 1) | (UInt32(l.ract) << 2) |
                               (UInt32(l.rdone) << 3) | (UInt32(l.rcrcok) << 4) | (UInt32(l.rovf) << 5) |
                               (UInt32(l.rserr) << 6) | (UInt32(l.rbits) << 16)

function loom_read(l::Loom, r::UInt8)
    return r == 0x08 ? l.mode : r == 0x09 ? l.pinsel :
           r == 0x0a ? (UInt32(l.taddr) | (UInt32(l.tstart) << 16)) :
           r == 0x0b ? (UInt32(l.raddr) | (UInt32(l.rlim) << 16)) :
           r == 0x0c ? l.sync : r == 0x0d ? l.smask : r == 0x0e ? l.eop : r == 0x0f ? loom_status(l) :
           r == 0x10 ? l.crcpoly : r == 0x11 ? l.crcinit : l.crcchk
end

# Start a transmit of `nbytes` from buffer word `start`.
@inline function loom_tx(l::Loom, start::UInt16, nbytes::UInt16)
    sk = UInt16((l.mode >> 8) & 0x0000000f) << 3
    return Loom(l.mode, l.pinsel, l.sync, l.smask, l.eop, l.crcpoly, l.crcinit, l.crcchk,
                0x01, start & 0x03ff, (nbytes & 0x0fff) << 3, sk, 0x00000000, 0x00, l.tnext, false, false, false,
                l.crcinit, 0x00, false, false, true, 0x00, 0x00, l.tp, l.tn,
                l.rarm, l.ract, l.rdone, l.rcrcok, l.rovf, l.rserr, l.raddr, l.rlim, l.rsh, l.rw, l.rwn, l.rq, l.rqv,
                l.rfin, l.rbits, l.rcrc, l.rcnt, l.ridle, l.rprev, l.rlev, l.rones, start & 0x03ff, l.rend)
end

# Arm the receiver: frame data from buffer word `start` up to (not including) `lim`. The sync search register starts
# as ~sync, so it cannot match before enough real bits have come in.
@inline function loom_rx(l::Loom, start::UInt16, lim::UInt16)
    return Loom(l.mode, l.pinsel, l.sync, l.smask, l.eop, l.crcpoly, l.crcinit, l.crcchk,
                l.tst, l.taddr, l.tbits, l.tskip, l.tsh, l.tshn, l.tnext, l.tnv, l.tcap, l.tcrcph, l.tcrc, l.tcnt,
                l.thalf, l.tbit, l.tlev, l.tones, l.tecnt, l.tp, l.tn,
                true, false, false, false, false, false, start & 0x03ff, lim & 0x07ff, ~l.sync, 0x00000000, 0x00,
                0x00000000, false, false, 0x0000, l.rcrc, l.rcnt, l.ridle, l.rprev, l.rlev, 0x00, l.tstart, false)
end

# Host register write (global r = 8..18) and state-machine command (MOV LCMD, v).
function loom_cmd(l::Loom, hw::Bool, r::UInt8, v::UInt32, sc::Bool, sv::UInt16)
    n = l
    if sc && bit16(sv, 15)
        n = loom_tx(n, n.tstart, sv & 0x0fff)
    elseif sc && bit16(sv, 14)                          # an SM arms the receiver up to the end of that quarter
        n = loom_rx(n, sv & 0x03ff, (sv & 0x0300) + 0x0100)
    end
    if hw
        mode = r == 0x08 ? v : n.mode; pinsel = r == 0x09 ? v : n.pinsel
        sync = r == 0x0c ? v : n.sync; smask = r == 0x0d ? v : n.smask; eop = r == 0x0e ? v : n.eop
        cp = r == 0x10 ? v : n.crcpoly; ci = r == 0x11 ? v : n.crcinit; cc = r == 0x12 ? v : n.crcchk
        abort_t = r == 0x0f && bit(v, 31); abort_r = r == 0x0f && bit(v, 30)
        n = Loom(mode, pinsel, sync, smask, eop, cp, ci, cc,
                 abort_t ? 0x00 : n.tst, n.taddr, n.tbits, n.tskip, n.tsh, n.tshn, n.tnext, n.tnv, n.tcap, n.tcrcph,
                 n.tcrc, n.tcnt, n.thalf, n.tbit, n.tlev, n.tones, n.tecnt, n.tp, n.tn,
                 abort_r ? false : n.rarm, abort_r ? false : n.ract, n.rdone, n.rcrcok, n.rovf, n.rserr, n.raddr,
                 n.rlim, n.rsh, n.rw, n.rwn, n.rq, n.rqv, n.rfin, n.rbits, n.rcrc, n.rcnt, n.ridle, n.rprev, n.rlev,
                 n.rones, r == 0x0a ? UInt16((v >> 16) & 0x000003ff) : n.tstart, n.rend)
        if r == 0x0a && bit(v, 31)
            n = loom_tx(n, UInt16((v >> 16) & 0x000003ff), UInt16(v & 0x00000fff))
        elseif r == 0x0b && bit(v, 31)
            n = loom_rx(n, UInt16(v & 0x000003ff), UInt16((v >> 16) & 0x000007ff))
        end
    end
    return n
end

# ------------------------------------------------------------------------------------------------------------------
# Host register file
# ------------------------------------------------------------------------------------------------------------------
@inline is_imem(a::UInt16) = (a >> 10) == 0x0000
@inline is_smreg(a::UInt16) = (a >> 6) == 0x0010
@inline is_glob(a::UInt16) = (a >> 5) == 0x0024          # 0x480-0x49F
@inline is_lpe(a::UInt16) = (a >> 4) == 0x004a           # 0x4A0-0x4AF: learned protocol engine

function sm_read(s::SM, r::UInt16)
    return r == 0x0 ? (UInt32(s.en) | (UInt32(s.stalled) << 2) | (UInt32(s.pc) << 8) | (UInt32(s.dly) << 16)) :
           r == 0x1 ? (UInt32(s.divint) << 16) | (UInt32(s.divfrac) << 8) : r == 0x2 ? s.pinctrl :
           r == 0x3 ? UInt32(s.wrap) | (UInt32(s.emisc) << 16) : r == 0x4 ? UInt32(s.shiftctrl) :
           r == 0x5 ? UInt32(s.tx.n) :
           # RX: the head word in [15:0] and the FIFO level before this pop in [18:16] (0: the word is not valid), so
           # a host can read the FIFO in one streaming transfer until the level is 0
           r == 0x6 ? ((s.rx.n == 0x00 ? 0x00000000 : UInt32(fifo_head(s.rx))) | (UInt32(s.rx.n) << 16)) :
           r == 0x7 ? (UInt32(s.tx.n) | (UInt32(s.rx.n) << 8) | (UInt32(s.fz) << 16) | (UInt32(s.fc) << 17)) :
           r == 0x8 ? s.crcpoly : r == 0x9 ? s.crc : r == 0xa ? (s.crcmsb ? 0x00000020 : 0x00000000) :
           r == 0xb ? s.crcchk : r == 0xc ? UInt32(s.x) : r == 0xd ? UInt32(s.y) : r == 0xe ? UInt32(s.z) :
           (UInt32(s.isr) << 16) | UInt32(s.osr)
end

# Host write to SM register r (applied after the SM's own update `s`, so the host wins).
function sm_write(s::SM, r::UInt16, v::UInt32)
    en = s.en; valid = s.valid; stalled = s.stalled; pc = s.pc; dly = s.dly
    isr = s.isr; osr = s.osr; isrc = s.isrc; osrc = s.osrc; tx = s.tx; rx = s.rx
    divint = s.divint; divfrac = s.divfrac; pinctrl = s.pinctrl; wrap = s.wrap; emisc = s.emisc
    shiftctrl = s.shiftctrl; crcpoly = s.crcpoly; crc = s.crc; crcmsb = s.crcmsb; crcchk = s.crcchk
    x = s.x; y = s.y; z = s.z; divcnt = s.divcnt; divacc = s.divacc
    v16 = UInt16(v & 0x0000ffff)
    if r == 0x0
        en = bit(v, 0)
        if bit(v, 1)                                # restart at pc = v[15:8]
            pc = UInt8((v >> 8) & 0x000000ff); valid = false; dly = 0x00; stalled = false
            isr = 0x0000; isrc = 0x00; osrc = 0x10; divcnt = 0x0000; divacc = 0x00
        end
        if bit(v, 2)
            tx = fifo_update(tx, false, 0x0000, false, true)
            rx = fifo_update(rx, false, 0x0000, false, true)
        end
        valid = en && valid
    elseif r == 0x1
        divint = UInt16(v >> 16); divfrac = UInt8((v >> 8) & 0x000000ff)
    elseif r == 0x2
        pinctrl = v
    elseif r == 0x3
        wrap = v16; emisc = UInt8((v >> 16) & 0x0000003f)
    elseif r == 0x4
        shiftctrl = v16
    elseif r == 0x8
        crcpoly = v
    elseif r == 0x9
        crc = v
    elseif r == 0xa
        crcmsb = bit(v, 5)
    elseif r == 0xb
        crcchk = v
    elseif r == 0xc
        x = v16
    elseif r == 0xd
        y = v16
    elseif r == 0xe
        z = v16
    elseif r == 0xf
        isr = UInt16(v >> 16); osr = v16
    end
    return SM(en, valid, stalled, pc, dly, divcnt, divacc, x, y, z, isr, isrc, osr, osrc, crc, s.fz, s.fc,
              tx, rx, divint, divfrac, pinctrl, wrap, emisc, shiftctrl, crcpoly, crcmsb, crcchk)
end

# ------------------------------------------------------------------------------------------------------------------
# Top-level step
# ------------------------------------------------------------------------------------------------------------------
const PIN_WRITABLE = 0xFF007FFF       # pins 0-14 (pads) and 24-31 (virtual)

function pw_step(s::Top, i::TopIn)
    h = s.host
    # ---- pins seen by the state machines (synchronised inputs) ----
    ui = UInt8(s.s2 >> 8); uio = UInt8(s.s2 & 0x00ff)
    miso = bit(h.tsh, 31)
    pins = UInt32(uio) | ((s.pout & 0x00007f00)) | (miso ? 0x00008000 : 0x00000000) | (UInt32(ui) << 16) |
           (s.pout & 0xff000000)
    epins = UInt32(s.e2 & 0x00ff) | (pins & 0x0000ff00) | (UInt32(s.e2 >> 8) << 16) | (s.pout & 0xff000000)

    # ---- host SPI target (mode 0) on ui[7] = CS_n, ui[6] = SCK, ui[5] = MOSI; MISO on uo[7] ----
    cs_n = bit(UInt32(ui), 7); sck = bit(UInt32(ui), 6); mosi = bit(UInt32(ui), 5)
    rise = sck && !h.sck_q; fall = !sck && h.sck_q
    phase = h.phase; bitc = h.bitc; cmd = h.cmd; addr = h.addr; sh = h.sh; tsh = h.tsh; rbuf = h.rbuf
    ppop = h.ppop
    dopop = false                                          # commit the pending RX FIFO pop this cycle
    hw = false; hwa = 0x0000; hwd = 0x00000000             # host write event
    hr = false; hra = 0x0000                               # host read (load) event
    pre = false; prea = 0x0000                             # program-memory prefetch
    if h.rcap
        rbuf = i.m
    end
    isread = cmd == 0x0b || cmd == 0x1b
    inc = (cmd == 0x02 || cmd == 0x0b) ? 0x0001 : 0x0000
    if cs_n
        phase = 0x00; bitc = 0x00; ppop = 0x00
    elseif rise
        dopop = phase == 0x03 && bitc == 0x00 && ppop != 0x00
        ppop = dopop ? 0x00 : ppop
        sh = (sh << 1) | (mosi ? 0x00000001 : 0x00000000)
        bitc = bitc + 0x01
        if phase == 0x00 && bitc == 0x08
            cmd = UInt8(sh & 0xff); bitc = 0x00
            phase = (cmd == 0x02 || cmd == 0x12 || cmd == 0x0b || cmd == 0x1b) ? 0x01 : 0x04
        elseif phase == 0x01 && bitc == 0x10
            addr = UInt16(sh & 0xffff); bitc = 0x00
            phase = isread ? 0x02 : 0x03
            pre = isread; prea = addr
        elseif phase == 0x02 && bitc == 0x08
            phase = 0x03; bitc = 0x00
        elseif phase == 0x03 && bitc == 0x20
            bitc = 0x00
            if !isread
                hw = true; hwa = addr; hwd = sh; addr = addr + inc
            end
        end
    elseif fall
        if phase == 0x03 && isread && bitc == 0x00
            hr = true; hra = addr
            addr = addr + inc
            pre = true; prea = addr
        else
            tsh = tsh << 1
        end
    end

    # ---- pending host accesses that reach their SM this cycle ----
    slot = s.slot
    id3 = (slot + 0x02) & 0x03                             # the SM fetched this cycle (head two cycles later)
    nxt = s.sm[3]
    pw = h.pw; pwa = h.pwa; pwd = h.pwd; pr = h.pr; pra = h.pra; pp = h.pp
    hsel = pw && is_smreg(pwa) && UInt8((pwa >> 4) & 0x0003) == slot        # SM register write / TX push
    q3 = s.q3                                              # its physical SRAM quarter (QMAP)
    imw = pw && is_imem(pwa) && UInt8((pwa >> 8) & 0x0003) == q3           # program write (dropped if running)
    imr = pr && is_imem(pra) && UInt8((pra >> 8) & 0x0003) == q3 && !imw   # program read
    # an SM register read waits for every earlier host action on the FIFOs (the marked and the pending RX pop)
    smr = pr && is_smreg(pra) && UInt8((pra >> 4) & 0x0003) == slot && h.ppop == 0x00 && pp == 0x00 && !pw
    popnow = pp != 0x00 && (pp & 0x03) == slot

    # ---- the head state machine ----
    head = s.sm[1]
    r1 = sm_step(head, s.ir, s.irb, s.irc, pins, s.pout, s.time, UInt16(loom_status(s.loom) & 0x0000ffff), s.loom.rbits)
    o = r1[2]
    rbuf = smr ? sm_read(head, pra & 0x000f) : rbuf

    # ---- host read data (from the current state; SM registers and program memory come from the prefetch) ----
    gr = hra & 0x001f
    ens = UInt32(s.sm[1].en) | (UInt32(s.sm[2].en) << 1) | (UInt32(s.sm[3].en) << 2) | (UInt32(s.sm[4].en) << 3)
    ens = ((ens << (slot & 0x03)) | (ens >> ((0x04 - (slot & 0x03)) & 0x03))) & 0x0000000f   # ring -> SM order
    gread = gr == 0x0 ? s.pout : gr == 0x1 ? UInt32(s.poe) : gr == 0x2 ? pins : gr == 0x3 ? UInt32(s.od) :
            gr == 0x4 ? s.time : gr == 0x5 ? PW_ID : gr == 0x6 ? ens : gr == 0x7 ? PW_VERSION :
            gr <= 0x12 ? loom_read(s.loom, UInt8(gr)) : cop_read(s.cop, gr)
    rdata = is_glob(hra) ? gread : is_lpe(hra) ? UInt32(lpe_read(s.lpe, UInt8(hra & 0x000f))) :
            is_bist(hra) ? bist_read(s.bist, hra & 0x000f) :
            is_radio(hra) ? radio_read(s.radio, hra & 0x000f) :
            (is_imem(hra) || is_smreg(hra)) ? rbuf : 0x00000000
    tsh = hr ? rdata : tsh
    if hr                                                  # an RX FIFO word is popped only once it is clocked out
        # ... and only if the word sent is one (level != 0): a word pushed after an empty FIFO was read stays in it
        ppop = (is_smreg(hra) && (hra & 0x000f) == 0x0006 && (rbuf & 0x00070000) != 0x00000000) ?
               0x04 | UInt8((hra >> 4) & 0x0003) : 0x00
    end

    # ---- program SRAM port: the fetch for SM slot+2, or a host access to that SM's program while it is stopped ----
    stopped3 = !nxt.en
    wr = imw && stopped3
    rd = imr && stopped3
    # the fast serial lane uses the slot when its SM is stopped and the host does not
    lr = loom_step(s.loom, pins, epins, i.m, q3, stopped3 && !imw && !imr)
    lm = lr[2]
    # the learned protocol engine uses the slot when the lane does not (it has a deadline: the next slot), then the
    # multiply-accumulate coprocessor; requests come from their registers
    lq = lpe_req(s.lpe)
    gl = lq[1] && UInt8((lq[2] >> 8) & 0x0003) == q3 && stopped3 && !imw && !imr && !lm.rd && !lm.wr
    # the memory BIST shares the coprocessor's leg of the multiplexer (they never run together)
    bact = s.bist.act
    cq = bact ? bist_req(s.bist) : cop_req(s.cop)
    cfree = stopped3 && !imw && !imr && !lm.rd && !lm.wr && !gl
    gh = cq[1] && UInt8((cq[2] >> 8) & 0x0003) == q3 && cfree
    cwr = gh && cq[3]
    maddr = wr ? ((UInt16(q3) << 8) | (pwa & 0x00ff)) : rd ? ((UInt16(q3) << 8) | (pra & 0x00ff)) :
            (lm.rd || lm.wr) ? lm.addr : gl ? lq[2] : gh ? cq[2] : ((UInt16(q3) << 8) | UInt16(nxt.pc))
    mwe = wr || lm.wr || cwr || (gl && lq[3])
    mdin = lm.wr ? lm.data : (gl && lq[3]) ? lq[4] : (gh && cq[3]) ? cq[4] : pwd
    rcap = imr
    cr = cop_step(s.cop, i.m, gh && !bact)
    nb0 = bist_step(s.bist, gh && bact, i.m)

    # ---- commit the head, apply SMEN to the whole ring, rotate ----
    gw = hw && is_glob(hwa)
    gwr = hwa & 0x001f
    ncop = cop_cmd(cr, gw && gwr >= 0x0013, gwr, hwd)
    # learned protocol engine: bus pins A, B and the teacher-drives pin from the synchronised pin space; the
    # teacher's levels are what the bus shows
    lpn = s.lpe.pins
    la = bit(pins, UInt8(lpn & 0x001f)); lb = bit(pins, UInt8((lpn >> 5) & 0x001f))
    lt = bit(pins, UInt8((lpn >> 10) & 0x001f))
    lhw = hw && is_lpe(hwa)
    nlpe = lpe_step(s.lpe, LpeIn(la, lb, lt, (la ? 0x01 : 0x00) | (lb ? 0x02 : 0x00), i.m, lhw,
                                 UInt8(hwa & 0x000f), UInt16(hwd & 0x0000ffff), gl))[1]
    nloom = loom_cmd(lr[1], gw && gwr >= 0x0008 && gwr <= 0x0012, UInt8(gwr), hwd, o.lcmd, o.lval)
    smen = gw && gwr == 0x6
    smenv = hwd & ~UInt32(s.bist.fence)                   # FENCE: a marked state machine cannot be enabled
    nh = sm_commit(head, r1[1], o, slot, hsel, pwa & 0x000f, pwd, popnow, smen, smenv)
    nhf = ((s.bist.fence >> slot) & 0x01) != 0x00 ? sm_halt(nh) : nh    # a fenced SM is held stopped
    ring = (sm_smen(s.sm[2], (slot + 0x01) & 0x03, smen, smenv, true),
            sm_smen(s.sm[3], (slot + 0x02) & 0x03, smen, smenv, false),
            sm_smen(s.sm[4], (slot + 0x03) & 0x03, smen, smenv, false), nhf)
    # BIST registers; the MISR takes ring stage 4 (the SM that committed last clock) from the registers
    k4 = (slot + 0x03) & 0x03
    nbist = bist_cmd(nb0, hw && is_bist(hwa), hwa & 0x000f, hwd, ((s.bist.mmask >> k4) & 0x01) != 0x00 && s.sm[4].en,
                     sm_sig(s.sm[4]))
    nq3 = (s.bist.qmap >> (((slot + 0x03) & 0x03) << 1)) & 0x03

    # ---- SRAM enable (power): the fetch for SM slot+2 is made only if that SM will execute at the head two clocks
    # later: running, its instruction valid, no delay pending and its divider ticking (divcnt = 0, or a divider phase
    # reset by SMEN now). Ring stages do not count, so divcnt and dly are those it will have at the head. A slow SM
    # (115200 baud at 50 MHz: one step in 14 turns) then reads the SRAM once per step, and stopped SMs never. Host,
    # lane, LPE, coprocessor and MBIST accesses enable it as before. When it is off the macro holds its output; nothing
    # reads it then.
    need3 = nxt.en && nxt.valid && nxt.dly == 0x00 && (nxt.divcnt == 0x0000 || (smen && bit(smenv, id3 + 0x08)))
    men = need3 || imr || wr || lm.rd || lm.wr || gl || gh

    # ---- pending host state: new host events (at most one per SPI word) are applied from the next cycle on ----
    # only addresses that an SM will serve: a write to an unmapped one would wait for ever and hold up the SM reads
    hwp = hw && (is_imem(hwa) || is_smreg(hwa))
    npw = hwp ? true : (pw && !(hsel || imw))
    npwa = hwp ? hwa : pwa
    npwd = hwp ? hwd : pwd
    prp = pre && (is_imem(prea) || is_smreg(prea))
    npr = prp ? true : (pr && !(imr || smr))
    npra = prp ? prea : pra
    npp = dopop ? (0x04 | (h.ppop & 0x03)) : (popnow ? 0x00 : pp)

    # ---- pins: host global writes first, then the head SM ----
    pout = s.pout; poe = UInt32(s.poe); od = s.od
    if gw && gwr == 0x0
        pout = hwd
    elseif gw && gwr == 0x1
        poe = hwd & 0x000000ff
    elseif gw && gwr == 0x3
        od = UInt8(hwd & 0xff)
    end
    pout = (pout & ~o.pm) | (o.pv & o.pm)
    poe = (poe & ~o.dm) | (o.dv & o.dm)
    pout = pout & PIN_WRITABLE
    rv = radio_vpin(s.radio)                              # the carrier detector's result on its virtual pin
    pout = (pout & ~rv[1]) | rv[2]
    poe8 = UInt8(poe & 0x000000ff)

    # ---- outputs (pad outputs are registered: they come from the current state) ----
    pw0 = pad_word(s)
    po = pad_out(s, pw0, i.ro)
    uo = po[1]; uio_out = po[2]; uio_oe = po[3]
    # radio: the key is a pin as it leaves the core (before the carrier replaces it on its own pads)
    nradio = radio_step(s.radio, s.s2, s.e2, i.ro, i.roe, bit(pw0[1], s.radio.kpin), hw && is_radio(hwa),
                        hwa & 0x000f, hwd)

    nhst = Host(sck, phase, bitc, cmd, addr, sh, tsh, rbuf, rcap, ppop, npw, npwa, npwd, npr, npra, npp)
    ns = Top(ring, (slot + 0x01) & 0x03, i.m, ~i.m, UInt8(i.m & 0x0000001f), nhst, (UInt16(i.ui) << 8) | UInt16(i.uio), s.s1, i.ein, s.e1, pout,
             poe8, od, s.time + 0x00000001, nloom, ncop, nlpe, nbist, nq3, nradio)
    return ns, TopOut(uo, uio_out, uio_oe, mwe, maddr, mdin, men, s.radio.run, s.radio.tune)
end

# The 32-pin output word and the output enables of pins 0-7, from the state. While the lane transmits it drives its
# P (and N) pins, overriding the state machines.
function pad_word(s::Top)
    l = s.loom
    lact = l.tst >= 0x02
    ppin = UInt8(l.pinsel & 0x0000001f); npin = UInt8((l.pinsel >> 5) & 0x0000001f); nen = bit(l.pinsel, 10)
    ovm = lact ? ((0x00000001 << ppin) | (nen ? 0x00000001 << npin : 0x00000000)) : 0x00000000
    ovv = (l.tp ? 0x00000001 << ppin : 0x00000000) | ((nen && l.tn) ? 0x00000001 << npin : 0x00000000)
    # the learned protocol engine (run mode) drives its pins: push-pull, or pin A low (open drain)
    ld = lpe_drive(s.lpe)
    lpa = UInt8(s.lpe.pins & 0x001f); lpb = UInt8((s.lpe.pins >> 5) & 0x001f)
    lm = (ld[1] ? 0x00000001 << lpa : 0x00000000) | (ld[3] ? 0x00000001 << lpb : 0x00000000)
    lv = (ld[2] ? 0x00000001 << lpa : 0x00000000) | (ld[4] ? 0x00000001 << lpb : 0x00000000)
    padout = (((s.pout & ~ovm) | (ovv & ovm)) & ~lm) | (lv & lm)
    padoe = s.poe | ((lact && bit(l.pinsel, 11)) ? UInt8(ovm & 0x000000ff) : 0x00) | UInt8(lm & 0x000000ff)
    return padout, padoe
end

# Pad outputs. `ro` is the ring oscillator (an input of this clock, not a register): on the radio's pads it replaces
# the pin word while the key is on, and those pads are low while it is off.
function pad_out(s::Top, w::Tuple{UInt32,UInt8}, ro::Bool)
    rp = radio_pads(s.radio)
    rm = rp[1] | rp[2]
    padout = (w[1] & ~rm) | ((rp[3] && ro) ? rp[1] : 0x00000000) | ((rp[3] && !ro) ? rp[2] : 0x00000000)
    padoe = w[2] | UInt8(rm & 0x000000ff)
    p8 = UInt8(padout & 0x000000ff)
    uio_out = p8 & ~s.od
    uio_oe = (padoe & ~s.od) | (~p8 & s.od)
    uo = UInt8((padout >> 8) & 0x0000007f) | (bit(s.host.tsh, 31) ? 0x80 : 0x00)
    return uo, uio_out, uio_oe
end
pad_out(s::Top, ro::Bool=true) = pad_out(s, pad_word(s), ro)

@inline sm_halt(n::SM) = SM(false, false, n.stalled, n.pc, n.dly, n.divcnt, n.divacc, n.x, n.y, n.z, n.isr, n.isrc,
                            n.osr, n.osrc, n.crc, n.fz, n.fc, n.tx, n.rx, n.divint, n.divfrac, n.pinctrl, n.wrap,
                            n.emisc, n.shiftctrl, n.crcpoly, n.crcmsb, n.crcchk)

# SMEN on a ring stage that is not executing: enable bit and divider phase reset only.
# `f2`: the stage after the fetch. Its fetch was skipped if its divider was not about to tick; a phase reset now makes
# it tick at the head next clock, so its instruction is invalid (it is read in the next turn). Only a phase reset of
# a running SM can do this; SMEN normally starts stopped SMs, whose instruction is invalid anyway.
@inline function sm_smen(n3::SM, k::UInt8, smen::Bool, v::UInt32, f2::Bool)
    e = bit(v, k)
    rd = bit(v, k + 0x08)
    en = smen ? e : n3.en
    inv = f2 && smen && rd && n3.divcnt != 0x0000 && n3.dly == 0x00
    return SM(en, en && n3.valid && !inv, n3.stalled, n3.pc, n3.dly, (smen && rd) ? 0x0000 : n3.divcnt,
              (smen && rd) ? 0x00 : n3.divacc, n3.x, n3.y, n3.z, n3.isr, n3.isrc, n3.osr, n3.osrc, n3.crc, n3.fz,
              n3.fc, n3.tx, n3.rx, n3.divint, n3.divfrac, n3.pinctrl, n3.wrap, n3.emisc, n3.shiftctrl, n3.crcpoly,
              n3.crcmsb, n3.crcchk)
end

# Commit one SM: FIFO traffic from both sides, stop handling, host register writes, SMEN.
function sm_commit(old::SM, n1::SM, o::SMOut, k::UInt8, hsel::Bool, hreg::UInt16, hwd::UInt32, hpop::Bool,
                   smen::Bool, smenv::UInt32)
    hpush = hsel && hreg == 0x0005 && old.tx.n != 0x04
    pop = hpop && old.rx.n != 0x00
    tx = fifo_update(old.tx, hpush, UInt16(hwd & 0x0000ffff), o.txpop, false)
    rx = fifo_update(old.rx, o.rxpush, o.rxdata, pop, false)
    en = n1.en
    n2 = SM(en, en && n1.valid, n1.stalled, n1.pc, n1.dly, n1.divcnt, n1.divacc, n1.x, n1.y, n1.z, n1.isr, n1.isrc,
            n1.osr, n1.osrc, n1.crc, n1.fz, n1.fc, tx, rx, n1.divint, n1.divfrac, n1.pinctrl, n1.wrap, n1.emisc,
            n1.shiftctrl, n1.crcpoly, n1.crcmsb, n1.crcchk)
    n3 = (hsel && hreg != 0x0005) ? sm_write(n2, hreg, hwd) : n2
    if smen                                     # SMEN (0x486): [3:0] enables, [11:8] divider phase reset
        e = bit(smenv, k)
        rd = bit(smenv, k + 0x08)
        return SM(e, e && n3.valid, n3.stalled, n3.pc, n3.dly, rd ? 0x0000 : n3.divcnt, rd ? 0x00 : n3.divacc,
                  n3.x, n3.y, n3.z, n3.isr, n3.isrc, n3.osr, n3.osrc, n3.crc, n3.fz, n3.fc, n3.tx, n3.rx,
                  n3.divint, n3.divfrac, n3.pinctrl, n3.wrap, n3.emisc, n3.shiftctrl, n3.crcpoly, n3.crcmsb, n3.crcchk)
    end
    return n3
end
