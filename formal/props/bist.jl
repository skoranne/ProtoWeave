# The March C- sequencer of the memory BIST (`bist_step`, `bist_cmd` in jx/pw_bist.jl):
#   {w0} up(r0,w1) up(r1,w0) down(r0,w1) down(r1,w0) {r0}
# over the word range LO..HI (here 1..3, so that leaving the range would be visible in a 2-bit address).
# `g` is the SRAM grant (the BIST shares the port; a grant may take any number of clocks).
# `bist_conformance` compares the model with the golden functions on every state and input.
include(joinpath(@__DIR__, "common.jl"))

function pw_bist(; lo::Int=1, hi::Int=3, always_granted::Bool=false, restart::Bool=false)
    sys = @system PwBist begin
        @input g::Bool                                  # the request was granted in this clock
        @input start::Bool                              # host write: start a march
        @state act::Bool = false
        @state done::Bool = false
        @state el::3 = 0                                # march element 0..5
        @state op::Bool = false                         # operation within the element
        @state a::2 = 0
        @state pv::Bool = false                         # a read was granted last clock: compare now

        two    = el != 0 && el != 5                     # elements with two operations (read, then write)
        isread = el == 5 || (el != 0 && !op)
        down   = el == 3 || el == 4
        grant  = g && act
        lastop = !two || op
        last   = down ? a == $lo : a == $hi
        finish = grant && lastop && last && el == 5
        wr_req = act && !isread                         # the request is a write

        next(act)  := start ? true : finish ? false : act
        next(done) := start ? false : finish ? true : done
        next(el)   := start ? 0 : (grant && lastop && last && el != 5) ? el + 1 : el
        next(op)   := start ? false : grant ? !lastop : op
        next(a)    := if start
            $lo
        elseif grant && lastop
            !last ? (down ? a - 1 : a + 1) : el == 5 ? a : ((el == 2 || el == 3) ? $hi : $lo)
        else
            a
        end
        next(pv)   := grant && isread

        @fair g                                         # the port is granted again and again
        @property excl        = never(act && done)
        @property el_range    = always(el <= 5)
        @property in_range    = always(act => (a >= $lo && a <= $hi))      # never outside the programmed range
        @property w0_first    = always((act && el == 0) => wr_req)         # element 0 only writes
        @property r0_last     = always((act && el == 5) => !wr_req)        # element 5 only reads
        @property read_first  = always((act && two && !op) => !wr_req)     # r, then w, on the same word
        @property rw_same     = always((grant && two && !op) => (next(op) && stable(a)))
        @property el_order    = always((act && !start) => (next(el) == el || next(el) == el + 1))
        @property compares    = always((grant && isread) => next(pv))      # every granted read is compared
        @property no_stray    = always(!grant => next(!pv))
        @property done_sticky = always((done && !start) => next(done))
        @property quiet       = always(!act => (stable(el) && stable(a)) || start)
        @property terminates  = leads_to(act, done)                        # the march always ends
        @property reaches_r0  = reachable(act && el == 5 && a == $hi)
        @property restartable = recoverable(act)
        @property no_lockup   = deadlock_free()
    end
    restart || assume!(sys, :(!(start && act)))         # the host does not restart a running march
    always_granted && assume!(sys, :(g))
    # 10 operations per word (1 + 2 + 2 + 2 + 2 + 1), one per grant
    always_granted && property!(sys, :length, :(within(act && el == 0 && !op && a == $lo, done, $(10 * (hi - lo + 1)))))
    always_granted && property!(sys, :shorter, :(within(act && el == 0 && !op && a == $lo, done, $(10 * (hi - lo + 1) - 1))))
    sys
end

"Compare the model with `bist_step` followed by the host's start command, on every state and input."
function bist_conformance(; lo::Int=1, hi::Int=3)
    sys = pw_bist(lo=lo, hi=hi, restart=true); nxt = model_next(sys); n_checked = 0
    for act in 0:1, done in 0:1, el in 0:5, op in 0:1, a in lo:hi, pv in 0:1, g in 0:1, st in 0:1
        b = Bist(act == 1, done == 1, UInt8(el), UInt8(op), UInt16(a), UInt16(lo), UInt16(hi), 0x00000000, pv == 1, 0x00000000, 0x0000,
                 0x0000, 0x0000, 0x00000000, 0x00000000, 0xe4, 0x00, 0x00000000, 0x00)
        nb = bist_cmd(bist_step(b, g == 1 && b.act, 0x00000000), st == 1, 0x0000, 0x00000001, false, 0x00000000)
        t = nxt(packs(sys, :act => act, :done => done, :el => el, :op => op, :a => a, :pv => pv), packi(sys, :g => g, :start => st))
        got = (field(sys, t, :act), field(sys, t, :done), field(sys, t, :el), field(sys, t, :op), field(sys, t, :a), field(sys, t, :pv))
        want = (Int(nb.act), Int(nb.done), Int(nb.el), Int(nb.op), Int(nb.a), Int(nb.pv))
        got == want || (println("  bist conformance MISMATCH at act=$act el=$el op=$op a=$a g=$g start=$st: model $got, golden $want"); return false)
        n_checked += 1
    end
    println("  bist conformance: model = bist_step + bist_cmd on all $n_checked (state, input) combinations")
    true
end

function props_bist()
    ok = bist_conformance()
    ok &= run_props("bist march", pw_bist())
    ok &= run_props("bist march, granted every clock", pw_bist(always_granted=true); refuted=["shorter"])
    ok &= run_props("bist march, host restarts at will", pw_bist(restart=true); refuted=["terminates", "rw_same"], lean=false)
    ok
end

if abspath(PROGRAM_FILE) == @__FILE__
    exit(props_bist() ? 0 : 1)
end
