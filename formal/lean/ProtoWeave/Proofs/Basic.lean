/- General lemmas about the ISA semantics, and the glue that turns 16 kernel-checked chunks into a "for every byte" theorem. -/
import ProtoWeave.Props
namespace ProtoWeave

-- ============================================================================================ general lemmas

/-- A pending delay costs exactly one tick and changes nothing else: an instruction with delay field `d` occupies
`d + 1` ticks, during which the pins hold. -/
theorem step_delay (c : Config) (prog : Nat → Nat) (pins : Nat) (s : State) (d : Nat)
    (hh : s.halted = false) (hd : s.dly = d + 1) :
    step c prog pins s = { s with dly := d, stalled := false } := by
  simp [step, hh, hd]

/-- A halted state machine stays halted and changes nothing. -/
theorem step_halted (c : Config) (prog : Nat → Nat) (pins : Nat) (s : State) (hh : s.halted = true) :
    step c prog pins s = s := by
  simp [step, hh]

/-- The sequential next pc honours `.wrap`: from the wrap top it goes to the wrap bottom. -/
theorem seqpc_wrap (c : Config) (s : State) (ins pins : Nat) (h : s.pc = c.wrapTop) (hop : opOf ins = 7) :
    (exec c s ins pins).npc = c.wrapBottom := by
  simp [exec, hop, h]
  split <;> rfl

/-- If the closed system has reached a fixed point, it stays there and its pins never change again. -/
theorem runSys_fixpoint {σ} (p : Program) (pr : Peer σ) (st : Sys σ) (h : sysStep p pr st = st) :
    ∀ n, runSys p pr n st = (List.replicate n (obsOf p pr st), st) := by
  intro n
  induction n with
  | zero => rfl
  | succ n ih => simp [runSys, h, ih, List.replicate_succ]

/-- Equality test for closed-system states used inside kernel-evaluated checks (`decide` on the components is much
cheaper in the kernel than the derived instance on `Sys`). -/
def sysEq {σ} [DecidableEq σ] (a b : Sys σ) : Bool := decide (a.sm = b.sm) && decide (a.peer = b.peer)

theorem sysEq_eq {σ} [DecidableEq σ] {a b : Sys σ} (h : sysEq a b = true) : a = b := by
  cases a; cases b
  simp only [sysEq, Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨h1, h2⟩ := h
  subst h1; subst h2; rfl

/-- Helper: a Bool check over `List.range n` gives the property for every `b < n`. -/
theorem all_range {n : Nat} {f : Nat → Bool} (h : (List.range n).all f = true) : ∀ b, b < n → f b = true := by
  intro b hb
  rw [List.all_eq_true] at h
  exact h b (List.mem_range.mpr hb)

/-- The 16 cases `lo .. lo + 15` of a Bool property. -/
def chunk (f : Nat → Bool) (lo : Nat) : Bool := (List.range 16).all fun i => f (lo + i)

/-- 16 chunks give the property for every byte. -/
theorem all256 (f : Nat → Bool) (h : ∀ k, k < 16 → chunk f (16 * k) = true) : ∀ b, b < 256 → f b = true := by
  intro b hb
  have hk : b / 16 < 16 := by omega
  have hc := all_range (h (b / 16) hk) (b % 16) (Nat.mod_lt _ (by decide))
  have he : 16 * (b / 16) + b % 16 = b := Nat.div_add_mod b 16
  rw [he] at hc
  exact hc

/-- Ticks per bit of programs/uart_tx.pws (each bit is an instruction with delay 7, or two with 0 + 6). -/
def uartT : Nat := 8

end ProtoWeave
