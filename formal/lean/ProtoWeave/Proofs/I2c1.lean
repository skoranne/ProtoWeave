/- I2C write, bytes 64..127 (a separate module so that lake checks the four parts in parallel). -/
import ProtoWeave.Proofs.I2cDef
namespace ProtoWeave

-- i2c: kernel-checked chunks 4..7 (16 bytes each)
theorem i2c_c4 : chunk i2cF 64 = true := by decide +kernel
theorem i2c_c5 : chunk i2cF 80 = true := by decide +kernel
theorem i2c_c6 : chunk i2cF 96 = true := by decide +kernel
theorem i2c_c7 : chunk i2cF 112 = true := by decide +kernel

end ProtoWeave
