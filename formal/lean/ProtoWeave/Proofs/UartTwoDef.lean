/- UART transmitter, two bytes back to back: the checked properties. -/
import ProtoWeave.Proofs.Basic
namespace ProtoWeave

/-- Two bytes back to back: the stop bit of the first lasts exactly 8 ticks, then the second frame starts. -/
def uartTwoExpected (b1 b2 : Nat) (n : Nat) : List Bool :=
  (List.range n).map fun t =>
    if t < 88 then (uartExpected uartT uartT b1 88).getD t true
    else (uartExpected uartT uartT b2 96).getD (t - 80) true

def uartTwoAF (b1 : Nat) : Bool := uartWave2 176 b1 0x5A == uartTwoExpected b1 0x5A 176
def uartTwoBF (b2 : Nat) : Bool := uartWave2 176 0xC3 b2 == uartTwoExpected 0xC3 b2 176

end ProtoWeave
