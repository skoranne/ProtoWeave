/- UART two bytes, property A, chunks 8..15 (separate module: checked in parallel). -/
import ProtoWeave.Proofs.UartTwoDef
namespace ProtoWeave

theorem uartTwoA_c8 : chunk uartTwoAF 128 = true := by decide +kernel
theorem uartTwoA_c9 : chunk uartTwoAF 144 = true := by decide +kernel
theorem uartTwoA_c10 : chunk uartTwoAF 160 = true := by decide +kernel
theorem uartTwoA_c11 : chunk uartTwoAF 176 = true := by decide +kernel
theorem uartTwoA_c12 : chunk uartTwoAF 192 = true := by decide +kernel
theorem uartTwoA_c13 : chunk uartTwoAF 208 = true := by decide +kernel
theorem uartTwoA_c14 : chunk uartTwoAF 224 = true := by decide +kernel
theorem uartTwoA_c15 : chunk uartTwoAF 240 = true := by decide +kernel

end ProtoWeave
