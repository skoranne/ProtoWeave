/- I2C controller write of every byte with START and STOP to an acknowledging target. -/
import ProtoWeave.Proofs.I2c0
import ProtoWeave.Proofs.I2c1
import ProtoWeave.Proofs.I2c2
import ProtoWeave.Proofs.I2c3
namespace ProtoWeave

theorem i2c_all : ∀ b, b < 256 → i2cF b = true :=
  all256 i2cF fun k => match k with
    | 0 => fun _ => i2c_c0
    | 1 => fun _ => i2c_c1
    | 2 => fun _ => i2c_c2
    | 3 => fun _ => i2c_c3
    | 4 => fun _ => i2c_c4
    | 5 => fun _ => i2c_c5
    | 6 => fun _ => i2c_c6
    | 7 => fun _ => i2c_c7
    | 8 => fun _ => i2c_c8
    | 9 => fun _ => i2c_c9
    | 10 => fun _ => i2c_c10
    | 11 => fun _ => i2c_c11
    | 12 => fun _ => i2c_c12
    | 13 => fun _ => i2c_c13
    | 14 => fun _ => i2c_c14
    | 15 => fun _ => i2c_c15
    | _ + 16 => fun hk => absurd hk (by omega)

/-- **I2C controller**, write of every byte with START and STOP to an acknowledging target: SDA changes while SCL is
high only for START (falling) and STOP (rising); SDA at the 8 data clocks is `b` MSB first; the ACK is reported as
0; the bus ends idle and stays so. -/
theorem i2c_write_byte (b : Nat) (hb : b < 256) :
    let r := i2cRun 160 b
    i2cWriteOk r.1 r.2.sm b = true ∧
    ∀ n, runSys i2cCtrl i2cAckTarget n r.2 = (List.replicate n (obsOf i2cCtrl i2cAckTarget r.2), r.2) := by
  have h := i2c_all b hb
  simp only [i2cF, Bool.and_eq_true] at h
  exact ⟨h.1, runSys_fixpoint _ _ _ (sysEq_eq h.2)⟩

end ProtoWeave
