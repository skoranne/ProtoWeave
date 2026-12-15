/-
A closed system: one state machine running a program, the pins it drives, and a peer model (the device on the other
end of the wires) that reacts to the pins. Mirrors how pw_step builds the SM's pin word and how jx/pw_sim.jl resolves
the uio lines (pull-ups, open drain, peers pulling low).

Timing: the peer sees the pins written in tick t and its response is in the pin word of tick t+1. On the chip a tick
is 4 clocks and the input synchroniser 2, so a peer that answers within 1 clock of a pin change is seen in the next
tick, the same as here (formal/julia/lean_conformance.jl checks this against the golden model).
-/
import ProtoWeave.ISA
namespace ProtoWeave

/-- A peer: `drive` gives the ui pins it drives (8 bits) and the uio lines it pulls low (8 bits); `observe` updates it
from the new uo pad levels (pout bits 8-14) and the resolved uio lines. -/
structure Peer (σ : Type) where
  drive   : σ → Nat × Nat
  observe : σ → Nat → Nat → σ

/-- The peer that drives nothing. -/
def Peer.none : Peer Unit := { drive := fun _ => (0, 0), observe := fun _ _ _ => () }

/-- Resolved uio line levels (pw_sim.jl `resolve!` with pull-ups on every line): low if the DUT drives low or the
peer pulls low, else high. DUT output enable per pin: `oe = (dir & ~od) | (~out & od)` (docs/ISA.md). -/
def lineOf (s : State) (od peerLow : Nat) : Nat :=
  let out := s.pout % 256
  let dir := s.pdir % 256
  let oe := ((dir &&& (255 ^^^ od)) ||| ((255 ^^^ out) &&& od)) % 256
  let dutLow := oe &&& (255 ^^^ out)
  255 ^^^ ((dutLow ||| peerLow) % 256)

/-- The SM's pin word for one tick (pw_step: uio lines, uo read back from pout, ui, virtual pins from pout). -/
def pinWord (s : State) (line ui : Nat) : Nat :=
  line ||| (s.pout &&& 0x7f00) ||| ((ui % 256) <<< 16) ||| (s.pout &&& 0xff000000)

structure Sys (σ : Type) where
  sm   : State
  peer : σ
  deriving DecidableEq, Repr

/-- One tick of the closed system. -/
def sysStep {σ} (p : Program) (pr : Peer σ) (st : Sys σ) : Sys σ :=
  let (ui, low) := pr.drive st.peer
  let line := lineOf st.sm p.od low
  let sm' := step p.config p.fetch (pinWord st.sm line ui) st.sm
  { sm := sm', peer := pr.observe st.peer ((sm'.pout >>> 8) % 128) (lineOf sm' p.od low) }

/-- What is observable after each tick: the uo pads (7 bits), the uio lines (8 bits). -/
structure Obs where
  uo   : Nat
  line : Nat
  deriving Repr, DecidableEq

def obsOf {σ} (p : Program) (pr : Peer σ) (st : Sys σ) : Obs :=
  { uo := (st.sm.pout >>> 8) % 128, line := lineOf st.sm p.od (pr.drive st.peer).2 }

/-- Run `n` ticks; the trace has the observation after each tick, and the final system state. -/
def runSys {σ} (p : Program) (pr : Peer σ) : Nat → Sys σ → List Obs × Sys σ
  | 0, st => ([], st)
  | n + 1, st =>
    let st' := sysStep p pr st
    let (tr, fin) := runSys p pr n st'
    (obsOf p pr st' :: tr, fin)

/-- The SM state when the host has loaded the program, pushed `tx` into the TX FIFO and started the SM. -/
def initState (p : Program) (tx : List Nat) : State :=
  { pout := p.initPins, pdir := p.initDirs, tx := tx }

end ProtoWeave
