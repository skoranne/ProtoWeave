# Adding a protocol with the protocol compiler: ITCH/MoldUDP64 and OUCH/SoupBinTCP

This chapter is a worked example of adding protocols to ProtoWeave without touching the silicon. It covers two
NASDAQ protocols: a market-data feed handler (TotalView-ITCH 5.0 over MoldUDP64) and an order-entry gate (OUCH 4.2
over SoupBinTCP) with a pre-trade risk check. The steps are the checklist of
[PROTOCOL_COMPILER.md](PROTOCOL_COMPILER.md#adding-a-protocol):
1. decide the interface;
2. write the generator;
3. count the ticks;
4. write an independent peer;
5. test the corners;
6. write the host side.

The pitfalls hit on the way are at the end. The reference for the result is [FINANCE.md](FINANCE.md).

Files:
- `jx/pwc/protocols_finance.jl`: the generators and the Julia codecs;
- `jx/peers_finance.jl`: the peers;
- `jx/test_finance.jl`: the tests;
- `tools/pwfin.py`: the Python host tool;
- `examples/protocols/finance.md` and `finance.json`: the example specs.

The only edit to a shared file is one `include` line in `jx/pwc/ProtoWeaveCompiler.jl`.

## 1. What the user writes

```
clock_hz = 50M

| name   | protocol          | sm | pins                                                      | params                                                                |
|--------|-------------------|----|-----------------------------------------------------------|-----------------------------------------------------------------------|
| feed   | itch_moldudp64_rx |    | data=uio0 req=ui0 ack=uo0 sop=ui1 gap=v0                  | types=AEP locates=1,300,9000                                          |
| orders | ouch_soupbin_tx   |    | clk=uo1 data=uo2 frame=uo6 kill=v0 flag=v1 tok=v2 take=v3 | width=4 max_shares=10000 throttle_orders=100 throttle_window_us=1000  |
```

`jx/pwc/pwc.jl examples/protocols/finance.md -o out/` allocates the SMs:
- SM0: the feed parser, 158 instructions;
- SM1: the order transmitter, 81 instructions;
- SM2: the throttle window, 28 instructions.

The compiler checks the pins, computes the dividers and writes `image.json`, `report.md` and the three `.pws`
programs. The user never sees assembly, but every program can be read and re-assembled.

The two channels are linked by a virtual pin. The feed raises `gap` (v0) on a sequence gap, and the order channel
reads v0 as its `kill` input, so the chip stops sending orders when its market data has a hole.

## 2. Choosing the interface

The state machines cannot read SRAM: there is no load instruction. So there is no "receive a frame into memory, then
parse it". The program has to parse each byte as it arrives, with `in pins, 8` into the ISR and the 16-bit ALU on
X, Y, Z and the ISR. That decides most of the design:

- **Input width.** MoldUDP64 is byte-oriented, and the ITCH fields are bytes and big-endian 16-bit words. A byte-wide
  input (uio0-7) costs one `in` per byte. With shift-left, two reads leave a big-endian 16-bit field in the ISR, with
  no byte swapping.
- **Flow control.** The parser takes a variable number of ticks per byte: 3 to read, more at the filter decision
  and at a gap report. The host drains the RX FIFO through SPI, at about 512 clocks per 16-bit word. A free-running
  strobe would need a guaranteed worst case per byte and a drop policy for a full FIFO. A 4-phase REQ/ACK handshake
  (as in the `hs4_rx` NoC family) gives back-pressure for free:
  - a blocking `push` holds ACK, so the source waits and no byte is ever lost;
  - the sequence-gap logic then only reports gaps that happened upstream.
- **Packet framing.** MoldUDP64 has no length field for the whole packet, but MessageCount and the block lengths
  define its end. An optional SOP pin lets the parser resynchronise after garbage.
- **State.** X, Y, Z, ISR and OSR are 16 bits each. The expected sequence number needs 32 bits, and the 32-bit CRC
  register is free: `mov crc, x` / `mov crchi, y` write it and `mov isr, crc` / `mov isr, crchi` read it back. No
  CRC is computed. Inside a message, the message count is parked in OSR (`mov osr, z`), so that Z is free as scratch.
- **Order line.** On the OUCH side, the output is SPI mode 0 style: a clock by side-set, 1, 2 or 4 data pins and a
  frame pin. The `!osre` jump condition ends a 16-bit word without a counter.

## 3. The generator, walked through

A generator is a function from a `Ctx` (clock, pins, parameters) to a `Gen`. Pins and parameters are checked first:

```julia
@protocol "itch_moldudp64_rx" """...doc printed by pwc.jl --list...""" function (c::Ctx)
    d0 = pin(c, "data")
    for k in 0:7
        can_read(d0 + k) || error("channel '$(c.ch.name)': data pin $(pin_name(d0 + k)) cannot be read (8 pins from data)")
    end
    req = pin(c, "req"); ack = pin(c, "ack"; out=true)
    sop = haskey(c.ch.pins, "sop") ? pin(c, "sop") : nothing
    gap = haskey(c.ch.pins, "gap") ? pin(c, "gap"; out=true) : nothing
    types = ...            # "AEP" -> UInt8['A', 'E', 'P'], "all" -> empty
    locs  = ...            # [1, 300, 9000], or "1,300,9000" from a table
```

The program header uses side-set for ACK, so every byte read raises or lowers ACK in the same tick as the work:

```julia
    hd!(p, ".clkdiv $(fmtdiv(q))"); hd!(p, ".in $d0"); hd!(p, ".sideset $ack 1"); hd!(p, ".shift in=left")
    gap !== nothing && hd!(p, ".set $gap 1")
    sop !== nothing && hd!(p, ".jmp_pin $sop")
    G() = (op!(p, "wait 0 gpio $req"); op!(p, "wait 1 gpio $req side 0"); op!(p, "in pins, 8 side 1"))
```

`G()` reads one byte. It waits for REQ low (the previous byte's handshake is over), then waits for REQ high with
ACK low; side-set applies while the instruction stalls. Then it reads the byte and raises ACK in one tick. The
header then reads like the MoldUDP64 specification:

```julia
    label!(p, "hs"); G(); op!(p, "jmp x--, hs")        # session 1-9, sequence bytes 0-3 (not tracked)
    G(); G(); op!(p, "mov y, isr")                        # Y = sequence[31:16]
    G(); G(); op!(p, "mov x, isr")                        # X = sequence[15:0]
    G(); G(); op!(p, "mov z, isr")                        # Z = message count
```

The sequence check compares against the CRC register. Then the expected number becomes S + count in both cases,
so a gap only needs a report:

```
chk: mov isr, crchi ; cmp isr, y ; jmp nz, gap
     mov isr, crc   ; cmp isr, x ; jmp nz, gap
upd: add x, z ; jmp nc, u2 ; add y, 1          ; 32-bit add with carry
u2:  mov crc, x ; mov crchi, y                  ; crc first: `mov crc` clears the high half
```

The filter is generated from the parameters: one `cmp`/`jmp` pair per type, and per Stock Locate an 8-bit
immediate or a loaded constant. ALU immediates have 8 bits and `set` has 13, so `ldc!` emits `set z, v >> 8;
shl z, 8; or z, v & 0xff` for larger codes. A passing message is pushed as its MoldUDP64 block: the length word
L, the (type, locate high byte) word kept in Y, then the rest two bytes per word. The locate low byte waits in the
ISR so that the following words stay aligned:

```
lok: mov z, isr ; mov isr, x ; push block       ; L
     mov isr, y ; push block                    ; type, locate[15:8]
     mov isr, z                                 ; locate[7:0] is shifted up by the next `in pins, 8`
     sub x, 3
fw:  jmp x--, f1
     in null, 8 ; push block ; jmp fin          ; odd length: pad the last word
f1:  G ; push block ; jmp x--, f2 ; jmp fin
f2:  G ; jmp fw
```

The order generator has the same shape. The point worth copying is the risk-check data path. The host pushes the
shares first (two words); the SM compares them with `max_shares` (32-bit: high word, then low) and keeps them in
Y:Z. It transmits them from Y:Z at bytes 16-19, so the body the host pushes has no shares field. The quantity on the
wire is by construction the quantity that was checked. The throttle is a second program of the same channel, a
`Gen` with two programs, which the compiler allocates to its own SM:
- it counts fixed windows with a nested Y:Z loop;
- it drives `tok` while orders are left in the window;
- it decrements on each transition of `take`. The transmitter toggles `take` with `togp` when it accepts an order.

The window length is solved for exactly from the loop's tick formula, and the achieved value goes into the report's
rate table.

## 4. Counting ticks

At 50 MHz an SM ticks every 4 clocks (12.5 M ticks/s). The generated programs carry the counts as comments:

| path | ticks |
|---|---|
| read a byte (`G`) | 3 + handshake waits |
| skip a byte | 4 (`G`, `jmp x--`) |
| forward two bytes | 9 (`jmp`, `G`, `push`, `jmp`, `G`, `jmp`) |
| header after the count byte | 10 (no gap) or 24 (gap: marker + 4 words) + 5 to the next read |
| type filter | 2 per type |
| locate filter | 2 (< 256), 3 (< 8192) or 4-5 per locate; a range 6-10 |
| worst case between two reads | 34 + filter, outside back-pressure |
| order beat | 2 (`out pins, w side 0`, `jmp !osre side 1`) |
| order word | 16 / w beats + 2 (`pull`, `jmp`; CLK stays high) |
| order decision | 20 in the example (kill 1, type 4, shares 9, throttle 4, frame 2) |

With a handshake, the per-byte bound is not a correctness condition; it only sets the rate. The measured rate is
close to the handshake limit. The fastest byte was 20 clocks, and the average over 8462 bytes of mixed traffic was
25.3 clocks per byte (1.98 MB/s, 55.9 k ITCH messages/s). A byte needs two handshake legs: ACK through the pad
register to the source, and REQ back through the 2-FF synchroniser and the SM's slot.

## 5. The peers: written from the specifications

The tests must not encode the program's own idea of the protocols. `jx/peers_finance.jl` is written from the NASDAQ
documents:

- `ITCH_BODY` lists the field sizes of all 23 ITCH 5.0 messages, and `ITCH_LEN` lists the specification's message
  lengths. A test checks that they agree, and it caught a mistake in the 'O' layout (section 8).
- `mold_packet(session, seq, msgs; count)` builds MoldUDP64 packets: data, heartbeat (count 0) and end of session
  (0xFFFF).
- `itch_reference(packets; types, locates, range, first)` is the specification of the handler. From the packet
  descriptions (not from parsing the bytes), it says which messages a filter delivers and where the gaps are.
- `MoldFeed` is the exchange-feed source on the pins: a 4-phase handshake with configurable setup and reaction times
  (random jitter in one test). It checks every ACK edge: ACK may rise only while REQ is high and fall only while REQ
  is low. It also records the cycle of every byte, which gives the throughput.
- `ouch_enter(...)` builds the 49-byte Enter Order field by field. `ouch_fields` decodes one. `SoupRx` samples the
  order line on rising clock edges inside the frame and splits the SoupBinTCP packets.

## 6. The tests

`jx/test_finance.jl` compiles each spec with `compile_spec` and loads the image through the bit-level host SPI port
of the golden model (`apply_image` with `hwrite!`). The host pops the RX FIFO through the same port at random
intervals. The corners, as the protocol compiler's checklist asks:

- **Mixed traffic, filtering, sequencing.** Every message type, the shortest (12) and longest (50) ITCH messages,
  MoldUDP64 blocks of 0, 1, 2 and 100 bytes, a heartbeat, 7 messages lost upstream, a rewind, end of session, and a
  first sequence number of 0x1_FFFF_FFF0 so that the low 32 bits wrap. The FIFO events must equal
  `itch_reference` exactly.
- **Filter all / none**, and a chip without the optional pins.
- **Back-pressure.** The host does not read for 1.5 ms: the FIFO fills, the feed is held (its byte count does not
  move for 20 000 clocks), and then everything arrives in order.
- **Resynchronisation.** 37 stray bytes without SOP between packets give one `0x8003` marker, and the next packet
  is parsed.
- **Order line.** Widths 1, 2 and 4, frame active low and high, 0.78-6.25 MHz. Every byte of every frame is checked,
  and the beat period is measured.
- **Risk.** Max shares of 1000, 100 000 and 0xFFFFFFFE: exactly at the limit is accepted, one over is rejected, and
  so is a 32-bit overflow. A non-'O' message is rejected. A rejected order is never on the line.
- **Kill switch.** Latched by a risk reject (`kill` = `flag`), and set and cleared by the host through PINOUT.
- **Throttle.** 2 orders per 4 ms: the third is rejected, `tok` comes back 200 006 clocks after start (the window
  is 200 000), and orders are accepted again.
- **Both channels on one chip.** A feed gap turns the next order into a kill reject.
- **Host tool.** `tools/pwfin.py decode` gives the same events as the Julia decoder on the chip's words, and
  `pwfin.py order` gives the same 25 words.

Result: 186 of 186 checks pass in about 55 s. `jx/test_compiler.jl` (90) and `jx/test_protocols.jl` (203) still
pass.

## 7. The host side

Each family has a FIFO codec in Julia (in the generator file, inside `PWC`) and in Python (`tools/pwfin.py`):
- `itch_decode` / `ItchDecoder.feed` turn the RX words into `msg`, `gap`, `eos` and `framing` events. The Python one
  is streaming: it keeps an incomplete message for the next call.
- `ouch_order_words` turns a 49-byte Enter Order into the 25 TX words.

`pwfin.py` also builds test traffic (ITCH messages of every type, MoldUDP64 packets, Enter Orders, SoupBinTCP
packets) and has a `selftest`. It works with `pwhost.py`'s `load_image` / `channel_sm` / `push` / `pop` like the
other host tools.

## 8. Pitfalls

Items 1, 6, 7, 11 and 12 were hit during development (a failing or hanging run). The others were designed around
before the first run.

1. **The model's undriven inputs float high.** The golden model drives ui0-4 high when no peer drives them. REQ was
   high before the feed peer ran, and the first `wait 0 REQ` waited forever. A real source can also offer a byte
   before the SM starts. Fixes:
   - the program enters the first read after its `wait 0` (`jmp pkw` at start-up);
   - the tests attach the feed peer before loading the image, so that REQ is low from the start.
2. **Sample side signals before acknowledging.** SOP is tested between `wait 1 REQ` and the `in ... side 1` that
   raises ACK. After ACK the source may change the data at any time.
3. **Autopush does not mix with 16-bit header fields.** Two `in pins, 8` would push the sequence number and the
   lengths. The program uses explicit `push block`, which costs 1 tick per word.
4. **`mov crc, x` clears the high half.** Write `crc` first, then `crchi`.
5. **Immediates.** ALU immediates are 8 bits and `set` takes 13. Stock Locates above 8191 need `ldc!`, and markers
   are built with `or` and `shl` in the ISR.
6. **An ITCH layout was wrong.** The first version of the 'O' (Direct Listing with Capital Raise) layout gave 58
   bytes. The test that checks the field table against the specification's length list caught it. Keep a second,
   independent source of truth in the peer.
7. **The result FIFO blocks.** The order SM pushes one result per order with `push block`. A host loop that pushes
   orders without reading the results stops after four orders: the first debug run hung. `orders!` in the test
   serves both FIFOs.
8. **The throttle hand-off has a latency.** The window SM sees a `take` toggle within 2 ticks and updates `tok`
   within 4 more. This is safe because the transmitter's next check comes after a whole 52-byte packet.
9. **Fractional dividers jitter the beat.** At 1 MHz (clkdiv 6.25) a beat would be 48 or 52 clocks: the divider
   averages 6.25, but each tick takes a whole number of SM steps. The beat-period test therefore uses rates whose
   two-tick beat is a whole number of clocks (6.25, 2.5, 0.78125 MHz).
10. **Units in spec values.** In a table, `m` means mega (`1m` = 1e6). The throttle window is given as
    `throttle_window_us` to avoid ambiguity.
11. **The frame pin before the image is loaded.** uo6 is low until the image sets its idle level, which a receiver
    attached at reset sees as an empty frame. The tests attach the line receiver after loading.
12. **`const` inside a `@testset`.** Julia rejects it. The helpers live at top level in the test file.
