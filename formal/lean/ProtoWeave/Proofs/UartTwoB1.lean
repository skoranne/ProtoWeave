/- UART two bytes, property B, chunks 8..15 (separate module: checked in parallel). -/
import ProtoWeave.Proofs.UartTwoDef
namespace ProtoWeave

theorem uartTwoB_c8 : chunk uartTwoBF 128 = true := by decide +kernel
theorem uartTwoB_c9 : chunk uartTwoBF 144 = true := by decide +kernel
theorem uartTwoB_c10 : chunk uartTwoBF 160 = true := by decide +kernel
theorem uartTwoB_c11 : chunk uartTwoBF 176 = true := by decide +kernel
theorem uartTwoB_c12 : chunk uartTwoBF 192 = true := by decide +kernel
theorem uartTwoB_c13 : chunk uartTwoBF 208 = true := by decide +kernel
theorem uartTwoB_c14 : chunk uartTwoBF 224 = true := by decide +kernel
theorem uartTwoB_c15 : chunk uartTwoBF 240 = true := by decide +kernel

end ProtoWeave
