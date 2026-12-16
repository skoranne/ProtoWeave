# Coprocessors: encrypted arithmetic (linear HE) and FIX

Two engines sit beside the state-machine ring (`jx/pw_cop.jl`, compiled into `src/pw_core.v` with the rest of
the core). Both work on 32-bit words in the program SRAM, in the quarters of stopped state machines, like the fast
lane does. They use only the SRAM fetch slots that the lane and the host leave free:

- Each stopped quarter gives one SRAM access every 4 clocks.
- The FIX engine has priority over the HE engine.
- Every SRAM request comes from the engines' registers, so nothing new sits in front of the SRAM in the same clock.

## Linear homomorphic encryption (HE)

**What it computes.** The HE engine does a vector multiply-accumulate modulo 2^32:

```
acc[j] = acc[j] + w * src[j]        (or acc[j] = w * src[j] on the first ciphertext)     j = 0 .. n-1
```

**Why that is encryption-friendly.** An LWE ciphertext under a secret key s is
(a_0 .. a_{n-1}, b = <a, s> + e + Δ·m) mod q. With q = 2^32, the MAC above is homomorphic:

- adding ciphertexts adds the plaintexts;
- multiplying a ciphertext by a plaintext weight w multiplies the plaintext by w.

So the chip can compute these on data it cannot read:

- encrypted sums and weighted sums;
- running positions and exposures;
- the numerator of a VWAP;
- a linear score with public or chip-held weights.

Only the client, who holds s, can decrypt the result. The chip never sees the key.

**What it does not do.** It does not multiply two ciphertexts. That needs relinearisation or bootstrapping keys of
megabytes (BFV, CKKS, TFHE), and the SRAM is 4 KB. So this is *additively (linearly) homomorphic* encryption, not
fully homomorphic encryption.

### Hardware

| | |
|---|---|
| Multiplier | shift-add, 2 bits a clock: 16 clocks a word, overlapped with the SRAM reads |
| SRAM accesses per word | 3 (read src, read acc, write acc) |
| Speed with the quarters' SMs stopped | 24 clocks a word (measured). n = 511 takes about 12k clocks, 0.27 ms at 45 MHz |
| Size | 512-word vectors (n = 511) fit when src and acc each take two quarters, which means all four SMs stopped |

### Parameters and security (be careful here)

**The noise budget.** The engine is exact mod 2^32; the security comes from the parameters the client picks:

- A weighted sum with weights w_i multiplies the noise by about ||w||₂.
- Decryption is correct while that noise stays below Δ/2 = q/(2t).

**128-bit security needs the whole SRAM.** With q = 2^32 and a ternary secret, 128-bit security needs about one of:

- n ≈ 1200 or more with small noise (σ ≈ 3.2);
- n = 512 with large noise, σ ≈ 2^19.5. These are rough estimates from the HE-standard tables; run the lattice
  estimator before relying on them.

The engine supports n = 511 when src and acc each take two quarters. At σ = 2^19.5 that leaves a few bits of
plaintext: the test uses t = 16 and three ciphertexts with weights (1, 1, −1).

**Test parameters, not security parameters.** The n = 255 test (σ ≈ 23, t = 256) checks the function only; it is
not secure.

**What the client must provide.** Randomness and key handling are the client's job. The chip gives integrity of the
arithmetic, not confidentiality of the weights: a weight written by the host is visible on the SPI bus.

### Registers (global, `0x480 + r`)

| r | addr | name | fields |
|---|---|---|---|
| 19 | 0x493 | HEA | [9:0] accumulator start word, [25:16] source start word |
| 20 | 0x494 | HEW | weight (two's complement, mod 2^32) |
| 21 | 0x495 | HEC | write: [10:0] words (n + 1 for a ciphertext), [30] first ciphertext (acc = w·src), [31] start; read: [10:0] words left, [16] busy, [17] done |

### Host procedure

1. Stop the SMs whose quarters hold the vectors.
2. Write ciphertext k to the source quarter(s) (IMEM addresses).
3. Write HEA and HEW.
4. Write HEC with start (and "first" for k = 1). Wait for done.
5. Repeat steps 2–4 for each ciphertext.
6. Read the accumulator and send it to the key holder.

`tools/pwcop.py` has the client side: key generation, encryption and decryption.

## FIX engine

**Wire format.** FIX tag=value messages: `8=FIX.4.4|9=<body length>|35=<MsgType>|...|10=<checksum>|`, where `|` is
SOH (0x01). The body length counts the bytes after the BodyLength field up to "10=". The checksum is the sum of
every byte before "10=", mod 256, written as three digits.

**Transport.** FIX normally runs over TCP, and the chip has no TCP stack. The engine works on message buffers:

- frames received by the fast lane, for example from a TCP bridge or an FPGA/MCU next to the chip;
- buffers the host writes.

The lane can also send its output. Bytes sit in words LSB first, as the lane stores them.

### Parse (FCTL bit 31, or by itself at the end of each lane frame with FCTL bit 16)

One byte a clock (4 per word read). The engine works out:

- **CheckSum (10).** The sum of every byte up to the SOH before "10=", compared with the value sent.
- **BodyLength (9).** Compared with the real distance from after the BodyLength field to "10=".
- **MsgType (35).** Its last two characters, for example `D`, `8`, `AE`.
- **MsgSeqNum (34)**, compared with the expected inbound number FEXP:
  - equal: "seq ok", and FEXP counts up;
  - higher: "gap";
  - lower: "low" (a possible duplicate).
  - Only messages that pass both checks are compared.
- **One host-chosen tag (FCTL[15:0]):** the value's byte offset and length, its decimal value (for example
  OrderQty, Price without the decimals, a ClOrdID number), and its first 16 bytes.

### Finalize (FCTL bit 30)

**The template.** It holds the whole message except its trailer:

- a zero-padded, fixed-width BodyLength placeholder (`9=00000`);
- optionally a MsgSeqNum placeholder (`34=00000000`).

FIX integer fields may carry leading zeros, so fixed-width placeholders are valid FIX.

**What the engine does:**

1. Scans the template: the byte sum without the placeholders, and the body length in BCD.
2. Optionally appends the tag value kept by the last parse, plus SOH (FCTL bit 19). For example a Heartbeat
   template ending in `112=` gets the TestReqID.
3. Writes the BodyLength and MsgSeqNum digits. The outbound MsgSeqNum is a BCD counter (FTXSEQ) that counts up after
   each message.
4. Appends `10=ddd` and SOH.
5. If FCTL bit 18 is set, the lane sends the result: template length + 7 (+ value length + 1) bytes from the
   template start.

The output is in place, at the template address.

### Auto-reply (FCTL bit 17)

A parsed message triggers the reply when all of these hold:
- it is complete;
- its body length and checksum are correct;
- its MsgType equals FAUTO.

The engine then finalizes the template with the kept value and, with bit 18, sends it. Example: a TestRequest
(`35=1`, `112=TEST-42`) arrives on the lane, and a Heartbeat (`35=0`, `112=TEST-42`, next MsgSeqNum, correct
length and checksum) goes out on the lane with no host or SM involvement.

**What the host still does:**
- SendingTime (52) is part of the template, so the host refreshes it.
- Logon, resend and gap fill are the host's.
- A TestReqID longer than 16 bytes sets "value too long" and suppresses the auto-reply.

### Registers

| r | addr | name | fields |
|---|---|---|---|
| 22 | 0x496 | FBUF | [9:0] receive buffer start word, [27:16] its length in bytes (auto-parse takes the lane's received length instead) |
| 23 | 0x497 | FCTL | [15:0] tag to extract, [16] parse each lane frame, [17] auto-reply, [18] the lane sends finalized messages, [19] finalize appends the kept value; write [30] finalize, [31] parse |
| 24 | 0x498 | FTPL | [9:0] template start word, [27:16] template length (bytes, without the trailer) |
| 25 | 0x499 | FAUTO | MsgType that triggers the auto-reply (`"1"` = 0x31, `"AE"` = 0x4145) |
| 26 | 0x49A | FSTAT | [0] busy, [1] done, [2] complete (10= seen), [3] body length ok, [4] checksum ok, [5] seq ok, [6] seq gap, [7] seq low, [8] tag found, [9] auto-reply sent, [10] value too long, [31:16] MsgType |
| 27 | 0x49B | FSEQ | parsed MsgSeqNum |
| 28 | 0x49C | FEXP | expected inbound MsgSeqNum (r/w) |
| 29 | 0x49D | FTXSEQ | outbound MsgSeqNum, BCD (r/w; reset 1) |
| 30 | 0x49E | FTAGV | extracted tag: [11:0] value offset (bytes from the buffer start), [23:16] length |
| 31 | 0x49F | FTAGN | extracted tag: decimal value |

## Verification

**Golden model.** `jx/test_cop.jl` runs through the bit-level SPI host port, and is included in
`jx/test_protocols.jl`, so `jx/trace_equiv.jl` replays it on the Verilog too:

- **HE, n = 255:** 4 ciphertexts with weights (1, −2, 5, 3). The result is exact mod 2^32 against a Julia reference
  and decrypts to Σ w·m mod 256.
- **HE, n = 511:** over all four quarters with σ = 2^19.5. It decrypts to the weighted sum mod 16.
- **FIX parse:** NewOrderSingle (`35=D`, OrderQty 1500 extracted). Also checked: a sequence gap, a low sequence
  number, a bad checksum, a bad body length, and a two-character MsgType (`AE`).
- **FIX finalize:** a Heartbeat template twice (MsgSeqNum 00001299, then 00001300). Each output passes an independent
  FIX checker.
- **Auto-reply on the lane:** a TestRequest arrives as NRZ at 8 clocks a bit. The Heartbeat sent back on the lane
  decodes to a valid message with `112=TEST-42` and MsgSeqNum 00000001.
