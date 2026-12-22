# The program SRAM port (`pw_step`, "program SRAM port"): one access per clock, in the fetch slot of the barrel.
# The slot belongs to the state machine two places behind the head. When that machine runs, the slot is its
# instruction fetch. When it is stopped, the slot is offered in fixed priority to: a host program write, a
# host program read, the fast serial lane (write before read), the learned protocol engine, the FIX engine,
# and the HE engine or the memory BIST (which share a leg).
#
# Each requester is an input "requests this quarter now"; `he_wait` models a BIST / HE request that stays
# until it is granted. `sram_port_golden` checks the fetch-slot rules on a run of the golden model.
include(joinpath(@__DIR__, "common.jl"))
isdefined(Main, :PWSim) || include(joinpath(@__DIR__, "..", "..", "jx", "pw_sim.jl"))

function pw_sram_port(; quiet_often::Bool=true)
    sys = @system PwSramPort begin
        @input stopped3::Bool                           # the machine in the fetch slot is stopped
        @input need3::Bool                              # ... or it runs and will execute: fetch its instruction
        @input imw_hit::Bool imr_hit::Bool              # pending host program write / read for this quarter
        @input l_wr::Bool l_rd::Bool                    # lane buffer write / read for this quarter
        @input lpe_hit::Bool lpe_w::Bool                # learned protocol engine
        @input fix_hit::Bool fix_w::Bool                # FIX engine
        @input he_new::Bool he_w::Bool                  # a new HE / BIST request
        @state he_wait::Bool = false                    # a HE / BIST request is outstanding

        imw = imw_hit
        imr = imr_hit && !imw
        wr  = imw && stopped3                           # host write (dropped when the machine runs)
        rd  = imr && stopped3
        free = stopped3 && !imw && !imr
        lwr = l_wr && free
        lrd = l_rd && free && !l_wr
        gl  = lpe_hit && free && !lrd && !lwr
        cfree = free && !lrd && !lwr && !gl
        he_hit = he_wait || he_new
        gf  = fix_hit && cfree
        gh  = he_hit && cfree && !gf
        used = wr || rd || lwr || lrd || gl || gf || gh # someone other than the fetch has the slot
        mwe = wr || lwr || (gl && lpe_w) || (gf && fix_w) || (gh && he_w)
        men = need3 || imr || wr || lrd || lwr || gl || gf || gh
        quiet = stopped3 && !imw_hit && !imr_hit && !l_wr && !l_rd && !lpe_hit && !fix_hit

        next(he_wait) := he_hit && !gh

        @assume !(need3 && stopped3)                    # a fetch is needed only for a running machine

        # ---- safety ----
        @property one_user     = mutex(wr, rd, lwr, lrd, gl, gf, gh)               # one access per clock
        @property fetch_safe   = always(!stopped3 => !used)                        # a running machine keeps its fetch slot
        @property no_stray_write = always(!stopped3 => !mwe)                       # its program is never written while it runs
        @property we_needs_en  = always(mwe => men)
        @property en_when_used = always((used || need3) => men)
        @property gated_off    = always((!need3 && !imr && !used) => !men)         # no access, no SRAM clock
        @property host_first   = always(wr => (!lwr && !lrd && !gl && !gf && !gh))
        @property lane_next    = always((lwr || lrd) => (!gl && !gf && !gh))
        @property lpe_next     = always(gl => (!gf && !gh))
        @property fix_next     = always(gf => !gh)
        @property no_waste     = always((quiet && he_hit) => gh)                   # a free slot goes to the waiting request
        @property request_kept = always((he_hit && !gh) => next(he_wait))          # a request is not forgotten
        # ---- behaviour that is easy to get wrong (expected to FAIL: see README.md) ----
        @property write_applied = always(imw => wr)             # a host program write to a running machine is dropped
        @property read_is_asked = always(imr => rd)             # a host program read of a running machine gets the fetch address
        # ---- every grant occurs ----
        @property c_host_w = cover(wr)
        @property c_lane   = cover(lrd)
        @property c_lpe    = cover(gl)
        @property c_fix    = cover(gf)
        @property c_he     = cover(gh)
        # ---- the lowest priority is served when the others pause ----
        @property he_served = leads_to(he_wait, gh)
        @property no_lockup = deadlock_free()
    end
    quiet_often && fair!(sys, :(quiet))                 # the slot of a stopped machine is free again and again
    sys
end

"A golden-model run (one machine looping, host program writes to every quarter): fetch-slot rules on every clock."
function sram_port_golden(; clocks_after::Int=64)
    sim = PWSim(); bad = 0; n = 0
    function watch(f)
        f()
    end
    function step!()
        s = sim.s
        o = cycle!(sim)
        nxt = s.sm[3]                                   # the machine in the fetch slot
        n += 1
        if nxt.en
            o.mwe && (bad += 1)                                                   # no write into a running machine's slot
            o.men && o.maddr != ((UInt16(s.q3) << 8) | UInt16(nxt.pc)) && (bad += 1)   # the slot is its fetch
        end
        o.mwe && !o.men && (bad += 1)
    end
    spi!(bytes) = begin                                 # the simulator's SPI transfer, with the checks on every clock
        sim.ui = (sim.ui & 0x1f) | 0x80; for _ in 1:2; step!(); end
        sim.ui &= 0x7f; for _ in 1:2; step!(); end
        for b in bytes, k in 7:-1:0
            sim.ui = (sim.ui & ~0x60) | (UInt8((b >> k) & 1) << 5); for _ in 1:2; step!(); end
            sim.ui |= 0x40; for _ in 1:2; step!(); end
        end
        sim.ui &= ~0x40; for _ in 1:2; step!(); end
        sim.ui |= 0x80; for _ in 1:4; step!(); end
    end
    wr!(addr, words) = spi!(vcat(UInt8[0x02, (addr >> 8) & 0xff, addr & 0xff], (be32(w) for w in words)...))
    wr!(0x000, UInt32[0x00000000])                      # SM 0: `JMP 0`
    wr!(G_SMEN, UInt32[0x00000001])                     # start SM 0
    for _ in 1:16; step!(); end
    before = sim.mem[1]
    for q in 0:3
        wr!(0x100 * q + 0x10, UInt32[0xc0de0000 | UInt32(q), 0x12345678])      # quarter 0 belongs to the running SM 0
    end
    wr!(0x000, UInt32[0xffffffff])                      # overwrite the running program: must be dropped
    for _ in 1:clocks_after; step!(); end
    dropped = sim.mem[1] == before && sim.mem[0x10 + 1] != 0xc0de0000
    landed = all(q -> sim.mem[0x100 * q + 0x10 + 1] == (0xc0de0000 | UInt32(q)), 1:3)
    println("  golden model, $n clocks: $bad fetch-slot violations; writes to the running machine's quarter dropped: $dropped; ",
            "writes to the stopped quarters landed: $landed")
    bad == 0 && dropped && landed
end

function props_sram_port()
    ok = sram_port_golden()
    ok &= run_props("SRAM port arbitration", pw_sram_port(); refuted=["write_applied", "read_is_asked"])
    ok &= run_props("SRAM port arbitration, higher priorities never pause", pw_sram_port(quiet_often=false);
                    refuted=["write_applied", "read_is_asked", "he_served"], lean=false)
    ok
end

if abspath(PROGRAM_FILE) == @__FILE__
    exit(props_sram_port() ? 0 : 1)
end
