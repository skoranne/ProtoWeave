# Coprocessor: vector multiply-accumulate mod 2^32

One engine sits beside the state-machine ring (`jx/pw_cop.jl`, compiled into `src/pw_core.v` with the rest of the
core). It works on 32-bit words in the program SRAM, in the quarters of stopped state machines, like the fast lane
does, and uses only the SRAM fetch slots that the lane, the host and the learned protocol engine leave free:

- Each stopped quarter gives one SRAM access every 4 clocks.
- Every SRAM request comes from the engine's registers, so nothing new sits in front of the SRAM in the same clock.
- The memory BIST shares its input of the SRAM multiplexer; the two never run together.

Up to version 4.6 a second engine sat here, for FIX tag=value messages. It was removed in 4.7: it was fixed-function
logic for one message format, 15 % of the flip-flops and 18 % of the synthesized cell area, on a chip whose point is that protocols are software. Its
registers (`0x496`-`0x49F`) read 0 and ignore writes.

## What it computes

```
acc[j] = acc[j] + w * src[j]        (or acc[j] = w * src[j] on the first vector)     j = 0 .. n-1,  mod 2^32
```

`src` and `acc` are vectors of up to 512 words in the SRAM, `w` is a 32-bit weight.

## What it is for: the linear part of an LWE scheme

An LWE ciphertext under a secret key s is (a_0 .. a_{n-1}, b = <a, s> + e + Δ·m) mod q. With q = 2^32 the operation
above is homomorphic for the linear operations:

- adding ciphertexts adds the plaintexts;
- multiplying a ciphertext by a plaintext weight w multiplies the plaintext by w.

So the chip can form sums and weighted sums of values it cannot read; only the client, who holds s, can decrypt the
result.

**What it does not do.**

- It does not multiply two ciphertexts. That needs relinearisation or bootstrapping keys of megabytes (BFV, CKKS,
  TFHE), and the SRAM is 4 KB. This is additively (linearly) homomorphic arithmetic, not fully homomorphic encryption.
- It authenticates nothing. "Multiply-accumulate" is the arithmetic; there is no message authentication code and no
  check that the host supplied honest inputs.
- A weight written by the host is visible on the SPI bus.
- **No security level is claimed.** Security depends on the parameters the client picks (n, the noise, the secret's
  distribution), and no lattice-estimator run for any parameter set is in this repository. The n = 511, σ = 2^19.5
  test shows that parameters of that size run; it leaves 4 bits of plaintext over three ciphertexts. The n = 255
  test (σ ≈ 23, t = 256) checks the function only.

**The noise budget.** The engine is exact mod 2^32. A weighted sum with weights w_i multiplies the noise by about
||w||₂; decryption is correct while that noise stays below Δ/2 = q/(2t).

## Hardware

| | |
|---|---|
| Multiplier | shift-add, 2 bits a clock: 16 clocks a word, overlapped with the SRAM reads |
| SRAM accesses per word | 3 (read src, read acc, write acc) |
| Speed with the quarters' state machines stopped | 24 clocks a word in the golden model. n = 511 takes about 12k clocks |
| Size | 512-word vectors (n = 511) fit when src and acc each take two quarters, which means all four state machines stopped |

## Registers (global, `0x480 + r`)

| r | addr | name | fields |
|---|---|---|---|
| 19 | 0x493 | HEA | [9:0] accumulator start word, [25:16] source start word |
| 20 | 0x494 | HEW | weight (two's complement, mod 2^32) |
| 21 | 0x495 | HEC | write: [10:0] words (n + 1 for a ciphertext), [30] first vector (acc = w·src), [31] start; read: [10:0] words left, [16] busy, [17] done |
| 22-31 | 0x496-0x49F | reserved | read 0, writes ignored (the FIX engine of 4.6) |

## Host procedure

1. Stop the state machines whose quarters hold the vectors.
2. Write vector k to the source quarter(s) (IMEM addresses).
3. Write HEA and HEW.
4. Write HEC with start (and "first" for k = 1). Wait for done.
5. Repeat steps 2-4 for each vector.
6. Read the accumulator.

`tools/pwcop.py` has an LWE client for experiments: key generation, encryption and decryption.

## Verification

`jx/test_cop.jl` runs through the bit-level SPI host port and is included in `jx/test_protocols.jl`, so
`jx/trace_equiv.jl` replays it on the Verilog too (21 checks):

- **n = 255:** 4 ciphertexts with weights (1, −2, 5, 3). The result is exact mod 2^32 against a Julia reference and
  decrypts to Σ w·m mod 256.
- **n = 511:** over all four quarters with σ = 2^19.5. It decrypts to the weighted sum mod 16.
- **Reserved registers:** `0x496`-`0x49F` read 0 after being written with all ones, and the write does not reach the
  coprocessor.

Not covered: the coprocessor has no test at the top level (cocotb) or at gate level; it is exercised in the golden
model and in the RTL trace replay only.
