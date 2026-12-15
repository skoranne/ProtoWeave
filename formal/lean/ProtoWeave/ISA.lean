/-
ProtoWeave state-machine semantics in Lean 4: the decoder for the real 32-bit instruction words and one step of one
state machine, written to mirror `sm_step` in jx/pw_core.jl (the golden model JuliaXLS compiles to the RTL).

Abstractions (stated, and checked by formal/julia/lean_conformance.jl against the golden model):
* One state machine, one "tick" per step: the clock divider is 1 (CLKDIV = 1.0), so the SM executes or counts a delay
  every tick. On the chip a tick is 4 clocks (the barrel); a divider N > 1 only spaces the ticks further apart.
* `pins` is the synchronised pin word the SM sees in this tick, supplied by the caller (`System.lean` builds it from
  the pin outputs and a peer model, like pw_step does: uio / ui inputs, uo pins read back from the output register).
* TX FIFO: the list of words the host has pushed (at most 4 on the chip). RX FIFO: the words pushed so far; it is
  full at 4 entries, as on the chip, with a host that never pops during the run.
* The fast lane, the TIME counter and the host port are not modelled: `mov` / `in` from `time`, `lstat`, `llen` read
  0 and `mov lcmd, x` has no effect. All other instructions follow pw_core.jl.
* All registers are natural numbers kept in range by explicit `% 2^k` (16-bit X/Y/Z/ISR/OSR, 32-bit CRC and pins).
-/
namespace ProtoWeave

/-- bit `k` of `x` -/
def bit (x k : Nat) : Bool := (x >>> k) % 2 == 1
def b2n (b : Bool) : Nat := if b then 1 else 0
def M16 : Nat := 65536
def M32 : Nat := 4294967296
def mask (n : Nat) : Nat := 2 ^ n - 1
def not32 (x : Nat) : Nat := (M32 - 1) ^^^ (x % M32)
def rotl32 (x b : Nat) : Nat := let b := b % 32; ((x <<< b) ||| (x >>> (32 - b))) % M32
def rotr32 (x b : Nat) : Nat := let b := b % 32; ((x >>> b) ||| (x <<< (32 - b))) % M32
def dec16 (x : Nat) : Nat := (x + M16 - 1) % M16

def brev16 (x : Nat) : Nat := (List.range 16).foldl (fun a k => a ||| (b2n (bit x k) <<< (15 - k))) 0
def bswap16 (x : Nat) : Nat := ((x % 256) <<< 8) ||| ((x >>> 8) % 256)
def parity16 (x : Nat) : Nat := (List.range 16).foldl (fun a k => a ^^^ b2n (bit x k)) 0

/-- One CRC step, reflected (LSB first) or MSB-first with the CRC left-aligned (jx/pw_core.jl `crc_bit`). -/
def crcBit (crc : Nat) (b : Bool) (poly : Nat) (msb : Bool) : Nat :=
  if msb then
    let c2 := (crc <<< 1) % M32
    if bit crc 31 != b then c2 ^^^ poly else c2
  else
    let c2 := crc >>> 1
    if bit crc 0 != b then c2 ^^^ poly else c2

/-- The per-SM configuration registers (as written by the assembler's JSON `regs`). -/
structure Config where
  pinctrl   : Nat
  execctrl  : Nat
  shiftctrl : Nat
  crcpoly   : Nat := 0xEDB88320
  crccfg    : Nat := 0
  crcchk    : Nat := 0xDEBB20E3
  deriving Repr

namespace Config
variable (c : Config)
def outBase   := c.pinctrl % 32
def outCount  := (c.pinctrl >>> 5) % 64
def setBase   := (c.pinctrl >>> 11) % 32
def setCount  := (c.pinctrl >>> 16) % 8
def sideBase  := (c.pinctrl >>> 19) % 32
def sideCount := (c.pinctrl >>> 24) % 8
def inBase    := (c.pinctrl >>> 27) % 32
def wrapBottom := c.execctrl % 256
def wrapTop    := (c.execctrl >>> 8) % 256
def jmpPin     := (c.execctrl >>> 16) % 32
def sidePindir := bit c.execctrl 21
def inRight   := bit c.shiftctrl 0
def outRight  := bit c.shiftctrl 1
def autopush  := bit c.shiftctrl 2
def autopull  := bit c.shiftctrl 3
def pushTh := let p := (c.shiftctrl >>> 4) % 32; if p == 0 || p > 16 then 16 else p
def pullTh := let p := (c.shiftctrl >>> 9) % 32; if p == 0 || p > 16 then 16 else p
def crcMsb := bit c.crccfg 5
end Config

/-- Dynamic state of one state machine plus the pin output / direction registers it writes. -/
structure State where
  pc   : Nat := 0
  dly  : Nat := 0
  x    : Nat := 0
  y    : Nat := 0
  z    : Nat := 0
  isr  : Nat := 0
  isrc : Nat := 0
  osr  : Nat := 0
  osrc : Nat := 0
  crc  : Nat := 0
  fz   : Bool := false
  fc   : Bool := false
  pout : Nat := 0        -- pin output register (32 bits: 0-7 uio, 8-14 uo, 24-31 virtual)
  pdir : Nat := 0        -- pin directions
  tx   : List Nat := []  -- TX FIFO contents, head first
  rx   : List Nat := []  -- words pushed to the RX FIFO, oldest first
  halted : Bool := false
  stalled : Bool := false
  deriving Repr, DecidableEq

/-- What one instruction does (the fields of pw_core.jl's local variables at the end of sm_step). -/
structure Eff where
  x : Nat
  y : Nat
  z : Nat
  isr : Nat
  isrc : Nat
  osr : Nat
  osrc : Nat
  crc : Nat
  fz : Bool
  fc : Bool
  npc : Nat
  stall : Bool := false
  halt : Bool := false
  wsel : Nat := 0          -- shared pin-write port: 1 pins, 2 pindirs
  wdata : Nat := 0
  wbase : Nat := 0
  wcount : Nat := 0
  rxpush : Bool := false
  rxdata : Nat := 0
  txpop : Bool := false
  ydec : Bool := false     -- Y-- (jmp y-- or a wait timeout count): applied to the original Y
  crcgo : Bool := false
  crcb : Bool := false

/-- Instruction fields. -/
def opOf (i : Nat) := (i >>> 27) % 32
def seOf (i : Nat) := bit i 26
def svOf (i : Nat) := (i >>> 21) % 32
def dlOf (i : Nat) := (i >>> 16) % 32
def fOf  (i : Nat) := i % M16

def gpr (s : State) (code : Nat) : Nat :=
  match code % 4 with
  | 0 => s.x | 1 => s.y | 2 => s.z | _ => s.isr

/-- Execute instruction `ins` (no delay pending). `pins`: the synchronised pin word. -/
def exec (c : Config) (s : State) (ins pins : Nat) : Eff :=
  let op := opOf ins
  let f := fOf ins
  let seqpc := if s.pc == c.wrapTop then c.wrapBottom else (s.pc + 1) % 256
  let inPins := rotr32 pins c.inBase % M16
  let txe := s.tx.isEmpty
  let rxf := s.rx.length ≥ 4
  let base : Eff := { x := s.x, y := s.y, z := s.z, isr := s.isr, isrc := s.isrc, osr := s.osr, osrc := s.osrc,
                      crc := s.crc, fz := s.fz, fc := s.fc, npc := seqpc }
  match op with
  | 0 =>  -- JMP cond, target
    let cond := (f >>> 12) % 16
    let tgt := f % 256
    let take := match cond with
      | 0 => true | 1 => s.x == 0 | 2 => s.x != 0 | 3 => s.y == 0 | 4 => s.y != 0 | 5 => s.x != s.y
      | 6 => bit pins c.jmpPin | 7 => decide (s.osrc < c.pullTh) | 8 => !bit pins c.jmpPin
      | 9 => s.fz | 10 => !s.fz | 11 => s.fc | 12 => !s.fc | 13 => !txe | 14 => s.z != 0
      | _ => s.crc == c.crcchk
    { base with x := if cond == 2 then dec16 s.x else s.x,
                z := if cond == 14 then dec16 s.z else s.z,
                ydec := cond == 4,
                npc := if take then tgt else seqpc }
  | 1 =>  -- WAIT pol, src, idx [, timeout on Y]
    let pol := bit f 15
    let rel := bit f 13
    let tmo := bit f 12
    let idx := f % 32
    let pval := bit (if rel then rotr32 pins c.inBase else pins) idx
    if pval == pol then { base with fc := if tmo then false else s.fc }
    else if tmo && s.y == 0 then { base with fc := true }
    else { base with stall := true, ydec := tmo }
  | 2 =>  -- IN src, count
    let src := (f >>> 13) % 8
    let cnt := f % 16
    let n := if cnt == 0 then 16 else cnt
    let d := match src with
      | 0 => inPins | 1 => s.x | 2 => s.y | 3 => 0 | 4 => s.z | 5 => 0 | 6 => s.isr | _ => s.osr
    let dm := d % (2 ^ n)
    let nisr := if n == 16 then dm
                else if c.inRight then ((s.isr >>> n) ||| (dm <<< (16 - n))) % M16
                else ((s.isr <<< n) ||| dm) % M16
    let nc := min (s.isrc + n) 16
    let e := { base with crcgo := bit f 12, crcb := bit dm 0 }
    if c.autopush && nc ≥ c.pushTh then
      if rxf then { e with stall := true, crcgo := false }
      else { e with rxpush := true, rxdata := nisr, isr := 0, isrc := 0 }
    else { e with isr := nisr, isrc := nc }
  | 3 =>  -- OUT dst, count
    let dst := (f >>> 13) % 8
    let cnt := f % 16
    let n := if cnt == 0 then 16 else cnt
    let refill := c.autopull && s.osrc ≥ c.pullTh
    if refill && txe then { base with stall := true }
    else
      let o0 := if refill then s.tx.headD 0 else s.osr
      let c0 := if refill then 0 else s.osrc
      let data := if n == 16 then o0 else if c.outRight then o0 % (2 ^ n) else o0 >>> (16 - n)
      let osr' := if n == 16 then 0 else if c.outRight then o0 >>> n else (o0 <<< n) % M16
      let e := { base with txpop := refill, osr := osr', osrc := min (c0 + n) 16,
                           crcgo := bit f 12, crcb := bit data 0 }
      match dst with
      | 0 => { e with wsel := 1, wdata := data, wbase := c.outBase, wcount := c.outCount }
      | 1 => { e with x := data }
      | 2 => { e with y := data }
      | 4 => { e with wsel := 2, wdata := data, wbase := c.outBase, wcount := c.outCount }
      | 5 => { e with npc := data % 256 }
      | 6 => { e with isr := data, isrc := n }
      | 7 => { e with z := data }
      | _ => e
  | 4 =>  -- PUSH [iffull] [block]
    let iffull := bit f 6
    let blk := bit f 5
    if iffull && s.isrc < c.pushTh then base
    else if rxf then
      if blk then { base with stall := true } else { base with isr := 0, isrc := 0 }
    else { base with rxpush := true, rxdata := s.isr, isr := 0, isrc := 0 }
  | 5 =>  -- PULL [ifempty] [block]
    let ifempty := bit f 6
    let blk := bit f 5
    if ifempty && s.osrc < c.pullTh then base
    else if txe then
      if blk then { base with stall := true } else { base with osr := s.x, osrc := 0 }
    else { base with txpop := true, osr := s.tx.headD 0, osrc := 0 }
  | 6 =>  -- MOV dst, op, src
    let dst := (f >>> 12) % 16
    let mop := (f >>> 10) % 4
    let src := f % 16
    let st := s.tx.length ||| (s.rx.length <<< 4) ||| (b2n s.fz <<< 8) ||| (b2n s.fc <<< 9)
    let d := match src with
      | 0 => inPins | 1 => s.x | 2 => s.y | 3 => s.z | 4 => (pins >>> 16) % M16 | 5 => s.isr | 6 => s.osr
      | 7 => 0 | 8 => st | 9 => s.crc % M16 | 10 => 0 | 11 => pins % M16 | 12 => s.pc
      | 13 => (s.crc >>> 16) % M16 | _ => 0
    let v := match mop with
      | 1 => (M16 - 1) ^^^ d | 2 => brev16 d | 3 => bswap16 d | _ => d
    match dst with
    | 0 => { base with wsel := 1, wdata := v, wbase := c.outBase, wcount := c.outCount }
    | 1 => { base with x := v }
    | 2 => { base with y := v }
    | 3 => { base with z := v }
    | 5 => { base with isr := v, isrc := 0 }
    | 6 => { base with osr := v, osrc := 0 }
    | 7 => { base with npc := v % 256 }
    | 8 => { base with wsel := 2, wdata := v, wbase := c.outBase, wcount := c.outCount }
    | 9 => { base with crc := v }
    | 10 => { base with crc := (s.crc % M16) ||| (v <<< 16) }
    | _ => base
  | 7 =>  -- SET dst, imm13
    let dst := (f >>> 13) % 8
    let imm := f % 8192
    match dst with
    | 0 => { base with wsel := 1, wdata := imm, wbase := c.setBase, wcount := c.setCount }
    | 1 => { base with x := imm }
    | 2 => { base with y := imm }
    | 3 => { base with z := imm }
    | 5 => { base with wsel := 2, wdata := imm, wbase := c.setBase, wcount := c.setCount }
    | _ => base
  | 8 =>  -- PIN kind, pin, value
    let kind := (f >>> 14) % 4
    let p := f % 32
    { base with wbase := p, wcount := 1, wsel := if kind == 1 then 2 else 1,
                wdata := if kind == 2 then (if bit s.pout p then 0 else 1) else b2n (bit f 8) }
  | 9 =>  -- ALU aop, dst, src|imm8
    let aop := (f >>> 12) % 16
    let dsel := (f >>> 10) % 4
    let a := gpr s dsel
    let b := if bit f 9 then f % 256 else gpr s f
    let sum := (a + b) % M16
    let dif := (a + M16 - b) % M16
    let sh := b % 16
    let r := match aop with
      | 0 => sum | 1 => dif | 2 => a &&& b | 3 => a ||| b | 4 => a ^^^ b | 5 => (a <<< sh) % M16
      | 6 => a >>> sh | 7 => dif | 8 => a &&& b | 9 => parity16 b | 10 => b | _ => a
    let cy := match aop with
      | 0 => decide (sum < a) | 1 => decide (a < b) | 7 => decide (a < b)
      | 5 => bit a (16 - sh) && sh != 0
      | 6 => bit a (sh - 1) && sh != 0
      | _ => false
    let wr := !(aop == 7 || aop == 8) && aop ≤ 10
    { base with fz := r == 0, fc := cy,
                x := if wr && dsel == 0 then r else s.x, y := if wr && dsel == 1 then r else s.y,
                z := if wr && dsel == 2 then r else s.z, isr := if wr && dsel == 3 then r else s.isr }
  | 10 => -- CRC src
    let src := (f >>> 13) % 8
    let v := match src with
      | 0 => s.x | 1 => s.y | 2 => s.z | 3 => s.isr | 4 => s.osr | 5 => inPins | _ => 0
    { base with crcgo := true, crcb := bit v 0 }
  | 11 => { base with halt := true, npc := s.pc }  -- HALT
  | _ => base

/-- One tick of one state machine with program `prog` (pc -> instruction word) and synchronised pins `pins`. -/
def step (c : Config) (prog : Nat → Nat) (pins : Nat) (s : State) : State :=
  if s.halted then s
  else if s.dly != 0 then { s with dly := s.dly - 1, stalled := false }
  else
    let ins := prog s.pc
    let e := exec c s ins pins
    let crc := if e.crcgo then crcBit s.crc e.crcb c.crcpoly c.crcMsb else e.crc
    let y := if e.ydec then dec16 s.y else e.y
    -- the shared pin-write port, then side-set (which wins and applies even when stalled)
    let wm := rotl32 (mask e.wcount % M16) e.wbase
    let wv := rotl32 e.wdata e.wbase &&& wm
    let pv0 := if e.wsel == 1 then wv else 0
    let pm0 := if e.wsel == 1 then wm else 0
    let dv0 := if e.wsel == 2 then wv else 0
    let dm0 := if e.wsel == 2 then wm else 0
    let side := seOf ins && c.sideCount != 0
    let smask := rotl32 (mask c.sideCount) c.sideBase
    let sval := rotl32 (svOf ins) c.sideBase &&& smask
    let (pv, pm, dv, dm) :=
      if side then
        if c.sidePindir then (pv0, pm0, (dv0 &&& not32 smask) ||| sval, dm0 ||| smask)
        else ((pv0 &&& not32 smask) ||| sval, pm0 ||| smask, dv0, dm0)
      else (pv0, pm0, dv0, dm0)
    let pout := (s.pout &&& not32 pm) ||| pv
    let pdir := (s.pdir &&& not32 dm) ||| dv
    if e.stall then
      { s with y := y, pout := pout, pdir := pdir, stalled := true }
    else
      { s with pc := e.npc, dly := dlOf ins, x := e.x, y := y, z := e.z, isr := e.isr, isrc := e.isrc,
               osr := e.osr, osrc := e.osrc, crc := crc, fz := e.fz, fc := e.fc, pout := pout, pdir := pdir,
               tx := if e.txpop then s.tx.drop 1 else s.tx,
               rx := if e.rxpush then s.rx ++ [e.rxdata] else s.rx,
               halted := e.halt, stalled := false }

/-- A program: its words and configuration, as produced by tools/pwasm.py. -/
structure Program where
  name   : String
  words  : List Nat
  config : Config
  initPins : Nat := 0     -- pout after `.init_pins`
  initDirs : Nat := 0
  od       : Nat := 0     -- open-drain mask of pins 0-7 (global ODMASK)

def Program.fetch (p : Program) (pc : Nat) : Nat := p.words.getD pc 0

end ProtoWeave
