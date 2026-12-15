/- UART transmitter, two bytes back to back, for every first and every second byte. -/
import ProtoWeave.Proofs.UartTwoA0
import ProtoWeave.Proofs.UartTwoA1
import ProtoWeave.Proofs.UartTwoB0
import ProtoWeave.Proofs.UartTwoB1
namespace ProtoWeave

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
