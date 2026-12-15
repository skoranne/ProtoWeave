/- I2C write, bytes 128..191 (a separate module so that lake checks the four parts in parallel). -/
import ProtoWeave.Proofs.I2cDef
namespace ProtoWeave

-- i2c: kernel-checked chunks 8..11 (16 bytes each)
theorem i2c_c8 : chunk i2cF 128 = true := by decide +kernel
theorem i2c_c9 : chunk i2cF 144 = true := by decide +kernel
theorem i2c_c10 : chunk i2cF 160 = true := by decide +kernel
theorem i2c_c11 : chunk i2cF 176 = true := by decide +kernel

end ProtoWeave
