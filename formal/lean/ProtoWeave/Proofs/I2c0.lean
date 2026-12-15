/- I2C write, bytes 0..63 (a separate module so that lake checks the four parts in parallel). -/
import ProtoWeave.Proofs.I2cDef
namespace ProtoWeave

-- i2c: kernel-checked chunks 0..3 (16 bytes each)
theorem i2c_c0 : chunk i2cF 0 = true := by decide +kernel
theorem i2c_c1 : chunk i2cF 16 = true := by decide +kernel
theorem i2c_c2 : chunk i2cF 32 = true := by decide +kernel
theorem i2c_c3 : chunk i2cF 48 = true := by decide +kernel

end ProtoWeave
