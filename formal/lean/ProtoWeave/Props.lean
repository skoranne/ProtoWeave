/-
Protocol properties as executable trace predicates (Bool functions on the observed pin trace), and the peer models
the closed systems use. The same predicates are implemented in formal/julia/lean_conformance.jl and checked on the
golden model, whose traces replay on the RTL.
-/
import ProtoWeave.ISA
import ProtoWeave.System
import ProtoWeave.Programs
namespace ProtoWeave

/-- Pin `k` (0-6 = uo0-uo6) of the uo pads in each observation. -/
def uoPin (k : Nat) (tr : List Obs) : List Bool := tr.map fun o => bit o.uo k
/-- uio line `k` in each observation. -/
def uioPin (k : Nat) (tr : List Obs) : List Bool := tr.map fun o => bit o.line k

-- ------------------------------------------------------------------------------------------------ UART (8N1)

/-- The 8N1 waveform the transmitter must produce, tick by tick, for byte `b` when the SM starts with `b` already
in the TX FIFO: `pre` ticks of idle / stop level (high), the start bit (low), data bits LSB first, then the stop bit
and idle (high). Each bit lasts `T` ticks. -/
def uartExpected (T pre : Nat) (b : Nat) (n : Nat) : List Bool :=
  (List.range n).map fun t =>
    if t < pre then true
    else if t < pre + T then false
    else if t < pre + 9 * T then bit b ((t - pre - T) / T)
    else true

/-- A UART receiver as a predicate: find the first falling edge, then sample the middle of each bit.
`some b` if the start bit is still low mid-bit and the stop bit is high, `none` otherwise. -/
def uartDecode (T : Nat) (w : List Bool) : Option Nat :=
  let idx := (List.range (w.length - 1)).find? fun t => w.getD t false && !w.getD (t + 1) true
  match idx with
  | none => none
  | some e =>
    let s := e + 1                           -- first low tick
    let at_ (k : Nat) := w.getD (s + k * T + T / 2) false
    if at_ 0 then none
    else if !at_ 9 then none
    else some ((List.range 8).foldl (fun a k => a ||| (b2n (at_ (k + 1)) <<< k)) 0)

/-- The UART transmitter's waveform on uo0 for byte `b`, `n` ticks. -/
def uartWave (n b : Nat) : List Bool :=
  uoPin 0 (runSys uartTx Peer.none n { sm := initState uartTx [b], peer := () }).1

/-- Two bytes back to back. -/
def uartWave2 (n b1 b2 : Nat) : List Bool :=
  uoPin 0 (runSys uartTx Peer.none n { sm := initState uartTx [b1, b2], peer := () }).1

-- ------------------------------------------------------------------------------------------------ SPI (mode 0)

/-- SPI mode-0 target: drives MISO (ui1) with byte `m`, MSB first; the first bit is valid as soon as CS falls and
it shifts to the next bit on every falling SCK edge while CS is low. State: (m, bits sent, previous SCK). -/
def spiTarget : Peer (Nat × Nat × Bool) where
  drive := fun (m, k, _) => (b2n (bit m (7 - k % 8)) <<< 1, 0)
  observe := fun (m, k, sck0) uo _ =>
    let sck := bit uo 1
    let cs := bit uo 3
    if cs then (m, 0, sck) else (m, if sck0 && !sck then k + 1 else k, sck)

/-- Pins of the SPI controller: uo1 = SCK, uo2 = MOSI, uo3 = CS. -/
def spiRun (p : Program) (n b m : Nat) : List Obs × Sys (Nat × Nat × Bool) :=
  runSys p spiTarget n { sm := initState p [0, b], peer := (m, 0, false) }

/-- Consecutive pairs `(x t, x (t+1))` of a trace. The predicates below are written with `zip` / `filterMap` rather than
indexing, so that they evaluate in linear time (they are evaluated in the kernel for all 256 bytes). -/
def pairs (l : List Bool) : List (Bool × Bool) := l.zip l.tail

/-- Number of rising edges (low in tick t, high in tick t+1). -/
def risingCount (x : List Bool) : Nat := ((pairs x).filter fun (a, b) => !a && b).length

/-- The values of `d` in the ticks where `clk` has just risen (clk low in tick t, high in tick t+1: value of d in
tick t+1). -/
def atRising (clk d : List Bool) : List Bool :=
  ((pairs clk).zip d.tail).filterMap fun ((a, b), v) => if !a && b then some v else none

/-- The 8 bits of `b`, MSB first. -/
def msbFirst (b : Nat) : List Bool := (List.range 8).map fun k => bit b (7 - k)

/-- SPI mode-0 controller properties for a one-byte transaction (header word 0, then byte `b`) against a target
sending `m`, over the whole trace:
1. CS starts high, goes low once and is high again at the end;
2. SCK is low whenever CS is high (idle level of mode 0);
3. exactly 8 rising SCK edges;
4. MOSI changes only in ticks where SCK is low (it is stable through every high phase and at every rising edge);
5. the MOSI values at the 8 rising edges are `b`, MSB first;
6. the controller pushed exactly one word, and it is `m`. -/
def spiMode0Ok (tr : List Obs) (fin : State) (b m : Nat) : Bool :=
  let sck := uoPin 1 tr
  let mosi := uoPin 2 tr
  let cs := uoPin 3 tr
  cs.headD false && cs.getLastD false &&
  ((pairs cs).filter fun (a, c) => a && !c).length == 1 &&
  (cs.zip sck).all (fun (c, k) => !c || !k) &&
  risingCount sck == 8 &&
  ((pairs mosi).zip sck.tail).all (fun ((a, c), k) => a == c || !k) &&
  atRising sck mosi == msbFirst b &&
  fin.rx == [m]

-- ------------------------------------------------------------------------------------------------ I2C (write)

/-- I2C target for a write: acknowledges (pulls SDA low) during the 9th SCL clock of every byte (after the 9k-th falling SCL edge since START, which itself ends with one); never stretches
SCL. State: (SCL falling edges since START, previous SCL, previous SDA). -/
def i2cAckTarget : Peer (Nat × Bool × Bool) where
  drive := fun (k, _, _) => (0, if k > 0 && k % 9 == 0 then 1 else 0)
  observe := fun (k, scl0, sda0) _ line =>
    let scl := bit line 1
    let sda := bit line 0
    let start := scl0 && scl && sda0 && !sda
    (if start then 0 else if scl0 && !scl then k + 1 else k, scl, sda)

/-- uio0 = SDA, uio1 = SCL (open drain). Command word: data byte in [15:8], START (bit0), STOP (bit1). -/
def i2cRun (n b : Nat) : List Obs × Sys (Nat × Bool × Bool) :=
  runSys i2cCtrl i2cAckTarget n { sm := initState i2cCtrl [(b <<< 8) ||| 3], peer := (0, true, true) }

/-- I2C bus properties for one write of byte `b` with START and STOP:
1. SDA changes while SCL is high exactly twice: a falling SDA (START) and later a rising SDA (STOP);
2. 10 rising SCL edges (8 data, ACK, before STOP); SDA at the first 8 is `b`, MSB first;
3. the controller reports the target's ACK (RX word 0);
4. the bus ends idle (SDA and SCL high). -/
def i2cWriteOk (tr : List Obs) (fin : State) (b : Nat) : Bool :=
  let sda := uioPin 0 tr
  let scl := uioPin 1 tr
  -- SDA transitions (before, after) in ticks where SCL is high before and after
  let chg := ((pairs scl).zip (pairs sda)).filterMap fun ((k0, k1), (d0, d1)) =>
    if k0 && k1 && d0 != d1 then some (d0, d1) else none
  chg == [(true, false), (false, true)] &&
  risingCount scl == 10 &&  -- 8 data clocks, the ACK clock, SCL rising before STOP (SCL idles high at START)
  (atRising scl sda).take 8 == msbFirst b &&
  fin.rx == [0] && sda.getLastD false && scl.getLastD false

end ProtoWeave
