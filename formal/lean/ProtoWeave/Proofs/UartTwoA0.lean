/- UART two bytes, property A, chunks 0..7 (separate module: checked in parallel). -/
import ProtoWeave.Proofs.UartTwoDef
namespace ProtoWeave

theorem uartTwoA_c0 : chunk uartTwoAF 0 = true := by decide +kernel
theorem uartTwoA_c1 : chunk uartTwoAF 16 = true := by decide +kernel
theorem uartTwoA_c2 : chunk uartTwoAF 32 = true := by decide +kernel
theorem uartTwoA_c3 : chunk uartTwoAF 48 = true := by decide +kernel
theorem uartTwoA_c4 : chunk uartTwoAF 64 = true := by decide +kernel
theorem uartTwoA_c5 : chunk uartTwoAF 80 = true := by decide +kernel
theorem uartTwoA_c6 : chunk uartTwoAF 96 = true := by decide +kernel
theorem uartTwoA_c7 : chunk uartTwoAF 112 = true := by decide +kernel

end ProtoWeave
