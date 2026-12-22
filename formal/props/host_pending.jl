# Host accesses that wait for the barrel (`pw_step`, "pending host accesses that reach their SM this cycle").
#
# The barrel serves one state machine per clock. A host write to an SM register (or a TX push) waits in ONE
# pending slot (`pw`) until its SM is at the head; a write to program memory waits until its SRAM quarter is
# the one in the fetch slot (`q3`, QMAP of SM slot+2). Reads (`pr`) and RX pops (`pp`) wait the same way.
# There is no queue: a second host event that arrives before the first has been applied replaces it.
#
# The model asks: is one slot enough? The SPI port delivers a 32-bit word at most every 64 clocks; the model
# assumes only that events of one kind are at least `spacing` clocks apart (default 8, two turns of the barrel).
# QMAP is a parameter (8 bits: the SRAM quarter of each SM). The repair logic lets the host write any value.
include(joinpath(@__DIR__, "common.jl"))
# the simulator of the golden model (SPI host helpers); it needs JSON.jl: run with --project=<JuliaXLS>
isdefined(Main, :PWSim) || include(joinpath(@__DIR__, "..", "..", "jx", "pw_sim.jl"))

function pw_host_pending(; qmap::Integer=0xe4, spacing::Int=8, mode::Symbol=:write_read)
    mode in (:write_read, :pop_read) || error("mode is :write_read or :pop_read")
    q(k) = Int((qmap >> (2k)) & 3)
    sys = @system PwHostPending begin
        @input hw::Bool hk::Bool ht::2                  # a write arrives: kind (false SM register, true program memory), target
        @input pre::Bool rk::Bool rt::2                 # a read prefetch arrives
        @input dopop::Bool pt::2                        # the host clocks out an RX word of SM pt: pop it
        @state slot::2 = 0                              # the SM at the head of the ring
        @state pw::Bool = false
        @state pwk::Bool = false
        @state pwt::2 = 0
        @state pr::Bool = false
        @state prk::Bool = false
        @state prt::2 = 0
        @state pp::Bool = false
        @state ppt::2 = 0
        @state gw::3 = 7                                # specification: clocks since the last write / read / pop event
        @state gr::3 = 7
        @state gp::3 = 7

        id3 = slot + 2                                  # the SM in the fetch slot
        q3  = id3 == 0 ? $(q(0)) : id3 == 1 ? $(q(1)) : id3 == 2 ? $(q(2)) : $(q(3))
        hsel   = pw && !pwk && pwt == slot              # SM register write / TX push reaches its SM
        imw    = pw && pwk && pwt == q3                 # program write reaches its quarter
        imr    = pr && prk && prt == q3 && !imw
        smr    = pr && !prk && prt == slot && !pp && !pw   # a register read waits for earlier FIFO actions
        popnow = pp && ppt == slot
        wdone  = hsel || imw
        rdone  = imr || smr

        next(slot) := slot + 1
        next(pw)   := hw ? true : (pw && !wdone)
        next(pwk)  := hw ? hk : pwk
        next(pwt)  := hw ? ht : pwt
        next(pr)   := pre ? true : (pr && !rdone)
        next(prk)  := pre ? rk : prk
        next(prt)  := pre ? rt : prt
        next(pp)   := dopop ? true : (popnow ? false : pp)
        next(ppt)  := dopop ? pt : ppt
        next(gw)   := hw ? 0 : (gw == 7 ? 7 : gw + 1)
        next(gr)   := pre ? 0 : (gr == 7 ? 7 : gr + 1)
        next(gp)   := dopop ? 0 : (gp == 7 ? 7 : gp + 1)

        @assume !(hw && gw < $(spacing - 1))            # events of one kind are `spacing` clocks apart
        @assume !(pre && gr < $(spacing - 1))
        @assume !(dopop && gp < $(spacing - 1))

        @property turn       = always(next(slot) == slot + 1)                    # every SM is at the head once in 4 clocks
        @property read_kept  = never(pre && pr && !rdone)                        # no read is replaced before it is served
        @property reg_read   = leads_to(pr && !prk, smr)                         # after the writes and pops before it
        @property no_lockup  = deadlock_free()
        @property quiesces   = recoverable(!pw && !pr && !pp)
    end
    if mode === :write_read                             # writes and reads (no RX pops in this run)
        assume!(sys, :(!dopop))
        @properties sys begin
            write_lands   = within(pw, wdone, 3)                                 # applied within one turn of the barrel
            write_kept    = never(hw && pw && !wdone)                            # no write is replaced before it is applied
            mem_read      = within(pr && prk, imr, 7)                            # a program read may wait for a write: two turns
            one_write     = mutex(hsel, imw)
            read_after_write = always(smr => !pw)                                # a register read sees the write before it
            c_both_wait   = cover(pw && pr)
            c_mem_blocked = cover(pr && prk && prt == q3 && imw)                 # a read held back by a write, same quarter
        end
    else                                                # RX pops and register reads (no writes in this run)
        assume!(sys, :(!hw))
        @properties sys begin
            pop_lands      = within(pp, popnow, 3)
            pop_kept       = never(dopop && pp && !popnow)
            read_after_pop = always(smr => !pp)                                  # a register read sees the FIFO after the pop
            c_read_waits   = cover(pr && !prk && prt == slot && pp)
        end
    end
    sys
end

is_permutation(qmap::Integer) = sort([Int((qmap >> (2k)) & 3) for k in 0:3]) == [0, 1, 2, 3]

"SM number k of the golden state (the ring is rotated: sm[1] is SM `slot`)."
ring_sm(s::Top, k::Integer) = s.sm[mod(k - Int(s.slot), 4) + 1]

"""
The golden model at a fast SPI clock (SCK = clk / 2half): program words and SM registers are written in bursts
and then looked up in the simulator state (not read back through the port). Returns the number of lost writes.
"""
function host_pending_golden(; qmap::Integer=0xe4, half::Int=1)
    sim = PWSim()
    HALF[] = half
    lost = 0; total = 0
    try
        qmap == 0xe4 || hwrite!(sim, 0x4b6, UInt32[qmap])
        for smk in 0:3
            words = UInt32[0x5a000000 | (UInt32(smk) << 16) | UInt32(k) for k in 0:15]
            hwrite!(sim, 0x100 * smk + 0x20, words)                                # program memory of quarter smk, one burst
            run!(sim, 8)                                                           # synchroniser + one turn of the barrel
            lost += count(k -> sim.mem[0x100 * smk + 0x20 + k] != words[k], 1:16); total += 16
            hwrite!(sim, sm_addr(smk, R_X), UInt32[0x1230 + smk, 0x00f0 + smk, 0x8000 + smk])   # X, Y, Z in one burst
            run!(sim, 8)
            m = ring_sm(sim.s, smk)
            lost += (m.x != 0x1230 + smk) + (m.y != 0x00f0 + smk) + (m.z != 0x8000 + smk); total += 3
        end
    finally
        HALF[] = 8
    end
    println("  golden model, SCK = clk/$(2half), QMAP = 0x$(string(qmap; base=16)): $lost of $total host writes lost")
    lost
end

function props_host_pending()
    ok = host_pending_golden(half=1) == 0
    ok &= host_pending_golden(half=2) == 0
    ok &= run_props("host pending slots, QMAP identity", pw_host_pending())
    ok &= run_props("host pending slots, RX pops and register reads", pw_host_pending(mode=:pop_read))
    # QMAP that is not a permutation: quarter 1 is never in the fetch slot
    bad = ["write_lands", "write_kept", "mem_read", "read_kept", "reg_read"]     # a stuck write also blocks register reads
    ok &= run_props("host pending slots, QMAP 0xe0 (SM 0 and 1 share quarter 0)", pw_host_pending(qmap=0xe0); refuted=bad, lean=false, traces=true)
    ok &= host_pending_golden(qmap=0xe0) > 0            # the golden model loses those writes too
    if get(ENV, "PW_QMAP_SWEEP", "0") == "1"            # write_lands holds exactly for the 24 permutations
        agree = 0
        for qm in 0:255
            r = check(pw_host_pending(qmap=qm), :(within(pw, wdone, 3)); lean=false)
            agree += (r["property"].status === :proved) == is_permutation(qm)
        end
        println("  QMAP sweep: write_lands is proved exactly when QMAP is a permutation for $agree of 256 values")
        ok &= agree == 256
    end
    ok
end

if abspath(PROGRAM_FILE) == @__FILE__
    exit(props_host_pending() ? 0 : 1)
end
