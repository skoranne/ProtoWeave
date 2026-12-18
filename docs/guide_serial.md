# Adding a protocol with the protocol compiler: LIN, DMX512, MIDI, 1-Wire

The silicon is frozen. This chapter shows how four serial protocol families were added after tape-out, in software
only. Each family is a protocol-compiler generator. A spec row selects it, the compiler turns it into state-machine
programs and a chip image, and a golden-model test checks it against an independent peer. Use the chapter as a
worked example for your own protocols.

| family | protocol names | SMs | file |
|---|---|---|---|
| LIN 2.x commander / responder | `lin` | 2 | `jx/pwc/protocols_serial2.jl` |
| DMX512 (ANSI E1.11) | `dmx_tx`, `dmx_rx` | 1 each | same |
| MIDI 1.0 | `midi_rx`, `midi_tx`, `midi` | 1, 1, 2 | same |
| 1-Wire master (standard + overdrive) | `onewire` | 1 | same |

The other files:
- `jx/pwc/host_serial2.jl` and `tools/pwserial2.py`: the host codecs, in Julia and Python.
- `jx/peers_serial2.jl`: the peers.
- `jx/test_serial2.jl`: the tests.
- `examples/protocols/serial2.{json,md}` and `lin_midi.md`: the example specs.

## 1. The spec rows

```
clock_hz = 50M

| name    | protocol | sm | pins     | params                              |
|---------|----------|----|----------|-------------------------------------|
| bus     | lin      |    | bus=uio0 | baud=19200 respond_id=33 trigger=v7 |
| dmx     | dmx_tx   |    | tx=uo1   | break_us=176 mab_us=12              |
| sensors | onewire  |    | bus=uio3 |                                     |
```

`julia --project=<env> jx/pwc/pwc.jl examples/protocols/serial2.md -o out/` writes `image.json`, `report.md` and the
generated `.pws` programs. The LIN node uses SM0 and SM1, DMX uses SM2 and 1-Wire uses SM3. `lin_midi.md` puts a
LIN commander (wired to a transceiver through `tx=uo3 rx=ui2`) next to MIDI in and out.

Pins:
- **Open-drain buses.** LIN `bus=` and 1-Wire `bus=` must be uio pins. The generator emits `.od`, so writing 0
  pulls the line low and writing 1 releases it. Each open-drain bus needs an external pull-up, or a LIN PHY.
- **External transceiver.** LIN can use `tx=`/`rx=` instead, for a transceiver such as the TJA1021.
- **Other outputs and inputs.** DMX `tx` and MIDI `tx` can be any output: an RS-485 driver, or a MIDI current-loop
  driver. `rx` can be any input.

## 2. The generator, walked through: LIN

A LIN frame consists of:
- a break: at least 13 dominant bits;
- a break delimiter: at least 1 recessive bit;
- the sync byte 0x55;
- the protected identifier (PID): `ID[5:0]` with the parity bits P0 = ID0^ID1^ID2^ID4 and P1 = !(ID1^ID3^ID4^ID5);
- 1-8 data bytes;
- the checksum: an inverted 8-bit sum with end-around carry. The classic checksum covers the data. The enhanced
  checksum (LIN 2.x) covers the PID and the data, except for the diagnostic IDs 60-63.

**What goes where.** The deciding question for every family was: what must happen faster than the host can react?
- **On the chip, for LIN:** the bit timing, the break, the read-back, and the responder's decision to answer. A
  responder has to start its response right after the PID; the host is an SPI round trip away.
- **On the host:** the PID parity and the checksum. They are table-free arithmetic, so the host computes them and
  pushes finished bytes.
- **The parity check.** The responder still rejects a PID with bad parity without host help. The receiver compares
  the whole received byte, parity bits included, with the PID that the compiler computed from `respond_id`.

**Two state machines.** A transmitter and a receiver share the pin (or tx/rx). They talk through a virtual pin, the
trigger. The receiver also reads the bus back, so the host sees every byte on the bus, its own included. That covers
both the commander's "read the slave's response" and bit-error checking.

**FIFO formats** (they are part of the generator's contract, in the `@protocol` doc string):

```
TX: [7:0] byte, bit 8 = send a break + delimiter first, bit 9 = wait for the trigger first
RX: [7:0] byte; 0x100 = break (frame start); 0x200 | byte = framing error
```

A commander header is two words, `[0x155, PID]`. A responder pre-loads `[0x200 | d0, d1, ..., checksum]`. The first
word sits in the transmitter's OSR, waiting on the trigger. The other four fit in the 4-word FIFO, so a response of
up to 4 data bytes is fully autonomous. Longer ones need the host to keep refilling the FIFO, which it has 4 byte
times (about 2 ms at 19200 baud) to do.

### Tick counting

Use 16 ticks per bit for both state machines, so they share one divider: `divider(c, "baud", baud, 16)`. The SM tick
is `4 * clkdiv` clocks (the barrel), and `divider` does that arithmetic. At 50 MHz and 19200 baud, clkdiv is
40.6914 and the rate error is -0.003 %.

The transmitter. `t0` is the start bit; every path through a byte must take exactly 160 ticks.

```
next:   pull block              ; s9    stop bit, ticks 9..16 are these 8 instructions
        mov x, osr              ; s10
        shr x, 8                ; s11   x = flags
        tst x, 2                ; s12   (nop when there is no respond_id: same length)
        jmp z, nowait           ; s13
nowait: tst x, 1                ; s14
        jmp z, byte             ; s15
        ...break / delimiter...
byte:   set x, 7                ; s16
        set pins, 0 [15]        ; t0    start bit
bit:    out pins, 1 [14]        ; t16 + 16k
        jmp x--, bit            ;       15 + 1 = 16 ticks per data bit
        set pins, 1 [7]         ; t144  stop bit ticks 1..8, then wrap to `next`
```

The no-flag path from the start of the stop bit to the next start bit is `[7]` plus 8 instructions: 16 ticks, one
stop bit. So bytes go back to back, with an inter-byte space of 0.

- **The break** is `wait_after!(p, "set pins, 0", 16B)`. The helper emits the instruction plus a `set z` /
  `jmp z--` loop with the remainder in the delays, totalling exactly `16B` ticks. The delay field is only 5 bits, so
  anything over 32 ticks needs a loop.
- **The delimiter** is `16D - 1` ticks plus the `set x, 7` that follows it.

The receiver. `t0` is the tick on which `wait 0 pin 0` sees the start edge.

```
start:  wait 0 pin 0            ; t0
        set x, 7 [22]           ; t1    -> t24 = centre of data bit 0 (1.5 bits)
bit:    in pins, 1              ; t24 + 16k
        jmp x--, bit [14]
        jmp pin, good           ; t152  centre of the stop bit
        mov x, isr              ; t153  stop bit dominant ...
        jmp !x, zero            ; t154  ... and data all 0: a break?
zero:   set y, K                ; t155  K = 16*threshold - 156 - 2
        wait 1 pin 0 timeout    ; t156 .. t156+K: Y counts down while stalled; C = still dominant
        jmp nc, ferr            ;       recessive too early: a framing error (0x200 | byte)
        ...push 0x100, set z, 2 (byte 0 = sync, byte 1 = PID), wait for the delimiter...
good:   in null, 8              ; t153  byte to [7:0]
        mov x, isr              ; t154
        push block              ; t155
        sub z, 1                ; t156  Z flag on the second byte after the break
        jmp nz, start           ; t157  -> wait 0 at t158 (the next start edge is >= t160)
        cmp x, PID              ; t158  the whole byte, parity bits included
        jmp nz, start
        setp TRIG, 1            ; t160  ours: release the transmitter
```

`wait ... timeout` measures the break. `Y` decrements once per stalled tick, and when it reaches 0 with the pin
still low, `C` is set and the instruction completes. The break threshold therefore costs one instruction rather than
a counting loop.

### Pitfalls I hit (and what the tests caught)

1. **A `wait 1` in the fast path loses sync.** My first receivers started every byte with `wait 1 pin 0; wait 0 pin
   0` ("wait for idle, then for the edge"). At t156 the stop bit of a sender 1 % fast has already ended. `wait 1`
   then stalls through the next start bit and wakes on a data bit, and `wait 0` syncs to the middle of the byte. The
   MIDI receiver test at +1 % rate error caught this. The fix: the good path goes straight back to `wait 0`, and
   only the framing-error and break paths go through `idle: wait 1 pin 0`.
2. **An exact threshold is not detected.** The start edge is seen up to one tick (plus the 2-flop synchroniser) late.
   A timeout that ends exactly at 88 us therefore misses an 88 us DMX break. The DMX RX test with an 88 us break
   caught it. The last timeout check is now 2 ticks before the threshold, in DMX and in LIN.
3. **A fractional divider moves edges by one clock.** At clkdiv 3.125 the tick alternates between 12 and 13 clocks.
   The 1-Wire overdrive write-0 low (7.5 us nominal) measured 7.44 us, below the 7.5 us minimum. Any interval that
   sits on a data-sheet minimum now has a margin: reset 485 us, write-0 61 us, overdrive reset 71 us, overdrive
   write-1 1.25 us, overdrive write-0 8 us. The slot lengths stay the AN126 values.
4. **Peers sharing an open-drain line.** The simulator's `drive_uio!` keeps one pull-down bit per pin, so when one
   1-Wire slave released the line it also released the other slave's pull. The first SEARCH ROM test with two
   devices failed this way. `od_pull!` in `peers_serial2.jl` keeps the set of peers that are pulling each pin.
5. **Host round trips are not time slots.** A 1-Wire write command has no RX result, so "the host got all its
   results" does not mean the write slots have run. Tests that look at the line or at peer state after a write
   command run the simulation on until the slots are done.
6. **A peer's own presence pulse looks like the end of a reset.** The peer measured the low from the master's reset
   edge to its own presence pulse's rising edge (about 630 us), decided that was another reset, and reset itself.
   The fix: ignore rising edges inside its own presence window.

## 3. The other three

### DMX512 (`dmx_tx`, `dmx_rx`)

**TX format and timing.**
- **Encoding.** 8N2 at 250 kbaud, 8 ticks per bit (clkdiv 6.25 at 50 MHz, a whole number of clocks per bit).
- **Packet format.** The host sends `n` (start code plus slots, 1-513), then the bytes two per FIFO word, by
  autopull. A 512-slot packet is 258 words.
- **Bit loop.** `mov pins, y [5]; shr y, 1; jmp z--, bit` is 8 ticks per bit.
- **Next byte.** The next byte is fetched with `out y, 8` during the stop bits. If the host is late, the stall
  lengthens the mark between slots, which E1.11 allows, and never stretches a start bit.
- **Break and MAB.** Both come from `wait_after!`. The defaults are 176 us and 12 us; `break_us >= 88` and
  `mab_us >= 8` are enforced. They are counted in whole ticks of 0.5 us, rounded up.

**RX.** 16 ticks per bit. A dominant stop bit with all-zero data starts the `wait 1 pin 0 timeout` measurement: still
low after `break_us` (default 88) is a break (0x100), shorter is a framing error (0x200 | byte). The start code is
the first byte after 0x100. `PWC.dmx_packets` splits the RX words into packets.

### MIDI (`midi_rx`, `midi_tx`, `midi`)

**The split.** The wire is 8N1 at 31250 baud. MIDI framing needs a table of message lengths, running-status state,
and real-time bytes that may appear anywhere, even inside a message or a SysEx. All of that would have to run
between the stop-bit sample and the next start edge, which is 8 ticks away at 16 ticks per bit. That does not fit.

So the framing is on the host:
- **`PWC.MidiParser` / `midi_feed!` and `tools/pwserial2.py MidiParser`** implement the MIDI 1.0 rules:
  - running status for channel messages;
  - system common messages cancel running status;
  - real-time bytes (F8-FF) are delivered at once without disturbing the message in progress;
  - SysEx is collected from F0 to F7 or to the next status byte;
  - data bytes without a status are counted as stray.
- **`PWC.midi_bytes(msgs; running_status=true)`** encodes messages with running status.
- **The SM side** does the timing, framing errors (dropped, with an optional sticky virtual-pin flag), and an
  optional in-SM filter of up to two real-time bytes (`drop=254` for active sensing, or `drop=248,254`).
  `midi_tx` is `uart_tx` at 31250 8N1.

### 1-Wire (`onewire`)

**Ticks.** One SM, 0.25 us ticks (`tick_hz=4M`, clkdiv 3.125 at 50 MHz). Every AN126 interval is then a whole number
of ticks, at both speeds.

**Commands.** One FIFO word per command:
- `0x8000` is a reset / presence pulse. RX: 1 if a device answered, 0 if not.
- Otherwise the word is 1-8 time slots: `[7:0]` the bits LSB first (a 1 is a write-1 or read slot), `[10:8]` slots
  minus 1, bit 11 return the sampled bits (in `[15:16-n]`), bit 12 overdrive timing.

**Slot timing.** Every slot has the same length on both paths:
- **Write 1 / read:** low for A, release, sample at A + E, and the rest of the slot.
- **Write 0:** low until C, release, and the rest of the slot.

Both paths end in `shr y, 1; jmp x--, slot` at the same tick, S - 2 and S - 1. The sampled bit is taken on both
paths, so a write-0 slot reads back 0.

**Host side.** `PWC.ow_crc8` is the Dallas CRC-8 (x^8 + x^5 + x^4 + 1, reflected, 0x8C). `PWC.ow_search` runs
SEARCH ROM (AN187): per bit, a two-slot read for the bit and its complement, then a one-slot write of the direction.
It takes `touch(cmds)`, so the same code works on the golden model and on a chip.

## 4. Peers, written from the specifications

`jx/peers_serial2.jl` does not look at the generated programs. Each peer has its own parity, checksum and CRC code,
and the tests check the host codecs against them.

| peer | from | what it does |
|---|---|---|
| `LinNode` | LIN 2.2A | receives frames: a break is dominant for >= 11 bits; bytes are UART 8N1 sampled at the bit centres. It measures the break and delimiter lengths and the byte start times, answers the IDs in its table (classic, enhanced, or a deliberately corrupt checksum), and sends headers with any raw PID byte (for bad parity) and dominant pulses of any length. Open drain or TXD/RXD. |
| `dmx_analyze` | E1.11 | decodes a pin log: break and MAB lengths, bytes (8N2, both stop bits checked), the inter-slot marks, and the largest deviation of any edge from the 4 us grid of its character |
| `DmxSource` | E1.11 | sends packets with any break / MAB / inter-slot time and bit-rate error |
| `GUartTx` / `GUartRx` | (peers_generic.jl) | the MIDI wire format |
| `OwSlave` | DS18B20 data sheet, AN126 | a DS18B20-like device: reset (>= 400 us), presence (30 us after, 120 us long), samples at 30 us, holds a 0 for 30 us. It supports READ / MATCH / SKIP / SEARCH ROM and OVERDRIVE SKIP (then overdrive timing), READ SCRATCHPAD (with CRC) and CONVERT T (read slots give 0 while converting). |

## 5. The tests (`jx/test_serial2.jl`, 787 checks)

| test | what it checks |
|---|---|
| LIN PID / checksums | `PWC.lin_pid` and `lin_checksum` against the peer for all 64 IDs and 200 random frames; the LIN 2.2A table values |
| LIN commander publishes (open drain), 3 frames | break 13.0 bits, delimiter 1.0 bit, bytes 10 bits apart; the peer verifies PID and checksum (enhanced, classic, diagnostic 0x3C classic); the chip's read-back decodes; no contention |
| LIN commander requests, 3 cases | the peer answers with an enhanced checksum, a classic one, and a corrupt one; the host sees the corrupt checksum |
| LIN responder (ID 0x21) | no answer to bad P1 parity or to another ID, then an answer; response space < 1.5 bits; TFrame within 1.4 x nominal; a second response pre-loaded later is sent at the next match |
| LIN break detection | dominant 9 bits -> byte 0x00; 10 -> framing error; 11, 11.5, 13, 20 -> break |
| LIN with a transceiver at -1.5 %, 0, +1.5 % | 8-byte diagnostic response (ID 0x3D, classic) at 10417 baud |
| DMX TX timing, 3 settings | break / MAB exactly as set (176 / 12, 100 / 8, 88 / 16 us), edges on the 4 us grid within 0 ns, stop bits, two packets of 25 and 4 bytes |
| DMX 512 slots | chip TX -> chip RX on another SM, all 512 slots, plus the analyser; packet 22.78 ms |
| DMX RX, 3 settings | break 88 / 176 / 120 us, MAB 8 / 12 / 50 us, inter-slot 0 / 20 / 3 us, rate 0 / +2 % / -2 % |
| DMX RX framing | a 60 us low is a framing error, not a break; break_us < 88 and mab_us < 8 are rejected |
| MIDI parser | running status, a timing clock inside a message, program change running status, SysEx with real time inside, stray data, system common cancelling running status, SysEx ended by a status byte; encoder round trip |
| MIDI RX, -1 %, 0, +1 % | back-to-back bytes, active sensing dropped in the SM, a framing error dropped and flagged, messages decoded |
| MIDI TX | 8 messages, running status: 20 bytes on the wire, decoded back to the messages |
| 1-Wire CRC-8 | the Maxim AN27 example; 100 random vectors against the peer's shift-register CRC |
| 1-Wire READ ROM | presence, 64-bit ROM, CRC checked on the host |
| 1-Wire no device | no presence; read slots read 1s |
| 1-Wire, two devices | SEARCH ROM finds both; MATCH ROM + READ SCRATCHPAD (CRC good, -10.125 C); CONVERT T on one device, polled with read slots |
| 1-Wire timing | reset 485 us, write-1 low 6.0 us, write-0 low 61 us, 70 us slots, on a pin monitor |
| 1-Wire overdrive | OVERDRIVE SKIP ROM, then an overdrive reset (71 us), READ ROM at overdrive speed (10 us slots, 1.25 / 8 us lows), CRC good |
| example specs | `serial2.json` and `serial2.md` give the same image; `lin_midi.md` compiles |
| rates at other clocks | every family at 10-66 MHz, within its tolerance wherever it fits (below) |

### Measured (50 MHz, golden model)

| what | measured | requirement |
|---|---|---|
| LIN break / delimiter | 13.0 bits / 1.0 bit | >= 13 / >= 1 |
| LIN bit rate | 19199.4 baud (-0.003 %) | commander +-0.5 % |
| DMX break / MAB | 176.0 / 12.0 us (as set; 88 / 8 minimum accepted) | >= 92 / >= 12 (E1.11 TX), >= 88 / >= 8 (RX) |
| DMX bit time | 4.000 us, every edge within 0 ns of the grid | 4 us +-2 % |
| DMX 512-slot packet | 22.78 ms, inter-slot mark 0 us | |
| MIDI bit rate | 31250 baud (0 %) | +-1 % |
| 1-Wire reset / write-1 / write-0 / slot | 485 / 6.0 / 61.0 / 70.0 us (+-1 clock) | >= 480 / 1-15 / 60-120 / 60-120 |
| 1-Wire overdrive reset / write-1 / write-0 / slot | 71 / 1.25 / 8.0 / 10 us | 48-80 / 1-2 / 7.5-10 / 6-16 |

### Rates at other clocks

| clock | LIN 19200 | DMX TX | DMX RX | MIDI | 1-Wire |
|---|---|---|---|---|---|
| 10, 12 MHz | 0.016 %, 0 % | 0 % | does not fit (clkdiv < 1) | 0 % | does not fit (needs 16 MHz for 0.25 us ticks) |
| 16-66 MHz | <= 0.01 % | 0 % | 0 % | 0 % | 0 % |

The compiler rejects a clock that does not fit with an error naming the channel, rather than producing a bad image.

## 6. What is not covered

- **LIN.**
  - No auto-baud: a responder does not re-time itself on the sync field. The chip runs from a crystal, and the
    tests show responses at +-1.5 % being received.
  - No bit-error abort while transmitting: the host compares its read-back bytes instead.
  - No sleep / wake-up pulse generation, although a dominant pulse can be sent as a 0x00 byte.
  - A responder answers one ID per channel.
  - The frame length is not known on the chip: the host passes `n` to `lin_check`.
- **DMX.**
  - The receiver does not check the MAB length or a minimum inter-break time.
  - At 512 slots the host must read one RX word per 44 us (a 4-word FIFO). That is about a quarter of the SPI port's
    capacity (a 32-bit read at SCK = clk/16 takes about 10 us); the 512-slot test does it while also feeding the TX.
  - No RDM (E1.20).
- **MIDI.** Running status and message framing are on the host, as described in section 3.
- **1-Wire.**
  - No strong pull-up for parasite-powered devices (a push-pull high during conversion).
  - The overdrive slave model is generic: the DS18B20 itself has no overdrive.
- **SWD and PS/2** were not attempted.

## 7. Checklist, as applied

1. Count the ticks on every path (the comments in the generated `.pws` carry them).
2. Write the peer from the specification, then test the corners: rate error, every mode, bad parity / checksum /
   framing, thresholds just below and above the limit, and two devices on one wire.
3. Put on the host only what the chip cannot do in the time available, and document the split in the generator's
   doc string. The doc string is what `pwc.jl --list` prints.
4. Run `jx/test_serial2.jl`, `jx/test_compiler.jl` and `jx/test_protocols.jl`.
