/-
pwtrace: export the Lean model's per-tick pin traces for formal/julia/lean_conformance.jl, which replays the same
programs and inputs in the Julia golden model and compares tick by tick.
  lake exe pwtrace > traces.txt
Line formats (pin strings have one character per tick, '1' high):
  uart <b> <uo0>
  spi <b> <m> <sck> <mosi> <cs> <rx word>
  i2c <b> <sda> <scl> <rx word>
-/
import ProtoWeave.Props
open ProtoWeave

def s01 (l : List Bool) : String := String.ofList (l.map fun b => if b then '1' else '0')

def main : IO Unit := do
  for b in List.range 256 do
    IO.println s!"uart {b} {s01 (uartWave 96 b)}"
  for b in List.range 256 do
    let m := b ^^^ 0xA5
    let (tr, fin) := spiRun spiMode0 60 b m
    IO.println s!"spi {b} {m} {s01 (uoPin 1 tr)} {s01 (uoPin 2 tr)} {s01 (uoPin 3 tr)} {fin.sm.rx.headD 65535}"
  for b in List.range 256 do
    let (tr, fin) := i2cRun 160 b
    IO.println s!"i2c {b} {s01 (uioPin 0 tr)} {s01 (uioPin 1 tr)} {fin.sm.rx.headD 65535}"
