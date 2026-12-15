/- I2C controller (programs/i2c_ctrl.pws): the checked property. -/
import ProtoWeave.Proofs.Basic
namespace ProtoWeave

-- ============================================================================================ I2C write (i2c_ctrl)

def i2cF (b : Nat) : Bool :=
  let r := i2cRun 160 b
  i2cWriteOk r.1 r.2.sm b && sysEq (sysStep i2cCtrl i2cAckTarget r.2) r.2

end ProtoWeave
