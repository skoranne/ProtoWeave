/- SPI mode-0 controller (programs/spi_ctrl.pws, CPOL = CPHA = 0), every byte out and in. -/
import ProtoWeave.Proofs.Basic
namespace ProtoWeave

-- ============================================================================================ SPI mode 0 (spi_ctrl)

/-- The target's byte paired with each controller byte: `m = b xor 0xA5` runs through all 256 values as `b` does. -/
def spiPartner (b : Nat) : Nat := b ^^^ 0xA5

def spiF (b : Nat) : Bool :=
  let r := spiRun spiMode0 60 b (spiPartner b)
  spiMode0Ok r.1 r.2.sm b (spiPartner b) && sysEq (sysStep spiMode0 spiTarget r.2) r.2
-- spi: 16 kernel-checked chunks of 16 bytes
theorem spi_c0 : chunk spiF 0 = true := by decide +kernel
theorem spi_c1 : chunk spiF 16 = true := by decide +kernel
theorem spi_c2 : chunk spiF 32 = true := by decide +kernel
theorem spi_c3 : chunk spiF 48 = true := by decide +kernel
theorem spi_c4 : chunk spiF 64 = true := by decide +kernel
theorem spi_c5 : chunk spiF 80 = true := by decide +kernel
theorem spi_c6 : chunk spiF 96 = true := by decide +kernel
theorem spi_c7 : chunk spiF 112 = true := by decide +kernel
theorem spi_c8 : chunk spiF 128 = true := by decide +kernel
theorem spi_c9 : chunk spiF 144 = true := by decide +kernel
theorem spi_c10 : chunk spiF 160 = true := by decide +kernel
theorem spi_c11 : chunk spiF 176 = true := by decide +kernel
theorem spi_c12 : chunk spiF 192 = true := by decide +kernel
theorem spi_c13 : chunk spiF 208 = true := by decide +kernel
theorem spi_c14 : chunk spiF 224 = true := by decide +kernel
theorem spi_c15 : chunk spiF 240 = true := by decide +kernel
theorem spi_all : ∀ b, b < 256 → spiF b = true :=
  all256 spiF fun k => match k with
    | 0 => fun _ => spi_c0
    | 1 => fun _ => spi_c1
    | 2 => fun _ => spi_c2
    | 3 => fun _ => spi_c3
    | 4 => fun _ => spi_c4
    | 5 => fun _ => spi_c5
    | 6 => fun _ => spi_c6
    | 7 => fun _ => spi_c7
    | 8 => fun _ => spi_c8
    | 9 => fun _ => spi_c9
    | 10 => fun _ => spi_c10
    | 11 => fun _ => spi_c11
    | 12 => fun _ => spi_c12
    | 13 => fun _ => spi_c13
    | 14 => fun _ => spi_c14
    | 15 => fun _ => spi_c15
    | _ + 16 => fun hk => absurd hk (by omega)

/-- **SPI mode 0 controller**, one-byte transaction, every byte sent and every byte received: CS frames the
transfer, SCK idles low, 8 rising edges, MOSI changes only while SCK is low, MOSI at the rising edges is `b` MSB
first, the controller pushes the target's byte; afterwards the system is at a fixed point (CS high forever). -/
theorem spi_mode0_transaction (b : Nat) (hb : b < 256) :
    let r := spiRun spiMode0 60 b (spiPartner b)
    spiMode0Ok r.1 r.2.sm b (spiPartner b) = true ∧
    ∀ n, runSys spiMode0 spiTarget n r.2 = (List.replicate n (obsOf spiMode0 spiTarget r.2), r.2) := by
  have h := spi_all b hb
  simp only [spiF, Bool.and_eq_true] at h
  exact ⟨h.1, runSys_fixpoint _ _ _ (sysEq_eq h.2)⟩

end ProtoWeave
