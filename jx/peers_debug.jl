# Peer models for the JTAG, SWD and PS/2 families (jx/test_debug.jl). Like the other peers they are written from
# the specifications, not from the generated programs, and have their own parity code:
#   JTAG: IEEE Std 1149.1, the 16-state TAP controller (figure 6-1), instruction and data registers (capture and
#         shift on the rising TCK edge in the Capture / Shift states, update on the falling edge in the Update
#         states, TDO changing on the falling edge), IDCODE / BYPASS selection after Test-Logic-Reset.
#   SWD:  ARM Debug Interface v5 (IHI 0031), chapter B4: request, turnaround, ACK, data and parity, line reset,
#         the JTAG-to-SWD sequence, the DP registers (DPIDR, ABORT, CTRL/STAT, SELECT, RDBUFF), posted AP reads and
#         a MEM-AP (CSW, TAR, DRW, IDR) on a small memory. The target samples SWDIO and changes its own output on
#         the rising SWCLK edge.
#   PS/2: A. Chapweske, "The PS/2 Mouse/Keyboard Protocol" and the IBM PS/2 technical reference timing: the device
#         makes the clock (30-50 us low and high), device-to-host data is valid on the falling edge, host-to-device
#         data is read on the rising edge and acknowledged, the host inhibits by holding the clock low.
# Times are in clock cycles of the simulated chip.

# ------------------------------------------------------------------------------------------------------ JTAG
const TAP_NEXT = Dict(                                   # state => (next with TMS 0, next with TMS 1)
    :tlr => (:rti, :tlr), :rti => (:rti, :seldr),
    :seldr => (:capdr, :selir), :capdr => (:shdr, :ex1dr), :shdr => (:shdr, :ex1dr), :ex1dr => (:pausedr, :upddr),
    :pausedr => (:pausedr, :ex2dr), :ex2dr => (:shdr, :upddr), :upddr => (:rti, :seldr),
    :selir => (:capir, :tlr), :capir => (:shir, :ex1ir), :shir => (:shir, :ex1ir), :ex1ir => (:pauseir, :updir),
    :pauseir => (:pauseir, :ex2ir), :ex2ir => (:shir, :updir), :updir => (:rti, :seldr))

"""One TAP: an `irlen`-bit instruction register (captures ...01), IDCODE (instruction 1, when `idcode` is not
nothing), a `userw`-bit read / write data register (instruction 2: captures its value, Update writes it), and
BYPASS for every other instruction."""
mutable struct Tap
    irlen::Int
    idcode::Union{Nothing,UInt32}
    userw::Int
    state::Symbol
    ir::Int
    irsh::Int
    dr::UInt64
    drlen::Int
    user::UInt64
    tdo::Bool
    updates::Vector{UInt64}
    visited::Vector{Symbol}
end
Tap(irlen, idcode; userw=16, user=0, state=:pauseir) =          # `state`: where it happens to be at power-up
    Tap(irlen, idcode, userw, state, 0, 0, 0, 1, user, true, UInt64[], Symbol[])
tap_reset_ir(t::Tap) = t.idcode === nothing ? (1 << t.irlen) - 1 : 1
tap_instr(t::Tap) = (t.ir == 1 && t.idcode !== nothing) ? :idcode : t.ir == 2 ? :user : :bypass

function tap_rise!(t::Tap, tms::Bool, tdi::Bool)
    s = t.state
    if s == :capdr
        k = tap_instr(t)
        t.dr, t.drlen = k == :idcode ? (UInt64(t.idcode), 32) : k == :user ? (t.user, t.userw) : (UInt64(0), 1)
    elseif s == :shdr
        t.dr = (t.dr >> 1) | (UInt64(tdi) << (t.drlen - 1))
    elseif s == :capir
        t.irsh = 1
    elseif s == :shir
        t.irsh = (t.irsh >> 1) | (Int(tdi) << (t.irlen - 1))
    end
    t.state = TAP_NEXT[s][tms ? 2 : 1]
    push!(t.visited, t.state)
    t.state == :tlr && (t.ir = tap_reset_ir(t))
end
function tap_fall!(t::Tap)
    if t.state == :upddr && tap_instr(t) == :user
        t.user = t.dr; push!(t.updates, t.dr)
    elseif t.state == :updir
        t.ir = t.irsh
    end
    t.tdo = t.state == :shdr ? (t.dr & 1 == 1) : t.state == :shir ? (t.irsh & 1 == 1) : true   # else high-Z (pull-up)
end

"""A scan chain on the chip's pins: TDI -> taps[1] -> ... -> taps[end] -> TDO. TDO changes `tdo_delay` clocks after
the falling TCK edge. TMS and TDI must not change within `su` clocks before or `hd` clocks after a rising TCK
edge (`violations`). The TAPs power up in arbitrary states; five rising edges with TMS high reset them.
`trst`: a TRST* pin (low resets every TAP asynchronously, IEEE 1149.1 6.1.1). `srst`: a system reset pin; its
level changes are logged. `rtck`: adaptive clocking, as in ARM's synthesisable cores (ARM DUI 0517, "Adaptive
clocking"): the TAPs are clocked by TCK synchronised through two flip-flops of the target's own clock (period
`tclk` chip clocks), and that synchronised clock is returned on RTCK. The TAP then sees an edge only when RTCK
shows it."""
mutable struct JtagChain
    tck::Int; tms::Int; tdi::Int; tdo::Int
    taps::Vector{Tap}
    tdo_delay::Int
    su::Int; hd::Int
    trst::Int; srst::Int; rtck::Int; tclk::Int
    s1::Bool; s2::Bool
    last::Tuple{Bool,Bool,Bool}
    t_tms::Int; t_tdi::Int; t_rise::Int; t_fall::Int
    violations::Int
    min_high::Int; min_low::Int
    periods::Vector{Int}
    rises::Int
    pending::Vector{Tuple{Int,Bool}}
    trst_resets::Int
    srst_log::Vector{Tuple{Int,Bool}}
    last_trst::Bool; last_srst::Bool
    clock_stopped::Bool          # the target's clock is off: RTCK (and the TAPs) freeze
end
JtagChain(tck, tms, tdi, tdo, taps; tdo_delay=2, su=2, hd=2, trst=-1, srst=-1, rtck=-1, tclk=8) =
    JtagChain(tck, tms, tdi, tdo, taps, tdo_delay, su, hd, trst, srst, rtck, tclk, false, false, (false, true, false),
              -1000, -1000, -1000, -1000, 0, typemax(Int), typemax(Int), Int[], 0, Tuple{Int,Bool}[], 0,
              Tuple{Int,Bool}[], true, true, false)

function (c::JtagChain)(sim)
    t = sim.cyc
    tck, tms, tdi = pin_level(sim, c.tck), pin_level(sim, c.tms), pin_level(sim, c.tdi)
    if c.rtck >= 0                                           # the clock the TAPs see: TCK through two flip-flops
        if t % c.tclk == 0 && !c.clock_stopped
            c.s2 = c.s1; c.s1 = tck
        end
        tck = c.s2
        drive!(sim, c.rtck, tck)
    end
    if c.srst >= 0
        v = pin_level(sim, c.srst)
        v != c.last_srst && push!(c.srst_log, (t, v)); c.last_srst = v
    end
    held = false
    if c.trst >= 0
        v = pin_level(sim, c.trst)
        !v && c.last_trst && (c.trst_resets += 1)
        c.last_trst = v
        if !v                                                # TRST* low: Test-Logic-Reset, whatever TCK does
            for tap in c.taps
                tap.state = :tlr; tap.ir = tap_reset_ir(tap); tap.tdo = true
            end
            held = true
        end
    end
    ltck, ltms, ltdi = c.last
    if tms != ltms
        c.t_tms = t; (c.rises > 0 && t - c.t_rise < c.hd) && (c.violations += 1)
    end
    if tdi != ltdi
        c.t_tdi = t; (c.rises > 0 && t - c.t_rise < c.hd) && (c.violations += 1)
    end
    if tck && !ltck
        (t - c.t_tms < c.su || t - c.t_tdi < c.su) && (c.violations += 1)
        c.rises > 0 && (push!(c.periods, t - c.t_rise); c.min_low = min(c.min_low, t - c.t_fall))
        c.rises += 1; c.t_rise = t
        x = tdi                                            # each TAP takes the TDO its neighbour had before this edge
        for tap in c.taps
            nx = tap.tdo
            held || tap_rise!(tap, tms, x)
            x = nx
        end
    elseif !tck && ltck
        c.min_high = min(c.min_high, t - c.t_rise); c.t_fall = t
        held || foreach(tap_fall!, c.taps)
        push!(c.pending, (t + c.tdo_delay, c.taps[end].tdo))
    end
    while !isempty(c.pending) && c.pending[1][1] <= t
        drive!(sim, c.tdo, popfirst!(c.pending)[2])
    end
    c.last = (tck, tms, tdi)
end

# ------------------------------------------------------------------------------------------------------ SWD
swd_par32(v) = count_ones(UInt32(v)) & 1
const SWD_ACK_OK, SWD_ACK_WAIT, SWD_ACK_FAULT = 1, 2, 4
# ADIv5.2 B5.3.4: the Selection Alert sequence, 0x19BC0EA2_E3DDAFE9_86852D95_6209F392, bit 0 first on the wire
const SWD_ALERT_BITS = parse(UInt128, "19bc0ea2e3ddafe986852d956209f392"; base=16)

"""An SW-DP with one MEM-AP.
`swj`: it powers up as a JTAG-DP and needs the JTAG-to-SWD sequence. `dormant`: it powers up dormant and needs the
Selection Alert sequence and the SWD activation code. `trn`: clock periods per turnaround (DLCR.TURNROUND + 1).
`targetsel`: a multi-drop target (SWD protocol version 2): after a line reset it answers nothing until a TARGETSEL
write (whose ACK nobody drives) carries this value; any other value or request deselects it until the next line
reset. `out_delay`: clocks from the rising SWCLK edge to its SWDIO output changing. `wait_n`: answer the next n
requests with WAIT. `bad_read_parity`: send the next n read results with a wrong parity bit. With
CTRL/STAT.ORUNDETECT set, every transaction has a data phase, also after WAIT or FAULT.
`log`: (ap, rnw, addr, data, ack) per request."""
Base.@kwdef mutable struct SwdTarget
    clk::Int; dio::Int
    dpidr::UInt32 = 0x2ba01477
    mode::Symbol = :jtag         # :jtag | :dormant | :swd
    st::Symbol = :lockout        # :lockout | :reset | :idle | :req | :trn1 | :ack | :rdata | :skipn | :wtrn | :wdata | :tselwait
    trn::Int = 1
    targetsel::Union{Nothing,UInt32} = nothing
    targetid::UInt32 = 0x01002927
    selected::Bool = true
    tsel::Bool = false
    ones::Int = 0; seen50::Bool = false; hist::UInt16 = 0x0000; hist128::UInt128 = 0
    act::Int = -1; actsh::Int = 0
    post_reset::Int = 0
    k::Int = 0; tk::Int = 0; nskip::Int = 0; req::Int = 0; ack::Int = 0; sh::UInt64 = 0
    need_dpidr::Bool = true
    ctrlstat::UInt32 = 0; select::UInt32 = 0; rdbuff::UInt32 = 0; dlcr::UInt32 = 0
    stickyerr::Bool = false; wdataerr::Bool = false
    csw::UInt32 = 0; tar::UInt32 = 0
    mem::Dict{UInt32,UInt32} = Dict{UInt32,UInt32}()
    wait_n::Int = 0; bad_read_parity::Int = 0
    out_delay::Int = 1
    pending::Vector{Tuple{Int,Union{Nothing,Bool}}} = Tuple{Int,Union{Nothing,Bool}}[]
    log::Vector{Any} = Any[]
    resets::Int = 0; protocol_errors::Int = 0; ignored::Int = 0
    last_clk::Bool = false; last_dio::Bool = false; t_dio::Int = -1000; t_rise::Int = -1000
    su::Int = 2; hd::Int = 2; violations::Int = 0
    periods::Vector{Int} = Int[]
    driving::Bool = false
    samp::Bool = false           # the last rising edge sampled a bit the host drove
end
SwdTarget(clk, dio; swj=true, dormant=false, kw...) =
    SwdTarget(; clk=clk, dio=dio, mode=dormant ? :dormant : swj ? :jtag : :swd, kw...)

swd_out!(s::SwdTarget, t, v) = push!(s.pending, (t + s.out_delay, v))
swd_sticky(s::SwdTarget) = s.stickyerr || s.wdataerr
swd_orun(s::SwdTarget) = s.ctrlstat & 1 == 1

swd_ap_reg(s::SwdTarget, addr) = Int((s.select >> 4) & 0xf) << 4 | addr
function swd_ap_read(s::SwdTarget, addr)
    r = swd_ap_reg(s, addr)
    r == 0x00 && return s.csw
    r == 0x04 && return s.tar
    if r == 0x0c
        v = get(s.mem, s.tar, 0x00000000)
        (s.csw >> 4) & 3 == 1 && (s.tar += 4)
        return v
    end
    r == 0xfc && return 0x24770011
    return 0x00000000
end
function swd_ap_write(s::SwdTarget, addr, v::UInt32)
    r = swd_ap_reg(s, addr)
    if r == 0x00
        s.csw = v
    elseif r == 0x04
        s.tar = v
    elseif r == 0x0c
        s.mem[s.tar] = v
        (s.csw >> 4) & 3 == 1 && (s.tar += 4)
    end
end
"The ACK for the request just received, and (for an OK read) the data."
function swd_decide!(s::SwdTarget)
    ap = (s.req >> 1) & 1 == 1; rnw = (s.req >> 2) & 1 == 1; addr = ((s.req >> 3) & 3) << 2
    if s.wait_n > 0
        s.wait_n -= 1; return SWD_ACK_WAIT, 0x00000000
    end
    if ap
        if swd_sticky(s)
            return SWD_ACK_FAULT, 0x00000000
        elseif (s.ctrlstat >> 28) & 1 == 0                      # debug power-up was not requested
            s.stickyerr = true; return SWD_ACK_FAULT, 0x00000000
        end
        if rnw
            v = s.rdbuff; s.rdbuff = swd_ap_read(s, addr); return SWD_ACK_OK, v       # posted read
        end
        return SWD_ACK_OK, 0x00000000
    end
    if swd_sticky(s) && !(rnw && addr in (0x0, 0x4)) && !(!rnw && addr == 0x0)
        return SWD_ACK_FAULT, 0x00000000
    end
    if rnw
        bank = s.select & 0xf
        v = addr == 0x0 ? s.dpidr :
            addr == 0x4 ? (bank == 0 ? ((s.ctrlstat & 0x50000001) | ((s.ctrlstat & 0x50000000) << 1) |
                                        (s.stickyerr ? 0x20 : 0) | (s.wdataerr ? 0x80 : 0)) :
                           bank == 1 ? (s.dlcr & 0xfffffcff) | (UInt32(s.trn - 1) << 8) :
                           bank == 2 ? s.targetid :
                           bank == 3 ? (0x00000001 | (something(s.targetsel, 0x00000000) & 0xf0000000)) : 0x00000000) :
            s.rdbuff
        return SWD_ACK_OK, UInt32(v)
    end
    return SWD_ACK_OK, 0x00000000
end

function swd_commit_write!(s::SwdTarget, v::UInt32)
    ap = (s.req >> 1) & 1 == 1; addr = ((s.req >> 3) & 3) << 2
    if ap
        swd_ap_write(s, addr, v)
    elseif addr == 0x0                                          # ABORT
        v & 0x04 != 0 && (s.stickyerr = false)
        v & 0x08 != 0 && (s.wdataerr = false)
    elseif addr == 0x4
        s.select & 0xf == 1 ? (s.dlcr = v) : (s.ctrlstat = v)
    elseif addr == 0x8
        s.select = v
    end
end

function swd_rise!(s::SwdTarget, t, b::Bool)
    # line reset and the mode-switching sequences are recognised whenever the host drives the line
    if !s.driving
        s.ones = b ? s.ones + 1 : 0
        s.hist = (s.hist >> 1) | (UInt16(b) << 15)
        s.hist128 = (s.hist128 >> 1) | (UInt128(b) << 127)
        s.ones >= 50 && (s.seen50 = true)
        if s.mode == :dormant
            if s.act >= 0                                        # after the alert: 4 low cycles, then the activation code
                s.actsh |= Int(b) << s.act; s.act += 1
                if s.act == 12
                    s.act = -1
                    s.actsh == 0x1a0 && (s.mode = :swd; s.st = :lockout)        # 0x1A after the four low cycles
                end
            elseif s.hist128 == SWD_ALERT_BITS
                s.act = 0; s.actsh = 0
            end
            return
        end
        if s.mode == :jtag
            if s.seen50 && s.hist == 0xe79e
                s.mode = :swd; s.st = :lockout; s.seen50 = false
            end
            return
        end
        if s.ones == 50
            s.st = :reset; s.resets += 1; return
        end
        if s.st != :reset && s.post_reset > 0
            s.post_reset += 1
            if s.post_reset == 16 && s.hist == 0xe3bc           # line reset, then 0xE3BC: SWD to dormant
                s.mode = :dormant; s.st = :lockout; s.act = -1; return
            end
            s.post_reset > 16 && (s.post_reset = 0)
        end
    end
    s.mode == :swd || return
    st = s.st
    if st == :reset
        if !b
            s.st = :idle; s.need_dpidr = true; s.selected = s.targetsel === nothing; s.post_reset = 1
        end
    elseif st == :idle
        b && (s.st = :req; s.k = 1; s.req = 1)
    elseif st == :req
        s.req |= Int(b) << s.k; s.k += 1
        if s.k == 8
            r = s.req
            par = ((r >> 1) + (r >> 2) + (r >> 3) + (r >> 4)) & 1
            rnw = (r >> 2) & 1 == 1; ap = (r >> 1) & 1 == 1; addr = ((r >> 3) & 3) << 2
            if par != (r >> 5) & 1 || (r >> 6) & 1 != 0 || (r >> 7) & 1 != 1
                s.st = :lockout; s.protocol_errors += 1          # no answer until the next line reset
            elseif !s.selected
                if !ap && !rnw && addr == 0xc                    # TARGETSEL: nobody drives the ACK
                    s.tsel = true; s.st = :tselwait; s.tk = 0
                else
                    s.st = :lockout; s.ignored += 1              # not selected: silent until the next line reset
                end
            elseif s.need_dpidr && !(!ap && rnw && addr == 0)
                s.st = :lockout; s.protocol_errors += 1
            else
                s.ack, v = swd_decide!(s)
                s.sh = UInt64(v)
                if rnw && s.ack == SWD_ACK_OK
                    p = swd_par32(v)
                    s.bad_read_parity > 0 && (s.bad_read_parity -= 1; p ⊻= 1)
                    s.sh |= UInt64(p) << 32
                    !ap && addr == 0 && (s.need_dpidr = false)
                end
                push!(s.log, (ap=ap, rnw=rnw, addr=addr, data=UInt32(v), ack=s.ack))
                s.st = :trn1; s.tk = 0
            end
        end
    elseif st == :tselwait                                       # turnaround, three undriven ACK periods, turnaround
        s.tk += 1
        s.tk == 2 * s.trn + 3 && (s.st = :wdata; s.k = 0; s.sh = 0; s.ones = 0)
    elseif st == :trn1                                           # the last turnaround edge: ACK0 goes out
        s.tk += 1
        if s.tk == s.trn
            s.driving = true; swd_out!(s, t, s.ack & 1 == 1); s.st = :ack; s.k = 1
        end
    elseif st == :ack
        if s.k < 3
            swd_out!(s, t, (s.ack >> s.k) & 1 == 1); s.k += 1
        elseif s.ack == SWD_ACK_OK && (s.req >> 2) & 1 == 1      # read data bit 0
            swd_out!(s, t, s.sh & 1 == 1); s.st = :rdata; s.k = 1
        else                                                     # release for the turnaround
            swd_out!(s, t, nothing); s.driving = false; s.tk = 0
            if s.ack == SWD_ACK_OK
                s.st = :wtrn
            else                                                 # overrun detection: the data phase still takes place
                s.st = :skipn; s.nskip = s.trn + (swd_orun(s) ? 33 : 0)
            end
        end
    elseif st == :rdata
        if s.k <= 32                                             # bits 1..31, then the parity
            swd_out!(s, t, (s.sh >> s.k) & 1 == 1); s.k += 1
        else
            swd_out!(s, t, nothing); s.driving = false; s.st = :skipn; s.tk = 0; s.nskip = s.trn
        end
    elseif st == :skipn                                          # turnaround (and ignored data) clocks
        s.tk += 1
        s.tk == s.nskip && (s.st = :idle; s.ones = 0)
    elseif st == :wtrn
        s.tk += 1
        s.tk == s.trn && (s.st = :wdata; s.k = 0; s.sh = 0; s.ones = 0)
    elseif st == :wdata
        if s.k < 32
            s.sh |= UInt64(b) << s.k; s.k += 1
        else
            v = UInt32(s.sh & 0xffffffff)
            ok = swd_par32(v) == Int(b)
            if s.tsel                                            # TARGETSEL: selected only by its own id
                s.tsel = false; s.selected = ok && v == s.targetsel
                s.st = s.selected ? :idle : :lockout
                return
            end
            if !ok
                s.wdataerr = true
            else
                swd_commit_write!(s, v)
                s.log[end] = merge(s.log[end], (data=v,))
            end
            s.st = :idle
        end
    end
end

function (s::SwdTarget)(sim)
    t = sim.cyc
    clk, dio = pin_level(sim, s.clk), pin_level(sim, s.dio)
    if dio != s.last_dio
        s.t_dio = t
        s.samp && t - s.t_rise < s.hd && (s.violations += 1)
    end
    if clk && !s.last_clk
        s.samp = s.st in (:idle, :req, :wdata, :reset, :lockout)    # the host drives SWDIO and this edge samples it
        s.samp && t - s.t_dio < s.su && (s.violations += 1)
        s.t_rise > 0 && push!(s.periods, t - s.t_rise)
        s.t_rise = t
        swd_rise!(s, t, dio)
    end
    while !isempty(s.pending) && s.pending[1][1] <= t
        drive_uio!(sim, s.dio, popfirst!(s.pending)[2])
    end
    s.last_clk = clk; s.last_dio = dio
end

# ------------------------------------------------------------------------------------------------------ SWO
# The trace source of a Cortex-M: ITM packets (ARMv7-M architecture reference manual, appendix D4) sent as 8N1
# frames, LSB first, back to back (SWO in its asynchronous NRZ mode, as the TPIU sends it).
itm_sw_packet(port, value, size) =
    vcat((port << 3) | (size == 1 ? 1 : size == 2 ? 2 : 3), [(value >> (8k)) & 0xff for k in 0:size-1])
itm_hw_packet(id, value, size) = (p = itm_sw_packet(id, value, size); p[1] |= 0x04; p)
itm_sync_packet() = [0x00, 0x00, 0x00, 0x00, 0x00, 0x80]
itm_overflow_packet() = [0x70]
"Local timestamp: one byte for 1..6 with no flags, else a header with the TC bits and 1-4 continuation bytes."
function itm_lts_packet(v; tc=0)
    tc == 0 && 1 <= v <= 6 && return [v << 4]
    out = [0xc0 | (tc << 4)]
    while true
        g = v & 0x7f; v >>= 7
        push!(out, v == 0 ? g : g | 0x80)
        v == 0 && return out
    end
end
itm_printf(text; port=0) = reduce(vcat, [itm_sw_packet(port, Int(c), 1) for c in codeunits(text)]; init=Int[])

"""Sends bytes on a chip input as 8N1 frames at `period` clocks per bit (a fraction is kept exactly), `gap` extra
bit times of idle after each stop bit. `bad_stop`: byte indices (from 1) sent with a 0 stop bit."""
mutable struct SwoSource
    pin::Int; period::Float64; gap::Float64
    queue::Vector{Int}
    t0::Float64; cur::Int; tnext::Float64
    sent::Int
    bad_stop::Set{Int}
end
SwoSource(pin, period; gap=0.0) = SwoSource(pin, period, gap, Int[], -1.0, 0, 0.0, 0, Set{Int}())
swo_send!(s::SwoSource, bytes) = append!(s.queue, bytes)
function (s::SwoSource)(sim)
    t = sim.cyc
    if s.t0 < 0 && !isempty(s.queue) && t >= s.tnext
        s.cur = popfirst!(s.queue); s.t0 = max(s.tnext, Float64(t)); s.sent += 1
    end
    lvl = true
    if s.t0 >= 0
        k = floor(Int, (t - s.t0) / s.period)                 # 0 start, 1-8 data, 9 stop
        if k >= 10
            s.tnext = s.t0 + (10 + s.gap) * s.period; s.t0 = -1.0
            if !isempty(s.queue) && t >= s.tnext                # back to back: the next start bit begins now
                s.cur = popfirst!(s.queue); s.t0 = s.tnext; s.sent += 1; lvl = false
            end
        else
            lvl = k == 0 ? false : k <= 8 ? (s.cur >> (k - 1)) & 1 == 1 : !(s.sent in s.bad_stop)
        end
    end
    drive!(sim, s.pin, lvl)
end

# ------------------------------------------------------------------------------------------------------ PS/2
ps2_odd(b) = 1 - (count_ones(b & 0xff) & 1)
ps2_frame_bits(b; bad_parity=false, bad_stop=false) =
    vcat(0, [(b >> k) & 1 for k in 0:7], ps2_odd(b) ⊻ Int(bad_parity), bad_stop ? 0 : 1)

"""A PS/2 device (keyboard / mouse) on the chip's host port. `h`: half clock period in clocks. Queue bytes with
`ps2_dev_send!`. It sends only when the clock has been high for `idle_min` clocks, checks the clock before every
falling edge, and abandons a frame the host inhibits (the byte is sent again). After a request to send (clock
released with DATA low) it clocks a command in, reading DATA on the rising edges, and acknowledges it.
`respond(byte) -> bytes` queues the replies (default: 0xFA). `rx`: (byte, parity ok, stop ok) per command.
`stall_after`: stop clocking after that many bits of the next frame (a broken device)."""
mutable struct Ps2Device
    clk::Int; dat::Int; h::Int
    idle_min::Int; su::Int
    txq::Vector{Vector{Int}}
    sent::Vector{Int}
    rx::Vector{Tuple{Int,Bool,Bool}}
    respond::Any
    st::Symbol; k::Int; tn::Int; bits::Vector{Int}
    hi_since::Int; was_inhibited::Bool
    aborted::Int
    high_changes::Int             # host DATA changes while the clock was high during a command
    last_dat::Bool; last_clk::Bool
    stall_after::Int
    mute::Bool                    # do not answer a request to send
    rel::Int                      # when the clock was last released
end
Ps2Device(clk, dat, h; idle_min=2500, respond=b -> [0xfa]) =
    Ps2Device(clk, dat, h, idle_min, h ÷ 4, Vector{Int}[], Int[], Tuple{Int,Bool,Bool}[], respond, :idle, 0, 0, Int[],
              -1, false, 0, 0, true, true, -1, false, -1000)
ps2_dev_send!(d::Ps2Device, b; kw...) = push!(d.txq, ps2_frame_bits(b; kw...))
ps2_dev_idle(d::Ps2Device) = d.st == :idle && isempty(d.txq)

function (d::Ps2Device)(sim)
    t = sim.cyc
    c, v = pin_level(sim, d.clk), pin_level(sim, d.dat)
    pullc(x) = od_pull!(sim, d.clk, d, x); pulld(x) = od_pull!(sim, d.dat, d, x)
    st = d.st
    abandon() = (pulld(false); d.aborted += 1; d.st = :idle; d.hi_since = -1; d.was_inhibited = true)
    if st == :idle
        if !c
            d.hi_since = -1; d.was_inhibited = true
        else
            d.hi_since < 0 && (d.hi_since = t)
            if d.was_inhibited
                if v
                    d.was_inhibited = false                   # only an inhibit
                elseif !d.mute                                # the clock was released with DATA low: request to send
                    d.st = :cmd_low; d.k = 0; d.bits = Int[]; d.tn = t + d.h; d.was_inhibited = false
                end
            elseif t - d.hi_since >= d.idle_min && !isempty(d.txq)
                d.bits = d.txq[1]; d.k = 1; pulld(d.bits[1] == 0); d.st = :tx_su; d.tn = t + d.su
            end
        end
    elseif st == :tx_su                                       # DATA is set, the clock is high
        if !c                                                 # the host pulled the clock low: abandon the frame
            abandon()
        elseif t >= d.tn
            if d.stall_after >= 0 && d.k > d.stall_after      # a broken device: stops in the middle of a frame
                pulld(false); d.stall_after = -1; popfirst!(d.txq); d.st = :idle; d.hi_since = t
            else
                pullc(true); d.st = :tx_low; d.tn = t + d.h
            end
        end
    elseif st == :tx_low
        if t >= d.tn
            pullc(false); d.rel = t; d.st = :tx_high; d.tn = t + d.h - d.su
        end
    elseif st == :tx_high
        if !c && t >= d.rel + 2                               # low although we released it: the host inhibits
            abandon()
        elseif t >= d.tn
            if d.k == length(d.bits)
                pulld(false); push!(d.sent, bits_to_byte(d.bits)); popfirst!(d.txq); d.st = :idle; d.hi_since = t
            else
                d.k += 1; pulld(d.bits[d.k] == 0); d.st = :tx_su; d.tn = t + d.su
            end
        end
    elseif st == :cmd_low                                     # clock a command in: 10 pulses, then the acknowledge
        if t >= d.tn
            pullc(true); d.st = :cmd_high; d.tn = t + d.h
        end
    elseif st == :cmd_high
        if t >= d.tn
            push!(d.bits, Int(v)); pullc(false)               # the rising edge: DATA is read
            d.k += 1
            if d.k == 10
                d.st = :ack_su; d.tn = t + d.h ÷ 2
            else
                d.st = :cmd_low; d.tn = t + d.h
            end
        end
    elseif st == :ack_su
        if t >= d.tn
            pulld(true); d.st = :ack_low; d.tn = t + d.h ÷ 2
        end
    elseif st == :ack_low
        if t >= d.tn
            pullc(true); d.st = :ack_end; d.tn = t + d.h
        end
    elseif st == :ack_end
        if t >= d.tn
            pullc(false); pulld(false)
            b = sum(d.bits[i] << (i - 1) for i in 1:8)
            push!(d.rx, (b, d.bits[9] == ps2_odd(b), d.bits[10] == 1))
            for r in d.respond(b)
                ps2_dev_send!(d, r)
            end
            d.st = :idle; d.hi_since = t
        end
    end
    # during a command the host may change DATA only while the clock is low (it is read on the rising edge)
    if d.st in (:cmd_low, :cmd_high) && d.k >= 1 && v != d.last_dat && c && d.last_clk
        d.high_changes += 1
    end
    d.last_dat = v; d.last_clk = c
end
bits_to_byte(bits) = sum(bits[i+1] << (i - 1) for i in 1:8)

"""The PS/2 port of a PC, on the chip's device pins. It reads DATA on every falling clock edge and records the
frames (`rx`: (byte, start ok, parity ok, stop ok)), the clock low / high times and the DATA setup time before the
falling edge and hold time after the rising edge. `ps2_port_inhibit!(p, t0, t1)` holds the clock low;
`ps2_port_send!(p, byte, t0)` sends a command (inhibit 100 us, DATA low, release the clock, one bit after each
falling edge, release DATA for the stop bit, read the acknowledge)."""
mutable struct Ps2Port
    clk::Int; dat::Int; us::Int                       # clocks per microsecond
    rx::Vector{Tuple{Int,Bool,Bool,Bool}}
    bits::Vector{Int}
    lows::Vector{Int}; highs::Vector{Int}
    min_setup::Int; min_hold::Int
    low_changes::Int                                  # device DATA changes while the clock was low in a frame
    last_clk::Bool; last_dat::Bool
    t_fall::Int; t_rise::Int; t_dat::Int
    inhibits::Vector{Tuple{Int,Int}}
    cmds::Vector{Tuple{Int,Vector{Int}}}              # (start time, 9 bits: data, parity)
    st::Symbol; n::Int; cur::Vector{Int}; t0::Int
    acks::Vector{Bool}
    pulling::Bool
end
Ps2Port(clk, dat; us=50) =
    Ps2Port(clk, dat, us, Tuple{Int,Bool,Bool,Bool}[], Int[], Int[], Int[], typemax(Int), typemax(Int), 0, true, true,
            -1, -1, -1, Tuple{Int,Int}[], Tuple{Int,Vector{Int}}[], :recv, 0, Int[], 0, Bool[], false)
ps2_port_inhibit!(p::Ps2Port, t0, t1) = push!(p.inhibits, (t0, t1))
ps2_port_send!(p::Ps2Port, b, t0; bad_parity=false) =
    push!(p.cmds, (t0, vcat([(b >> k) & 1 for k in 0:7], ps2_odd(b) ⊻ Int(bad_parity))))

function (p::Ps2Port)(sim)
    t = sim.cyc
    c, v = pin_level(sim, p.clk), pin_level(sim, p.dat)
    pullc(x) = od_pull!(sim, p.clk, p, x); pulld(x) = od_pull!(sim, p.dat, p, x)
    inh = any(iv -> iv[1] <= t < iv[2], p.inhibits)
    filter!(iv -> iv[2] > t, p.inhibits)
    if p.st == :recv
        if !isempty(p.cmds) && p.cmds[1][1] <= t
            p.cur = popfirst!(p.cmds)[2]; p.st = :c_inh; p.t0 = t; empty!(p.bits)
        end
        pullc(inh || p.st == :c_inh); p.pulling = inh || p.st == :c_inh
        if p.pulling
            empty!(p.bits)
        elseif !c && p.last_clk                                # a falling edge made by the device
            push!(p.bits, Int(v))
            p.t_rise >= 0 && length(p.bits) > 1 && push!(p.highs, t - p.t_rise)
            length(p.bits) > 1 && (p.min_setup = min(p.min_setup, t - p.t_dat))
            p.t_fall = t
            if length(p.bits) == 11
                b = sum(p.bits[i+1] << (i - 1) for i in 1:8)
                push!(p.rx, (b, p.bits[1] == 0, p.bits[10] == ps2_odd(b), p.bits[11] == 1)); empty!(p.bits)
            end
        elseif c && !p.last_clk && !isempty(p.bits)
            push!(p.lows, t - p.t_fall); p.t_rise = t
        elseif c && !isempty(p.bits) && t - p.t_rise > 200 * p.us     # the frame was abandoned
            empty!(p.bits)
        end
        if v != p.last_dat
            !isempty(p.bits) && !c && !p.pulling && (p.low_changes += 1)
            !isempty(p.bits) && c && p.t_rise >= 0 && (p.min_hold = min(p.min_hold, t - p.t_rise))
            p.t_dat = t
        end
    elseif p.st == :c_inh
        if t - p.t0 >= 100 * p.us
            pulld(true)                                        # request to send
            if t - p.t0 >= 110 * p.us
                pullc(false); p.pulling = false; p.st = :c_bits; p.n = 0
            end
        end
    elseif p.st == :c_bits
        if !c && p.last_clk
            p.n += 1
            if p.n <= 9
                pulld(p.cur[p.n] == 0)
            elseif p.n == 10
                pulld(false)                                   # stop bit
            else
                push!(p.acks, !v); p.st = :c_end
            end
        elseif t - p.t0 > 20_000 * p.us                        # the device never clocked: give up
            pulld(false); push!(p.acks, false); p.st = :recv
        end
    elseif p.st == :c_end
        c && v && (p.st = :recv; p.t_rise = -1)
    end
    p.last_clk = c; p.last_dat = v
end
