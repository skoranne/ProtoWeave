# Finance on the wire: ITCH / MoldUDP64 in, OUCH / SoupBinTCP out

Two protocol-compiler families put a market-data feed handler and an order-entry risk gate on the state machines. They
are software only: state-machine programs on the unchanged core, compiled from a spec like any other protocol. They
have been run only in simulation, on the golden model against the peers named below; no silicon exists.

| family | SMs | what the chip does |
|---|---|---|
| `itch_moldudp64_rx` | 1 | parses NASDAQ TotalView-ITCH 5.0 over MoldUDP64 as the bytes arrive, filters the messages by type and Stock Locate, tracks the sequence number and reports gaps |
| `ouch_soupbin_tx` | 1 (+1 with the throttle) | sends NASDAQ OUCH 4.2 Enter Orders as SoupBinTCP packets after a pre-trade risk check: max shares, an orders-per-window throttle and a kill input. A rejected order never reaches the wire |

Code: `jx/pwc/protocols_finance.jl`. Example spec: `examples/protocols/finance.md` (and `.json`). Host tool:
`tools/pwfin.py`. Tests: `jx/test_finance.jl`, with separately written peer models in `jx/peers_finance.jl`. How they were
built, step by step: [user guide, Part III](USER_GUIDE.md#part-iii-with-the-protocol-compiler-itchmoldudp64-and-ouchsoupbintcp).

The session side of these links (FIX tag=value messages, the SoupBinTCP login, both SoupBinTCP heartbeats and the
silence watchdog) is in [FIX.md](FIX.md): four more software-only families.

The state machines cannot read SRAM, so all the processing happens in the SM program while the bytes arrive. Each
byte goes into the ISR from the pins and is handled with the 16-bit ALU and X, Y, Z. Only the result goes to the
RX FIFO. The 32-bit CRC register holds the expected sequence number; no CRC is computed.

## Quick start

```
clock_hz = 50M

| name   | protocol          | sm | pins                                                      | params                                                                |
|--------|-------------------|----|-----------------------------------------------------------|-----------------------------------------------------------------------|
| feed   | itch_moldudp64_rx |    | data=uio0 req=ui0 ack=uo0 sop=ui1 gap=v0                  | types=AEP locates=1,300,9000                                          |
| orders | ouch_soupbin_tx   |    | clk=uo1 data=uo2 frame=uo6 kill=v0 flag=v1 tok=v2 take=v3 | width=4 max_shares=10000 throttle_orders=100 throttle_window_us=1000  |
```

```
julia --project=<env> jx/pwc/pwc.jl examples/protocols/finance.md -o out/
```

This compiles to SM0 = feed (158 instructions), SM1 = orders (81), SM2 = throttle window (28); SM3 is free. Here
`kill=v0` is the feed's gap flag, so a sequence gap on the market data stops order entry.

```python
from pwhost import ProtoWeave
from pwfin import ItchDecoder, ouch_enter, ouch_order_words, OUCH_RESULTS
pw = ProtoWeave(xfer); img = pw.load_image("out/image.json")
feed, orders = pw.channel_sm(img, "feed", "rx"), pw.channel_sm(img, "orders", "tx")
dec = ItchDecoder()
for ev in dec.feed(pw.pop(feed, n)):        # ("msg", bytes) | ("gap", expected, received) | ("eos", seq) | ("framing",)
    ...
pw.push(orders, ouch_order_words(ouch_enter(token="A1", side="B", shares=100, stock="AAPL", price=1500000)))
print(OUCH_RESULTS[pw.pop(orders, 1)[0]])   # sent / max_shares / throttle / kill / not_enter_order
```

Julia: `PWC.itch_decode(words)` and `PWC.ouch_order_words(msg)`.

## ITCH 5.0 over MoldUDP64 (`itch_moldudp64_rx`)

### Input: the UDP payloads as a byte stream with a 4-phase handshake

| pin | direction | |
|---|---|---|
| `data` .. `data`+7 | in | one byte, `data` = bit 0 (8 readable pins, e.g. uio0-7) |
| `req` | in | the source has put a byte on `data` |
| `ack` | out | the chip has taken it |
| `sop` (optional) | in | high with the first byte of every MoldUDP64 packet |
| `gap` (optional) | out | sticky flag: a sequence mismatch was seen (usually a virtual pin) |

The source puts the data (and SOP) on the pins, then raises REQ. The chip raises ACK, the source lowers REQ, and the
chip lowers ACK. Data and SOP must stay stable while REQ is high. REQ and the data go through the same 2-FF input
synchroniser, so one clock of setup is enough.

Why a handshake rather than a free-running strobe: the parser is a program, so some bytes take longer than others
(the filter decision, a gap report), and the host drains the RX FIFO through SPI. With the handshake, a slow byte or
a full FIFO only holds the source; no byte is ever lost. The device in front (an FPGA or MCU that receives the UDP
datagrams) buffers the packets. Packet boundaries come from the MessageCount field. SOP lets the parser resynchronise
after bytes that are not a packet start: they are acknowledged and dropped, with one `0x8003` marker per run.

### What the program does

1. **Header.** It skips the Session (10 bytes) and the high 4 bytes of SequenceNumber. It reads the low 32 bits S
   and MessageCount C.
   - C = 0xFFFF is an end-of-session packet: it pushes `0x8002, S` and counts C as 0.
   - C = 0 is a heartbeat.
2. **Sequence check.** E is the expected sequence number, initially `first_seq`. If S != E, the program sets the
   `gap` flag and pushes `0x8001, E, S`. A gap (S > E) means E .. S-1 were lost upstream. S < E is a retransmission
   or a rewind. Then E = S + C, with a 32-bit add and carry, so the low 32 bits wrap correctly.
3. **Messages.** For each of the C message blocks, the program reads the 2-byte length L.
   - A block shorter than 3 bytes is skipped.
   - Otherwise it reads the type byte, and if the type is not in `types` it skips the other L - 1 bytes.
   - Then it reads the Stock Locate (bytes 1-2). It passes if it is in `locates` or in [`locate_min`, `locate_max`],
     or if no locate filter is set. Otherwise it skips the other L - 3 bytes.
   - If the message passes, the program pushes L and then the message, two bytes per word.

Filter cost per message: 2 ticks per listed type and 2-6 ticks per listed locate. A locate below 256 takes an 8-bit
immediate. Larger ones are loaded with `set` (13 bits) plus a shift and an OR, because ALU immediates have 8 bits.

### RX FIFO format (16-bit words)

| words | meaning |
|---|---|
| `L`, then ceil(L / 2) words | a forwarded message: the MoldUDP64 block as it was on the wire, bytes big-endian two per word, the last word padded with 0 |
| `0x8001`, E[31:16], E[15:0], S[31:16], S[15:0] | sequence mismatch: expected E, received S (low 32 bits) |
| `0x8002`, S[31:16], S[15:0] | end of session |
| `0x8003` | bytes outside a packet were dropped until SOP |

A word with bit 15 set where a length is expected is a marker. ITCH messages are at most 50 bytes. A forwarded block
of 32768 bytes or more would be ambiguous, which cannot happen inside a UDP datagram on Ethernet.

### Rates (measured, 50 MHz, `jx/test_finance.jl`)

- **Per byte.** The SM reads a byte in 3 ticks (`wait 0 REQ`, `wait 1 REQ side 0`, `in pins, 8 side 1`). It skips a
  byte in 4 ticks and forwards two bytes in 9.
- **Fastest byte: 20 clocks.** The handshake is the limit: two legs through the pad register and the source's
  reaction, plus the 2-FF synchroniser and the SM's slot every 4 clocks. With a 1-clock source this is 2.5 MB/s.
- **Sustained, nothing forwarded: 25.3 clocks per byte.** That is 1.98 MB/s (15.8 Mb/s) and 55.9 k messages/s, on
  40 packets with 239 random ITCH messages of all 23 types (8462 bytes, headers included).
- **Worst case between two bytes: 34 ticks + the filter.** This is the header of a packet with a sequence gap,
  outside FIFO back-pressure. After the locate byte the cost is the locate checks + 11 ticks.
- **Forwarding is limited by the host.** Every FIFO word costs one 32-bit SPI read at SCK <= clk/16, so at least
  512 clocks per 2 bytes, about 195 KB/s. In the test that forwards A and E messages, the bytes in fell to
  0.93 MB/s (26.3 k messages/s) because the host model polls FSTAT before each read.
- **Scale.** At these rates the chip suits a filtered or partitioned feed (a Stock Locate range per chip), not the
  whole NASDAQ feed at its peak.

## OUCH 4.2 over SoupBinTCP with a risk gate (`ouch_soupbin_tx`)

### Host words (TX FIFO, 25 per order)

| word | content |
|---|---|
| 0, 1 | Shares[31:16], Shares[15:0]: the value the risk check sees and the chip transmits |
| 2-9 | Enter Order bytes 0-15: 'O', Order Token (14), Buy/Sell Indicator |
| 10-24 | bytes 20-48: Stock (8), Price (4), Time In Force (4), Firm (4), Display, Capacity, Intermarket Sweep Eligibility, Minimum Quantity (4), Cross Type, Customer Type; the last word padded |

The Shares field (bytes 16-19) is not in the body. The chip sends the checked registers at that position, so the
host cannot check one quantity and transmit another. `ouch_order_words(msg)` builds the words from a 49-byte
message.

### Checks, in order, and the result word (RX FIFO, one per order)

| code | result | |
|---|---|---|
| 4 | kill | the `kill` pin is high |
| 5 | not an Enter Order | byte 0 is not 'O' |
| 2 | max shares | Shares > `max_shares` (32-bit compare) |
| 3 | throttle | `throttle_orders` orders were already accepted in this window |
| 1 | sent | the packet is on the wire |

A rejected order is drained from the TX FIFO (the remaining 22 words) and never transmitted. A max-shares or throttle
reject sets the optional `flag` pin. With `kill` and `flag` on the same virtual pin, the first risk reject latches a
kill switch: every later order is rejected until the SM is restarted. `kill` can be any readable pin:
- the feed's `gap` flag, which stops trading when the market data is no longer trustworthy;
- a virtual pin that the host sets through PINOUT (read-modify-write);
- an external input.

The result push blocks, so the host has to read the results. A host loop that only pushes stops after 4 orders.

### The line

- **Packet.** One SoupBinTCP Unsequenced Data packet: `00 32` (length 50), `'U'`, then the 49-byte Enter Order,
  52 bytes in all.
- **Signals.** SPI mode 0 style:
  - `frame` is active for the whole packet (low, or high with `frame_active=1`);
  - `width` data pins (1, 2 or 4) from `data`, where pin data+k is bit k of each beat and beats go MSB first;
  - `clk` idles low. The data changes with the falling edge and the receiver samples on the rising edge.
- **Timing.** A beat is 2 ticks (`out pins, w side 0`, `jmp !osre side 1`). `clk_hz` sets the divider, up to
  clock / 8 = 6.25 MHz. Between 16-bit words the clock stays high for 2 more ticks (`pull`, `jmp`).
- **Time on the wire.** At width 4 and 6.25 MHz, a packet is 104 beats + 26 x 2 ticks = about 1.1 k clocks
  (21 µs).
- **What paces it.** In practice the host's 25 SPI writes pace an order: the test measured 25-29 k clocks per frame
  at 6.25 MHz (1.7-2.0 k orders/s) and 31-33 k clocks at 0.78 MHz.
- **Decision latency.** 20 ticks (80 clocks, 1.6 µs) in the example spec, from the third word in the FIFO to the
  start of the frame: kill 1, type 4, max shares 9, throttle 4, frame 2.

### Throttle

With `throttle_orders` = N and `throttle_window_us` = W, a second SM keeps fixed windows of W from start-up. It holds
the count of orders left in X and drives `tok` (an order is available), and each accepted order toggles `take`. The
window is counted in 2-tick loop iterations with Y:Z (up to about 11 minutes at 50 MHz). The compiler reports the
achieved window. Each accepted order stretches its window by at most 4 ticks. In the test, a window of 200 000
clocks ended at 200 006 clocks, measured from the host's start write. Fixed windows allow up to 2N orders across a
window boundary, as any fixed-window throttle does.

## Tests (`jx/test_finance.jl`)

The peers are written from the specifications (TotalView-ITCH 5.0, MoldUDP64 1.00, SoupBinTCP 4.1, OUCH 4.2), not
from the programs:
- `itch_msg` builds all 23 message types, and a test checks each layout against the specification's length table;
- `mold_packet` builds MoldUDP64 packets;
- `itch_reference` is what a handler with the filter must deliver;
- `MoldFeed` is the 4-phase exchange-feed source, with random reaction times and a check of every ACK edge;
- `ouch_enter` / `ouch_fields` build and decode Enter Orders;
- `SoupRx` decodes the order line.

| test | checks |
|---|---|
| layouts | ITCH message lengths 12-50, MoldUDP64 and Enter Order sizes |
| compiler checks | pin and parameter errors; SM allocation; `finance.md` and `finance.json` give the same image |
| ITCH mixed traffic | 19 packets, 63 messages of all types: min (12) and max (50) messages, blocks of 0, 1, 2 and 100 bytes, heartbeat, upstream loss of 7, a rewind, end of session, low 32 bits wrapping, locates above 8192, type + locate list + range filter; FIFO == reference, gap flag, no handshake violation, `tools/pwfin.py decode` == Julia decode |
| filter all / none | no SOP or flag pins; all messages forwarded / only markers |
| back-pressure | the host does not read for 1.5 ms: the FIFO fills, the feed is held, then all events arrive in order |
| SOP resync | 37 stray bytes between packets: one `0x8003`, the next packet parsed |
| throughput | the rates above |
| OUCH line | widths 1, 2 and 4, frame active low and high, 0.78-6.25 MHz: every byte of every frame, the beat period |
| risk | max shares of 1000, 100 000 and 0xFFFFFFFE: exactly at the limit accepted, one over rejected, limit - 1, a 32-bit overflow; a non-'O' message rejected; rejected orders absent from the line; flag set |
| kill | latched by a risk reject (`kill` = `flag`); set and cleared by the host through PINOUT |
| throttle | 2 orders per 4 ms: the third rejected, `tok` back at the window boundary, then accepted again |
| feed + orders | both on one chip: a gap on the feed (`gap` = v0 = `kill`) turns the next order into a kill reject |
| host tool | `pwfin.py selftest`; `pwfin.py order` gives the same words as Julia |

Result: 186 of 186 checks pass (about 55 s). The existing suites still pass: `jx/test_protocols.jl` (203) and
`jx/test_compiler.jl` (90).

## Limits

- The sequence number is tracked in its low 32 bits; the Session is not checked.
- The filter is fixed at compile time. Changing the filter needs a recompile and a reload of one SM, which takes
  about 2 ms through SPI.
- Only the Enter Order goes through the gate (Cancel, Replace and other OUCH messages do not).
- Order and forwarding rates are bounded by the host SPI port (one 16-bit FIFO word per 32-bit SPI word).
