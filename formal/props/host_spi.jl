# The host SPI target (mode 0): the phase / bit-counter machine at the top of `pw_step` (jx/pw_core.jl).
#   phase 0 command (8 bits), 1 address (16), 2 dummy (8, reads only), 3 data (32-bit words), 4 ignore
# The command byte is abstracted to two bits taken when it is complete: `cmdv` (one of 02, 12, 0B, 1B) and
# `cmdr` (a read: 0B, 1B). `host_spi_conformance` drives the golden model with SPI frames at random bit
# timing, random commands and random aborts, and compares the machine on every clock.
include(joinpath(@__DIR__, "common.jl"))

function pw_host_spi()
    @system PwHostSpi begin
        @input cs_n::Bool sck::Bool                     # synchronised pins
        @input cmdv::Bool cmdr::Bool                    # class of the command byte, used when it completes
        @state sck_q::Bool = false
        @state phase::3 = 0
        @state bitc::8 = 0
        @state isread::Bool = false

        rise = !cs_n && sck && !sck_q
        fall = !cs_n && !sck && sck_q
        b1   = bitc + 1
        cmd_end  = rise && phase == 0 && b1 == 8
        addr_end = rise && phase == 1 && b1 == 16
        dum_end  = rise && phase == 2 && b1 == 8
        word_end = rise && phase == 3 && b1 == 32
        hw  = word_end && !isread                       # a 32-bit word has arrived: host write event
        hr  = fall && phase == 3 && isread && bitc == 0 # the next read word is loaded into the shift register
        pre = (addr_end && isread) || hr                # prefetch of the word to be read next

        next(sck_q)  := sck
        next(phase)  := cs_n ? 0 : cmd_end ? (cmdv ? 1 : 4) : addr_end ? (isread ? 2 : 3) : dum_end ? 3 : phase
        next(bitc)   := cs_n ? 0 : (cmd_end || addr_end || dum_end || word_end) ? 0 : rise ? b1 : bitc
        next(isread) := cmd_end ? cmdr : isread

        @assume cmdr => cmdv

        # ---- safety ----
        @property deselect    = always(cs_n => next(phase == 0 && bitc == 0))        # CS_n high resets the frame
        @property legal_phase = always(phase <= 4)
        @property forward     = always(!cs_n => next(phase) >= phase)                # phases never go back in a frame
        @property cmd_bits    = always(phase == 0 => bitc < 8)
        @property addr_bits   = always(phase == 1 => bitc < 16)
        @property dummy_bits  = always(phase == 2 => bitc < 8)
        @property word_bits   = always(phase == 3 => bitc < 32)
        @property read_dummy  = always(phase == 2 => isread)                         # only reads have a dummy byte
        @property write_direct = always((addr_end && !isread) => next(phase == 3))
        @property read_via_dummy = always((addr_end && isread) => next(phase == 2))
        @property unknown_cmd = always((cmd_end && !cmdv) => next(phase == 4))       # an unknown command is ignored ...
        @property ignore_holds = always((phase == 4 && !cs_n) => next(phase == 4))   # ... until deselect
        @property one_event   = mutex(hw, hr)
        @property write_only  = always(hw => (phase == 3 && !isread))
        @property read_only   = always(hr => (phase == 3 && isread))
        @property edges_only  = always((!rise && !cs_n) => (stable(phase) && stable(bitc)))  # nothing moves between SCK edges
        @property burst       = always(hw => next(phase == 3 && bitc == 0))          # the next word follows at once
        # ---- every case occurs ----
        @property c_write   = cover(hw)
        @property c_read    = cover(hr)
        @property c_ignore  = cover(phase == 4)
        @property c_abort   = cover(cs_n && phase == 3 && bitc == 17)                # deselect in the middle of a word
        # ---- timing in SCK edges is the host's; in clocks, with SCK toggling every clock ----
        @property back_to_idle = recoverable(phase == 0 && bitc == 0)
        @property no_lockup    = deadlock_free()
    end
end

"SPI frames at random bit timing through `pw_step`; the phase machine is compared on every clock."
function host_spi_conformance(; frames::Int=3000, seed::Int=7)
    sys = pw_host_spi(); nxt = model_next(sys)
    x = UInt64(seed) * 0x9E3779B97F4A7C15
    rnd() = (x ⊻= x << 13; x ⊻= x >> 7; x ⊻= x << 17; x)
    s = top_reset(); clocks = 0; ok = true
    cmds = (0x02, 0x12, 0x0b, 0x1b)
    function clock!(ui::UInt8)
        h = s.host
        ns, _ = pw_step(s, TopIn(ui, 0x00, UInt32(rnd() & 0xffffffff), UInt16(ui) << 8, true, true))
        cs = (s.s2 >> 15) & 1; sk = (s.s2 >> 14) & 1                  # the pins the machine sees (two-stage synchroniser)
        c = ns.host.cmd
        ms = packs(sys, :sck_q => h.sck_q, :phase => h.phase, :bitc => h.bitc, :isread => (h.cmd == 0x0b || h.cmd == 0x1b))
        mi = packi(sys, :cs_n => cs, :sck => sk, :cmdv => c in cmds, :cmdr => (c == 0x0b || c == 0x1b))
        mt = nxt(ms, mi)
        got = (field(sys, mt, :sck_q), field(sys, mt, :phase), field(sys, mt, :bitc), field(sys, mt, :isread))
        nh = ns.host
        want = (Int(nh.sck_q), Int(nh.phase), Int(nh.bitc), Int(nh.cmd == 0x0b || nh.cmd == 0x1b))
        got == want || (ok && println("  host_spi conformance MISMATCH at clock $clocks: model $got, golden $want"); ok = false)
        s = ns; clocks += 1
    end
    for _ in 1:frames
        ok || break
        for _ in 1:(1 + rnd() % 4); clock!(0x80); end                 # CS_n high
        cmd = rnd() % 5 == 0 ? UInt8(rnd() & 0xff) : cmds[Int(rnd() % 4) + 1]
        nbytes = 3 + Int(rnd() % 12)
        bytes = vcat(UInt8[cmd], UInt8[UInt8(rnd() & 0xff) for _ in 1:nbytes])
        nbits = rnd() % 4 == 0 ? Int(rnd() % (8 * length(bytes))) : 8 * length(bytes)     # some frames are cut short
        for k in 0:nbits-1
            mosi = (bytes[k ÷ 8 + 1] >> (7 - k % 8)) & 1
            for _ in 1:(1 + rnd() % 3); clock!(UInt8(mosi) << 5); end                     # SCK low
            for _ in 1:(1 + rnd() % 3); clock!(0x40 | (UInt8(mosi) << 5)); end            # SCK high
        end
    end
    ok && println("  host_spi conformance: model = golden model on $clocks clocks of $frames SPI frames (random timing, commands, aborts)")
    ok
end

function props_host_spi()
    ok = host_spi_conformance()
    ok &= run_props("host SPI target", pw_host_spi())
    ok
end

if abspath(PROGRAM_FILE) == @__FILE__
    exit(props_host_spi() ? 0 : 1)
end
