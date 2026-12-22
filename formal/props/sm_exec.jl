# The execution control of one state machine: what `sm_step` and `sm_commit` (jx/pw_core.jl) do to
# en / valid / stalled / pc / dly and to the occupancy of the TX and RX FIFOs. All four machines of the barrel
# are this machine; one clock of the model is one turn of the barrel for it (its step at the head of the ring).
#
# Abstraction: the instruction at the current pc is a class (`iop`), one condition bit `ic` and the delay field
# `idl`; they are drawn anew when the pc is loaded and stay while the instruction stalls, as the program does.
#   OTHER  JMP, MOV, SET, PIN, ALU, CRC, and IN / OUT that neither push nor pull
#   WAITI  WAIT: stalls until the pin condition (`pinok`, sampled when the machine steps)
#   INA    IN with autopush:  ic = the push threshold is reached
#   OUTA   OUT with autopull: ic = the shift register needs a refill
#   PUSHB / PUSHN  PUSH blocking / not:  ic = skipped by `iffull`
#   PULLB / PULLN  PULL blocking / not:  ic = skipped by `ifempty`
#   HALTI  HALT
# The data path (X, Y, Z, ISR, OSR, CRC, pins) is not modelled; pc and dly are one bit each (same / changed,
# zero / not zero). `sm_exec_conformance` compares the model with the golden functions on random states.
include(joinpath(@__DIR__, "common.jl"))

function pw_sm_exec(; side::Symbol=:both, host_serves::Bool=true)
    sys = @system PwSmExec begin
        @input tick::Bool                               # the clock divider fires
        @input pinok::Bool                              # the WAIT condition holds
        @input nop::{OTHER, WAITI, INA, OUTA, PUSHB, PUSHN, PULLB, PULLN, HALTI}   # the instruction at the next pc
        @input nc::Bool ndl::Bool npc::Bool
        @input hact::{HNONE, HPUSH, HPOP, HON, HOFF}    # host action that reaches this machine in this turn
        @state en::Bool = false
        @state valid::Bool = false                      # the instruction register holds instr[pc]
        @state stalled::Bool = false
        @state dly::Bool = false                        # delay ticks left
        @state pc::Bool = false
        @state txn::3 = 0                               # words in the TX FIFO (host -> machine)
        @state rxn::3 = 0                               # words in the RX FIFO (machine -> host)
        @state iop::{OTHER, WAITI, INA, OUTA, PUSHB, PUSHN, PULLB, PULLN, HALTI} = OTHER
        @state ic::Bool = false
        @state idl::Bool = false

        exec = en && valid && tick && !dly
        txe = txn == 0
        rxf = rxn == 4
        stall = exec && ((iop == WAITI && !pinok) || (iop == INA && ic && rxf) || (iop == OUTA && ic && txe) ||
                         (iop == PUSHB && !ic && rxf) || (iop == PULLB && !ic && txe))
        step   = exec && !stall                         # the instruction completes
        halt   = step && iop == HALTI
        rxpush = step && ((iop == INA && ic) || ((iop == PUSHB || iop == PUSHN) && !ic && !rxf))
        txpop  = step && ((iop == OUTA && ic) || ((iop == PULLB || iop == PULLN) && !ic && !txe))
        hpush  = hact == HPUSH && txn != 4              # a host push into a full FIFO is dropped
        hpop   = hact == HPOP && rxn != 0
        smen   = hact == HON || hact == HOFF
        en1    = exec ? !halt : en                      # after the machine's own step
        valid1 = exec ? !halt : en                      # (a turn without a step is the fetch)
        load   = (step && !halt) || hact == HON         # a new instruction comes into view

        next(en)      := smen ? hact == HON : en1
        next(valid)   := (smen ? hact == HON : en1) && en1 && valid1
        next(stalled) := exec ? stall : stalled
        next(pc)      := (step && !halt) ? npc : pc
        next(dly)     := exec ? (stall ? false : idl) : (en && valid && tick) ? false : dly
        next(txn)     := txn + zext(hpush, 3) - zext(txpop, 3)
        next(rxn)     := rxn + zext(rxpush, 3) - zext(hpop, 3)
        next(iop)     := load ? nop : iop
        next(ic)      := load ? nc : ic
        next(idl)     := load ? ndl : idl

        # ---- safety ----
        @property fifo_bounds    = always(txn <= 4 && rxn <= 4)
        @property no_rx_overflow = never(rxpush && rxf)
        @property no_tx_underrun = never(txpop && txe)
        @property valid_needs_en = always(valid => en)
        @property fetch_first    = always((en && !valid) => !exec)             # no step before the fetch
        @property fetched        = always((en && !valid && !smen) => next(valid))
        @property off_is_inert   = always(!en => (!exec && !rxpush && !txpop && stable(pc) && stable(stalled)))
        @property stall_keeps_pc = always(stall => (stable(pc) && stable(txn) || hpush) && next(stalled))
        @property stall_retries  = always((stall && !smen) => next(en && valid && !dly))   # same instruction, next tick
        @property idle_keeps_pc  = always(!exec => stable(pc))
        @property step_clears    = always(step => next(!stalled))
        @property halt_stops     = always((halt && hact != HON) => next(!en && !valid) && stable(pc))
        @property delay_loaded   = always(step => next(dly) == idl)
        @property delay_holds    = always((en && valid && dly) => !exec)
        @property one_fifo_op    = mutex(rxpush, txpop)                          # an instruction moves one word
        # ---- every case occurs ----
        @property c_stall_pull = cover(stall && iop == PULLB)
        @property c_stall_push = cover(stall && iop == PUSHB)
        @property c_stall_in   = cover(stall && iop == INA)
        @property c_both_ends  = cover(rxpush && hpop)
        @property c_dropped    = cover(hact == HPUSH && txn == 4)                # a host push that is lost
        # ---- no starvation of a blocked instruction ----
        @property pull_served = leads_to(stalled && (iop == PULLB || iop == OUTA), !stalled || !en)
        @property push_served = leads_to(stalled && (iop == PUSHB || iop == INA), !stalled || !en)
        @property wait_served = leads_to(stalled && iop == WAITI, !stalled || !en)
        # ---- no lock-up ----
        @property no_lockup   = deadlock_free()
        @property stoppable   = recoverable(!en)
        @property restartable = recoverable(en && valid && !stalled)
    end
    fair!(sys, :(tick && pinok))                        # the divider fires, and the awaited pin level is seen by a step
    host_serves && fair!(sys, :(hact == HPUSH))         # the host refills the TX FIFO ...
    host_serves && fair!(sys, :(hact == HPOP))          # ... and empties the RX FIFO
    side === :tx && assume!(sys, :(nop != INA && nop != PUSHB && nop != PUSHN && hact != HPOP))
    side === :rx && assume!(sys, :(nop != OUTA && nop != PULLB && nop != PULLN && hact != HPUSH))
    sys
end

# ---- conformance with sm_step / sm_commit -------------------------------------------------------
function _classify(s::SM, ins::UInt32, pins::UInt32)
    op = UInt8((ins >> 27) & 0x1f); f = UInt16(ins & 0xffff); sc = s.shiftctrl
    autopush = bit16(sc, 2); autopull = bit16(sc, 3)
    pth = UInt8((sc >> 4) & 0x001f); push_th = (pth == 0x00 || pth > 0x10) ? 0x10 : pth
    lth = UInt8((sc >> 9) & 0x001f); pull_th = (lth == 0x00 || lth > 0x10) ? 0x10 : lth
    cnt = UInt8(f & 0x000f); n = cnt == 0x00 ? 0x10 : cnt
    if op == 0x01
        in_base = UInt8((s.pinctrl >> 27) & 0x1f)
        pval = bit(bit16(f, 13) ? rotr32(pins, in_base) : pins, UInt8(f & 0x001f))
        return :WAITI, false, pval == bit16(f, 15) || (bit16(f, 12) && s.y == 0x0000)
    elseif op == 0x02
        nc = s.isrc + n; nc = nc > 0x10 ? 0x10 : nc
        return (autopush && nc >= push_th) ? (:INA, true, false) : (:OTHER, false, false)
    elseif op == 0x03
        return (autopull && s.osrc >= pull_th) ? (:OUTA, true, false) : (:OTHER, false, false)
    elseif op == 0x04
        return bit16(f, 5) ? :PUSHB : :PUSHN, bit16(f, 6) && s.isrc < push_th, false
    elseif op == 0x05
        return bit16(f, 5) ? :PULLB : :PULLN, bit16(f, 6) && s.osrc < pull_th, false
    elseif op == 0x0b
        return :HALTI, false, false
    end
    :OTHER, false, false
end

"Random states and instructions through `sm_step` + `sm_commit`, compared with the model's next state and defines."
function sm_exec_conformance(; trials::Int=200_000, seed::Int=1)
    sys = pw_sm_exec(host_serves=false); nxt = model_next(sys)
    dstall = model_def(sys, :stall); dpush = model_def(sys, :rxpush); dpop = model_def(sys, :txpop)
    x = UInt64(seed) * 0x9E3779B97F4A7C15
    rnd() = (x ⊻= x << 13; x ⊻= x >> 7; x ⊻= x << 17; x)
    fifo(n) = Fifo((UInt16(rnd() & 0xffff), UInt16(rnd() & 0xffff), UInt16(rnd() & 0xffff), UInt16(rnd() & 0xffff)), UInt8(rnd() & 3), UInt8(rnd() & 3), UInt8(n))
    hacts = (:HNONE, :HPUSH, :HPOP, :HON, :HOFF)
    for t in 1:trials
        txn = Int(rnd() % 5); rxn = Int(rnd() % 5)
        en = rnd() & 1 == 1; valid = en && rnd() & 3 != 0; dly = rnd() & 7 == 0 ? 0x01 : 0x00
        divcnt = rnd() & 3 == 0 ? 0x0001 : 0x0000
        stalled = rnd() & 1 == 1
        s = SM(en, valid, stalled, UInt8(rnd() & 0xff), dly, divcnt, 0x00, UInt16(rnd() & 0xffff), rnd() & 3 == 0 ? 0x0000 : UInt16(rnd() & 0xffff),
               UInt16(rnd() & 0xffff), UInt16(rnd() & 0xffff), UInt8(rnd() % 17), UInt16(rnd() & 0xffff), UInt8(rnd() % 17), UInt32(rnd() & 0xffffffff),
               rnd() & 1 == 1, rnd() & 1 == 1, fifo(txn), fifo(rxn), 0x0001, 0x00, UInt32(rnd() & 0xffffffff), 0xff00, UInt8(rnd() & 0x3f),
               UInt16(rnd() & 0xffff), 0xEDB88320, false, 0xDEBB20E3)
        op = UInt32(rnd() % 13); dl = UInt32(rnd() & 1)
        ins = (op << 27) | (UInt32(rnd() & 0x07e00000)) | (dl << 16) | UInt32(rnd() & 0xffff)
        pins = UInt32(rnd() & 0xffffffff)
        cls, c, pinok = _classify(s, ins, pins)
        hact = hacts[Int(rnd() % 5) + 1]
        n1, o = sm_step(s, ins, ~ins, UInt8(ins & 0x1f), pins, 0x00000000, 0x00000000, 0x0000, 0x0000)
        smen = hact === :HON || hact === :HOFF
        g = sm_commit(s, n1, o, 0x00, hact === :HPUSH, 0x0005, 0x0000abcd, hact === :HPOP, smen, hact === :HON ? 0x00000001 : 0x00000000)
        ms = packs(sys, :en => en, :valid => valid, :stalled => stalled, :dly => dly, :pc => 0, :txn => txn, :rxn => rxn,
                   :iop => ev(sys, cls), :ic => c, :idl => dl)
        mi = packi(sys, :tick => divcnt == 0x0000, :pinok => pinok, :nop => 0, :nc => 0, :ndl => 0, :npc => n1.pc != s.pc, :hact => ev(sys, hact))
        mt = nxt(ms, mi)
        exec = en && valid && divcnt == 0x0000 && dly == 0x00
        got = (field(sys, mt, :en), field(sys, mt, :valid), field(sys, mt, :stalled), field(sys, mt, :dly), field(sys, mt, :pc), field(sys, mt, :txn),
               field(sys, mt, :rxn), Int(dstall(ms, mi)), Int(dpush(ms, mi)), Int(dpop(ms, mi)))
        want = (Int(g.en), Int(g.valid), Int(g.stalled), Int(g.dly != 0x00), Int(g.pc != s.pc), Int(g.tx.n), Int(g.rx.n),
                Int(exec && n1.stalled), Int(o.rxpush), Int(o.txpop))
        if got != want
            println("  sm_exec conformance MISMATCH (trial $t, op $op, class $cls, host $hact):\n    model  $got\n    golden $want")
            return false
        end
    end
    println("  sm_exec conformance: model = sm_step + sm_commit on $trials random (state, instruction, host action) samples")
    true
end

function props_sm_exec()
    ok = sm_exec_conformance()
    # with one side only, the covers of the other side are unreachable by construction
    ok &= run_props("state machine, TX side", pw_sm_exec(side=:tx); refuted=["c_stall_push", "c_stall_in", "c_both_ends"], timeout_s=1500)
    ok &= run_props("state machine, RX side", pw_sm_exec(side=:rx); refuted=["c_stall_pull", "c_dropped"], timeout_s=1500)
    ok &= run_props("state machine, both FIFOs", pw_sm_exec(); lean=false)
    ok &= run_props("state machine, host does not serve the FIFOs", pw_sm_exec(host_serves=false);
                    refuted=["pull_served", "push_served", "wait_served"], lean=false)    # wait_served: the host can load a
                                                                                        # blocking PULL while a WAIT is stalled
    ok
end

if abspath(PROGRAM_FILE) == @__FILE__
    exit(props_sm_exec() ? 0 : 1)
end
