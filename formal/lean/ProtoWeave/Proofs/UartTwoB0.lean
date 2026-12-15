/- UART two bytes, property B, chunks 0..7 (separate module: checked in parallel). -/
import ProtoWeave.Proofs.UartTwoDef
namespace ProtoWeave

theorem uartTwoB_c0 : chunk uartTwoBF 0 = true := by decide +kernel
theorem uartTwoB_c1 : chunk uartTwoBF 16 = true := by decide +kernel
theorem uartTwoB_c2 : chunk uartTwoBF 32 = true := by decide +kernel
theorem uartTwoB_c3 : chunk uartTwoBF 48 = true := by decide +kernel
theorem uartTwoB_c4 : chunk uartTwoBF 64 = true := by decide +kernel
theorem uartTwoB_c5 : chunk uartTwoBF 80 = true := by decide +kernel
theorem uartTwoB_c6 : chunk uartTwoBF 96 = true := by decide +kernel
theorem uartTwoB_c7 : chunk uartTwoBF 112 = true := by decide +kernel

end ProtoWeave
