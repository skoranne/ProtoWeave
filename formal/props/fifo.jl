# The 4-word FIFO of a state machine (`Fifo`, `fifo_update` in jx/pw_core.jl) with the guards its callers apply:
# a push is made only when the FIFO is not full, a pop only when it is not empty (`sm_commit`, `sm_step`).
#
# Data is one bit wide here; `q0..q3` is specification state (the words in arrival order, oldest in q0).
# `fifo_conformance` compares the model with `fifo_update` on every state and input, so the properties below
# are properties of the control logic of the golden model.
include(joinpath(@__DIR__, "common.jl"))

function pw_fifo(; guarded::Bool=true)
    @system PwFifo begin
        @input push_req::Bool pop_req::Bool pdata::Bool
        @state rp::2 = 0
        @state wp::2 = 0
        @state n::3 = 0
        @state d0::Bool = false
        @state d1::Bool = false
        @state d2::Bool = false
        @state d3::Bool = false
        @state q0::Bool = false                         # specification: arrival order
        @state q1::Bool = false
        @state q2::Bool = false
        @state q3::Bool = false

        push = push_req && ($guarded ? n != 4 : true)   # callers test the occupancy before the update
        pop  = pop_req && ($guarded ? n != 0 : true)
        head = rp == 0 ? d0 : rp == 1 ? d1 : rp == 2 ? d2 : d3
        left = n - zext(pop, 3)                         # words that stay

        next(rp) := pop ? rp + 1 : rp
        next(wp) := push ? wp + 1 : wp
        next(n)  := left + zext(push, 3)
        next(d0) := (push && wp == 0) ? pdata : d0
        next(d1) := (push && wp == 1) ? pdata : d1
        next(d2) := (push && wp == 2) ? pdata : d2
        next(d3) := (push && wp == 3) ? pdata : d3
        next(q0) := (push && left == 0) ? pdata : pop ? q1 : q0
        next(q1) := (push && left == 1) ? pdata : pop ? q2 : q1
        next(q2) := (push && left == 2) ? pdata : pop ? q3 : q2
        next(q3) := (push && left == 3) ? pdata : pop ? false : q3

        @property bound        = always(n <= 4)
        @property pointers     = always((wp - rp) == n[1:0])              # occupancy agrees with the pointers
        @property order        = always(n != 0 => head == q0)             # first in, first out
        @property no_overflow  = never(push && n == 4)
        @property no_underflow = never(pop && n == 0)
        @property push_counts  = always((push && !pop) => next(n) == n + 1)
        @property pop_counts   = always((pop && !push) => next(n) == n - 1)
        @property through      = always((push && pop) => stable(n))       # a full FIFO is never both pushed and popped
        @property first_word   = always((push && n == 0) => next(head) == pdata)
        @property can_fill     = reachable(n == 4)
        @property full_busy    = cover(n == 4 && push_req && pop_req)
        @property drains       = recoverable(n == 0)
        @property no_lockup    = deadlock_free()
    end
end

"Compare the model with `fifo_update` for every pointer / occupancy / data combination and every input."
function fifo_conformance()
    sys = pw_fifo(); nxt = model_next(sys); n_checked = 0
    for rp in 0:3, wp in 0:3, n in 0:4, d in 0:15, pr in 0:1, po in 0:1, pd in 0:1
        f = Fifo(ntuple(k -> UInt16((d >> (k - 1)) & 1), 4), UInt8(rp), UInt8(wp), UInt8(n))
        push = pr == 1 && f.n != 0x04; pop = po == 1 && f.n != 0x00          # the callers' guards
        g = fifo_update(f, push, UInt16(pd), pop, false)
        s = packs(sys, :rp => rp, :wp => wp, :n => n, :d0 => d & 1, :d1 => (d >> 1) & 1, :d2 => (d >> 2) & 1, :d3 => (d >> 3) & 1)
        t = nxt(s, packi(sys, :push_req => pr, :pop_req => po, :pdata => pd))
        got = (field(sys, t, :rp), field(sys, t, :wp), field(sys, t, :n), field(sys, t, :d0), field(sys, t, :d1), field(sys, t, :d2), field(sys, t, :d3))
        want = (Int(g.rp), Int(g.wp), Int(g.n), Int(g.d[1]), Int(g.d[2]), Int(g.d[3]), Int(g.d[4]))
        got == want || (println("  fifo conformance MISMATCH at rp=$rp wp=$wp n=$n: model $got, golden $want"); return false)
        n_checked += 1
    end
    println("  fifo conformance: model = fifo_update on all $n_checked (state, input) combinations")
    true
end

function props_fifo()
    ok = fifo_conformance()
    ok &= run_props("fifo", pw_fifo())
    ok &= run_props("fifo without the callers' guards", pw_fifo(guarded=false);
                    refuted=["bound", "order", "no_overflow", "no_underflow", "first_word"], lean=false)
    ok
end

if abspath(PROGRAM_FILE) == @__FILE__
    exit(props_fifo() ? 0 : 1)
end
