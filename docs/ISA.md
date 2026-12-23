# ProtoWeave instruction set

Every instruction is 32 bits wide and executes in one SM tick (`clk / clkdiv`) plus `delay` idle ticks.

```
 31     27 26  25     21 20    16 15                               0
+---------+--+----------+--------+----------------------------------+
|   op    |SE| side val | delay  |            operands              |
+---------+--+----------+--------+----------------------------------+
```

- `SE`/side value: when SE is set, the side-set pins (PINCTRL side_base/side_count) take the side value in the same
  tick. Side-set wins over the instruction's own pin write. With `.sideset ... pindirs` it drives directions instead.
- `delay` (0-31): idle ticks after the instruction. A stalled instruction (blocking push/pull, wait) does not count
  its delay until it completes.

| op | mnemonic | operands |
|----|----------|----------|
| 0  | `jmp [cond,] label` | cond [15:12], target [7:0] |
| 1  | `wait pol pin\|gpio idx [timeout]` | pol [15], relative-to-in_base [13], timeout [12] (counts down Y, sets C on timeout), index [4:0] |
| 2  | `in src, n [crc]` | src [15:13], also feed CRC [12], count [3:0] (0 = 16) |
| 3  | `out dst, n [crc]` | dst [15:13], CRC [12], exchange [11], count [3:0] |
| 3  | `xchg dst, n [crc]` | an `out` with bit 11 set (version 4.7): it also shifts n bits from the pins into ISR in the same step |
| 4  | `push [iffull] [block\|noblock]` | iffull [6], block [5] |
| 5  | `pull [ifempty] [block\|noblock]` | ifempty [6], block [5] |
| 6  | `mov dst, [!\|~\|::\|bswap] src` | dst [15:12], op [11:10] (none, invert, bit-reverse, byte-swap), src [3:0] |
| 7  | `set dst, imm` | dst [15:13], 13-bit immediate |
| 8  | `setp/dirp/togp pin, v` | kind [15:14] (value, direction, toggle), value [8], absolute pin [4:0] |
| 9  | `add/sub/and/or/xor/shl/shr/cmp/tst/par/ld dst, src\|imm` | aop [15:12], dst [11:10], imm flag [9], imm8 or src [7:0]; sets Z, C |
| 10 | `crc src` | feeds bit 0 of src into the CRC: src [15:13] (x, y, z, isr, osr, pins, null) |
| 11 | `halt` | stops the SM (host sees it in CTRL) |

`nop` is `mov y, y`.

## XCHG (version 4.7)

`xchg pins, n` writes n bits from OSR to the pins, as `out pins, n` does, and in the same step shifts n bits from
the input pins (from in_base) into ISR, as `in pins, n` does. The pins are read as they were before the step's own
write reaches them. There is no autopush on the input side; the input shift counter counts the bits, so
`push iffull` works. A stalled `xchg` (autopull with an empty TX FIFO) does nothing, like a stalled `out`.

It is the full-duplex step of a clocked serial bus. With side-set on the clock, a bit takes two steps:

```
bit:  xchg pins, 1 side 0     ; clock falls: next bit out; the level the target held during the last bit, in
      jmp x--, bit side 1     ; clock rises: the target samples
      in pins, 1 side 0       ; after the loop: the last bit
```

The input is sampled at the end of each bit instead of in its middle, so the target's output has a whole clock
period, less the two-clock synchroniser, to settle. `jtag_ctrl` with `fast=true` uses it: TCK up to clock / 8.
On version 4.6 bit 11 of `out` is ignored, so `xchg` there is a plain `out`. A program without `xchg` assembles to
the same words on both versions: programs written for 4.6 run unchanged on 4.7.

## Jump conditions

| code | cond | | code | cond |
|---|---|---|---|---|
| 0 | always | | 8 | `!pin` (jmp_pin low) |
| 1 | `!x` (X == 0) | | 9 | `z` (Z flag) |
| 2 | `x--` (X != 0, post-decrement) | | 10 | `nz` |
| 3 | `!y` | | 11 | `c` (carry / wait timeout) |
| 4 | `y--` | | 12 | `nc` |
| 5 | `x!=y` | | 13 | `txne` (TX FIFO not empty) |
| 6 | `pin` (EXECCTRL jmp_pin high) | | 14 | `z--` (Z register != 0, post-decrement) |
| 7 | `!osre` (OSR not empty) | | 15 | `crcok` (CRC == CRCCHK) |

## Sources and destinations

- `in`: pins (from in_base), x, y, null, z, time, isr, osr.
- `out`: pins (out_base/out_count), x, y, null, pindirs, pc, isr, z.
- `mov` dst: pins, x, y, z, isr, osr, pc, pindirs, crc, crchi, lcmd (a fast-lane command: bit 15 = transmit
  [11:0] bytes from the LTX start word; bit 14 = arm the receiver at buffer word [9:0], up to the end of that quarter).
- `mov` src: pins, x, y, z, pinshi, isr, osr, null, status, crc, time, rawpins (unsynchronised), pc, crchi,
  lstat (fast-lane status flags, LSTAT[15:0]), llen (bits in the last received frame, LSTAT[31:16]).
- `set`: pins (set_base/set_count), x, y, z, pindirs.

## Pin space

| pins | meaning |
|---|---|
| 0-7 | uio[7:0], bidirectional; per-pin open drain via ODMASK (`oe = (dir & ~od) \| (~out & od)`) |
| 8-14 | uo[6:0] |
| 15 | uo[7] = host MISO (read only for SMs) |
| 16-23 | ui[7:0] (ui[7:5] are the host port; SMs can still observe them) |
| 24-31 | virtual pins v0-v7: flags visible to all SMs and the host |

When two SMs write the same pin in one clock, the higher-numbered SM wins.

## Assembler directives (`tools/pwasm.py`)

`.program name`, `.define NAME expr` (overridden by `-D`), `.clkdiv f` (fractional), `.out base count`,
`.set base count`, `.sideset base count [pindirs]`, `.in base`, `.jmp_pin pin`,
`.shift in=left|right out=left|right autopush=n autopull=n`, `.crc poly= width= msb check= init=`, `.od mask`,
`.init_pins mask value`, `.init_dirs mask value`, `.wrap_target` / `.wrap`. Expressions accept pin names
(`uio0`, `uo3`, `ui1`, `v0`), labels (their address, e.g. `set x, ret` for a `mov pc, x` return) and
`+ - * // % << >> | & ^ ~`. The output is JSON (words, SM registers, globals) and
optionally a hex image.
