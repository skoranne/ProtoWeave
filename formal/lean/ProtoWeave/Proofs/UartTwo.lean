/- UART transmitter, two bytes back to back. -/
import ProtoWeave.Proofs.Uart
namespace ProtoWeave

/-- Two bytes back to back: the stop bit of the first lasts exactly 8 ticks, then the second frame starts. -/
def uartTwoExpected (b1 b2 : Nat) (n : Nat) : List Bool :=
  (List.range n).map fun t =>
    if t < 88 then (uartExpected uartT uartT b1 88).getD t true
    else (uartExpected uartT uartT b2 96).getD (t - 80) true

def uartTwoAF (b1 : Nat) : Bool := uartWave2 176 b1 0x5A == uartTwoExpected b1 0x5A 176
def uartTwoBF (b2 : Nat) : Bool := uartWave2 176 0xC3 b2 == uartTwoExpected 0xC3 b2 176
-- uartTwoA: 16 kernel-checked chunks of 16 bytes
theorem uartTwoA_c0 : chunk uartTwoAF 0 = true := by decide +kernel
theorem uartTwoA_c1 : chunk uartTwoAF 16 = true := by decide +kernel
theorem uartTwoA_c2 : chunk uartTwoAF 32 = true := by decide +kernel
theorem uartTwoA_c3 : chunk uartTwoAF 48 = true := by decide +kernel
theorem uartTwoA_c4 : chunk uartTwoAF 64 = true := by decide +kernel
theorem uartTwoA_c5 : chunk uartTwoAF 80 = true := by decide +kernel
theorem uartTwoA_c6 : chunk uartTwoAF 96 = true := by decide +kernel
theorem uartTwoA_c7 : chunk uartTwoAF 112 = true := by decide +kernel
theorem uartTwoA_c8 : chunk uartTwoAF 128 = true := by decide +kernel
theorem uartTwoA_c9 : chunk uartTwoAF 144 = true := by decide +kernel
theorem uartTwoA_c10 : chunk uartTwoAF 160 = true := by decide +kernel
theorem uartTwoA_c11 : chunk uartTwoAF 176 = true := by decide +kernel
theorem uartTwoA_c12 : chunk uartTwoAF 192 = true := by decide +kernel
theorem uartTwoA_c13 : chunk uartTwoAF 208 = true := by decide +kernel
theorem uartTwoA_c14 : chunk uartTwoAF 224 = true := by decide +kernel
theorem uartTwoA_c15 : chunk uartTwoAF 240 = true := by decide +kernel
theorem uartTwoA_all : ∀ b, b < 256 → uartTwoAF b = true :=
  all256 uartTwoAF fun k => match k with
    | 0 => fun _ => uartTwoA_c0
    | 1 => fun _ => uartTwoA_c1
    | 2 => fun _ => uartTwoA_c2
    | 3 => fun _ => uartTwoA_c3
    | 4 => fun _ => uartTwoA_c4
    | 5 => fun _ => uartTwoA_c5
    | 6 => fun _ => uartTwoA_c6
    | 7 => fun _ => uartTwoA_c7
    | 8 => fun _ => uartTwoA_c8
    | 9 => fun _ => uartTwoA_c9
    | 10 => fun _ => uartTwoA_c10
    | 11 => fun _ => uartTwoA_c11
    | 12 => fun _ => uartTwoA_c12
    | 13 => fun _ => uartTwoA_c13
    | 14 => fun _ => uartTwoA_c14
    | 15 => fun _ => uartTwoA_c15
    | _ + 16 => fun hk => absurd hk (by omega)
-- uartTwoB: 16 kernel-checked chunks of 16 bytes
theorem uartTwoB_c0 : chunk uartTwoBF 0 = true := by decide +kernel
theorem uartTwoB_c1 : chunk uartTwoBF 16 = true := by decide +kernel
theorem uartTwoB_c2 : chunk uartTwoBF 32 = true := by decide +kernel
theorem uartTwoB_c3 : chunk uartTwoBF 48 = true := by decide +kernel
theorem uartTwoB_c4 : chunk uartTwoBF 64 = true := by decide +kernel
theorem uartTwoB_c5 : chunk uartTwoBF 80 = true := by decide +kernel
theorem uartTwoB_c6 : chunk uartTwoBF 96 = true := by decide +kernel
theorem uartTwoB_c7 : chunk uartTwoBF 112 = true := by decide +kernel
theorem uartTwoB_c8 : chunk uartTwoBF 128 = true := by decide +kernel
theorem uartTwoB_c9 : chunk uartTwoBF 144 = true := by decide +kernel
theorem uartTwoB_c10 : chunk uartTwoBF 160 = true := by decide +kernel
theorem uartTwoB_c11 : chunk uartTwoBF 176 = true := by decide +kernel
theorem uartTwoB_c12 : chunk uartTwoBF 192 = true := by decide +kernel
theorem uartTwoB_c13 : chunk uartTwoBF 208 = true := by decide +kernel
theorem uartTwoB_c14 : chunk uartTwoBF 224 = true := by decide +kernel
theorem uartTwoB_c15 : chunk uartTwoBF 240 = true := by decide +kernel
theorem uartTwoB_all : ∀ b, b < 256 → uartTwoBF b = true :=
  all256 uartTwoBF fun k => match k with
    | 0 => fun _ => uartTwoB_c0
    | 1 => fun _ => uartTwoB_c1
    | 2 => fun _ => uartTwoB_c2
    | 3 => fun _ => uartTwoB_c3
    | 4 => fun _ => uartTwoB_c4
    | 5 => fun _ => uartTwoB_c5
    | 6 => fun _ => uartTwoB_c6
    | 7 => fun _ => uartTwoB_c7
    | 8 => fun _ => uartTwoB_c8
    | 9 => fun _ => uartTwoB_c9
    | 10 => fun _ => uartTwoB_c10
    | 11 => fun _ => uartTwoB_c11
    | 12 => fun _ => uartTwoB_c12
    | 13 => fun _ => uartTwoB_c13
    | 14 => fun _ => uartTwoB_c14
    | 15 => fun _ => uartTwoB_c15
    | _ + 16 => fun hk => absurd hk (by omega)

/-- **UART back to back**, every first byte (with a fixed second byte) and every second byte (with a fixed first
byte): no gap and no shortened stop bit between frames. -/
theorem uart_tx_back_to_back :
    (∀ b1, b1 < 256 → uartWave2 176 b1 0x5A = uartTwoExpected b1 0x5A 176) ∧
    (∀ b2, b2 < 256 → uartWave2 176 0xC3 b2 = uartTwoExpected 0xC3 b2 176) :=
  ⟨fun b hb => by simpa [uartTwoAF] using uartTwoA_all b hb, fun b hb => by simpa [uartTwoBF] using uartTwoB_all b hb⟩

end ProtoWeave
