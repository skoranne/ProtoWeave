/- I2C write, bytes 192..255 (a separate module so that lake checks the four parts in parallel). -/
import ProtoWeave.Proofs.I2cDef
namespace ProtoWeave

-- i2c: kernel-checked chunks 12..15 (16 bytes each)
theorem i2c_c12 : chunk i2cF 192 = true := by decide +kernel
theorem i2c_c13 : chunk i2cF 208 = true := by decide +kernel
theorem i2c_c14 : chunk i2cF 224 = true := by decide +kernel
theorem i2c_c15 : chunk i2cF 240 = true := by decide +kernel

end ProtoWeave
