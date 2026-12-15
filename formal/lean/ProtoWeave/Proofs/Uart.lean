/- UART 8N1 transmitter (programs/uart_tx.pws): waveform, receiver view, idle forever, for every byte. -/
import ProtoWeave.Proofs.Basic
namespace ProtoWeave

-- ============================================================================================ UART 8N1 (uart_tx)

/-- Ticks per bit of programs/uart_tx.pws (each bit is an instruction with delay 7, or two with 0 + 6). -/
def uartT : Nat := 8

def uartWaveF (b : Nat) : Bool := uartWave 96 b == uartExpected uartT uartT b 96
-- uartWave: 16 kernel-checked chunks of 16 bytes
theorem uartWave_c0 : chunk uartWaveF 0 = true := by decide +kernel
theorem uartWave_c1 : chunk uartWaveF 16 = true := by decide +kernel
theorem uartWave_c2 : chunk uartWaveF 32 = true := by decide +kernel
theorem uartWave_c3 : chunk uartWaveF 48 = true := by decide +kernel
theorem uartWave_c4 : chunk uartWaveF 64 = true := by decide +kernel
theorem uartWave_c5 : chunk uartWaveF 80 = true := by decide +kernel
theorem uartWave_c6 : chunk uartWaveF 96 = true := by decide +kernel
theorem uartWave_c7 : chunk uartWaveF 112 = true := by decide +kernel
theorem uartWave_c8 : chunk uartWaveF 128 = true := by decide +kernel
theorem uartWave_c9 : chunk uartWaveF 144 = true := by decide +kernel
theorem uartWave_c10 : chunk uartWaveF 160 = true := by decide +kernel
theorem uartWave_c11 : chunk uartWaveF 176 = true := by decide +kernel
theorem uartWave_c12 : chunk uartWaveF 192 = true := by decide +kernel
theorem uartWave_c13 : chunk uartWaveF 208 = true := by decide +kernel
theorem uartWave_c14 : chunk uartWaveF 224 = true := by decide +kernel
theorem uartWave_c15 : chunk uartWaveF 240 = true := by decide +kernel
theorem uartWave_all : ∀ b, b < 256 → uartWaveF b = true :=
  all256 uartWaveF fun k => match k with
    | 0 => fun _ => uartWave_c0
    | 1 => fun _ => uartWave_c1
    | 2 => fun _ => uartWave_c2
    | 3 => fun _ => uartWave_c3
    | 4 => fun _ => uartWave_c4
    | 5 => fun _ => uartWave_c5
    | 6 => fun _ => uartWave_c6
    | 7 => fun _ => uartWave_c7
    | 8 => fun _ => uartWave_c8
    | 9 => fun _ => uartWave_c9
    | 10 => fun _ => uartWave_c10
    | 11 => fun _ => uartWave_c11
    | 12 => fun _ => uartWave_c12
    | 13 => fun _ => uartWave_c13
    | 14 => fun _ => uartWave_c14
    | 15 => fun _ => uartWave_c15
    | _ + 16 => fun hk => absurd hk (by omega)

/-- **UART TX waveform.** For every byte, starting with the byte in the TX FIFO, uo0 is: high for 8 ticks (the
`pull` with the stop/idle side-set), the start bit low for 8 ticks, the 8 data bits LSB first, 8 ticks each, then
high. Exact, tick by tick, for the first 96 ticks. -/
theorem uart_tx_waveform (b : Nat) (hb : b < 256) : uartWave 96 b = uartExpected uartT uartT b 96 := by
  simpa [uartWaveF] using uartWave_all b hb

def uartFin (b : Nat) : Sys Unit := (runSys uartTx Peer.none 96 { sm := initState uartTx [b], peer := () }).2

def uartIdleF (b : Nat) : Bool := sysEq (sysStep uartTx Peer.none (uartFin b)) (uartFin b) && bit (uartFin b).sm.pout 8
-- uartIdle: 16 kernel-checked chunks of 16 bytes
theorem uartIdle_c0 : chunk uartIdleF 0 = true := by decide +kernel
theorem uartIdle_c1 : chunk uartIdleF 16 = true := by decide +kernel
theorem uartIdle_c2 : chunk uartIdleF 32 = true := by decide +kernel
theorem uartIdle_c3 : chunk uartIdleF 48 = true := by decide +kernel
theorem uartIdle_c4 : chunk uartIdleF 64 = true := by decide +kernel
theorem uartIdle_c5 : chunk uartIdleF 80 = true := by decide +kernel
theorem uartIdle_c6 : chunk uartIdleF 96 = true := by decide +kernel
theorem uartIdle_c7 : chunk uartIdleF 112 = true := by decide +kernel
theorem uartIdle_c8 : chunk uartIdleF 128 = true := by decide +kernel
theorem uartIdle_c9 : chunk uartIdleF 144 = true := by decide +kernel
theorem uartIdle_c10 : chunk uartIdleF 160 = true := by decide +kernel
theorem uartIdle_c11 : chunk uartIdleF 176 = true := by decide +kernel
theorem uartIdle_c12 : chunk uartIdleF 192 = true := by decide +kernel
theorem uartIdle_c13 : chunk uartIdleF 208 = true := by decide +kernel
theorem uartIdle_c14 : chunk uartIdleF 224 = true := by decide +kernel
theorem uartIdle_c15 : chunk uartIdleF 240 = true := by decide +kernel
theorem uartIdle_all : ∀ b, b < 256 → uartIdleF b = true :=
  all256 uartIdleF fun k => match k with
    | 0 => fun _ => uartIdle_c0
    | 1 => fun _ => uartIdle_c1
    | 2 => fun _ => uartIdle_c2
    | 3 => fun _ => uartIdle_c3
    | 4 => fun _ => uartIdle_c4
    | 5 => fun _ => uartIdle_c5
    | 6 => fun _ => uartIdle_c6
    | 7 => fun _ => uartIdle_c7
    | 8 => fun _ => uartIdle_c8
    | 9 => fun _ => uartIdle_c9
    | 10 => fun _ => uartIdle_c10
    | 11 => fun _ => uartIdle_c11
    | 12 => fun _ => uartIdle_c12
    | 13 => fun _ => uartIdle_c13
    | 14 => fun _ => uartIdle_c14
    | 15 => fun _ => uartIdle_c15
    | _ + 16 => fun hk => absurd hk (by omega)

/-- **UART TX idles high forever** after the frame: the system is at a fixed point (the SM stalls in `pull` with
side-set 1) and uo0 is high in every later tick. -/
theorem uart_tx_idle_forever (b : Nat) (hb : b < 256) (n : Nat) :
    runSys uartTx Peer.none n (uartFin b) = (List.replicate n (obsOf uartTx Peer.none (uartFin b)), uartFin b) ∧
    bit (uartFin b).sm.pout 8 = true := by
  have h := uartIdle_all b hb
  simp only [uartIdleF, Bool.and_eq_true] at h
  exact ⟨runSys_fixpoint _ _ _ (sysEq_eq h.1) n, h.2⟩

def uartDecodeF (b : Nat) : Bool := uartDecode uartT (uartWave 96 b) == some b
-- uartDecodeC: 16 kernel-checked chunks of 16 bytes
theorem uartDecodeC_c0 : chunk uartDecodeF 0 = true := by decide +kernel
theorem uartDecodeC_c1 : chunk uartDecodeF 16 = true := by decide +kernel
theorem uartDecodeC_c2 : chunk uartDecodeF 32 = true := by decide +kernel
theorem uartDecodeC_c3 : chunk uartDecodeF 48 = true := by decide +kernel
theorem uartDecodeC_c4 : chunk uartDecodeF 64 = true := by decide +kernel
theorem uartDecodeC_c5 : chunk uartDecodeF 80 = true := by decide +kernel
theorem uartDecodeC_c6 : chunk uartDecodeF 96 = true := by decide +kernel
theorem uartDecodeC_c7 : chunk uartDecodeF 112 = true := by decide +kernel
theorem uartDecodeC_c8 : chunk uartDecodeF 128 = true := by decide +kernel
theorem uartDecodeC_c9 : chunk uartDecodeF 144 = true := by decide +kernel
theorem uartDecodeC_c10 : chunk uartDecodeF 160 = true := by decide +kernel
theorem uartDecodeC_c11 : chunk uartDecodeF 176 = true := by decide +kernel
theorem uartDecodeC_c12 : chunk uartDecodeF 192 = true := by decide +kernel
theorem uartDecodeC_c13 : chunk uartDecodeF 208 = true := by decide +kernel
theorem uartDecodeC_c14 : chunk uartDecodeF 224 = true := by decide +kernel
theorem uartDecodeC_c15 : chunk uartDecodeF 240 = true := by decide +kernel
theorem uartDecodeC_all : ∀ b, b < 256 → uartDecodeF b = true :=
  all256 uartDecodeF fun k => match k with
    | 0 => fun _ => uartDecodeC_c0
    | 1 => fun _ => uartDecodeC_c1
    | 2 => fun _ => uartDecodeC_c2
    | 3 => fun _ => uartDecodeC_c3
    | 4 => fun _ => uartDecodeC_c4
    | 5 => fun _ => uartDecodeC_c5
    | 6 => fun _ => uartDecodeC_c6
    | 7 => fun _ => uartDecodeC_c7
    | 8 => fun _ => uartDecodeC_c8
    | 9 => fun _ => uartDecodeC_c9
    | 10 => fun _ => uartDecodeC_c10
    | 11 => fun _ => uartDecodeC_c11
    | 12 => fun _ => uartDecodeC_c12
    | 13 => fun _ => uartDecodeC_c13
    | 14 => fun _ => uartDecodeC_c14
    | 15 => fun _ => uartDecodeC_c15
    | _ + 16 => fun hk => absurd hk (by omega)

/-- **UART receiver view.** A mid-bit sampling receiver decodes every byte back (start bit low, stop bit high). -/
theorem uart_tx_decodes (b : Nat) (hb : b < 256) : uartDecode uartT (uartWave 96 b) = some b := by
  simpa [uartDecodeF] using uartDecodeC_all b hb

end ProtoWeave
