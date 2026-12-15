/-
Theorems about the real program binaries (ProtoWeave/Programs.lean, generated from programs/*.pws by tools/pwasm.py)
running on the state-machine semantics of ProtoWeave/ISA.lean.

Finite properties ("for every byte") are proved by evaluating a Bool check over all cases in the Lean kernel
(`decide +kernel`): the proof term is checked by the kernel, no compiled code is trusted (no `native_decide`
anywhere). The 256 cases of each property are split into 16 chunks of 16, one theorem each, so that the kernel's
evaluation cache stays small and the chunks can be checked in parallel; `all256` glues them together. Unbounded properties
("forever after") follow from a fixed-point lemma proved by induction.
-/
import ProtoWeave.Proofs.Basic
import ProtoWeave.Proofs.Uart
import ProtoWeave.Proofs.UartTwo
import ProtoWeave.Proofs.Spi
import ProtoWeave.Proofs.I2c
