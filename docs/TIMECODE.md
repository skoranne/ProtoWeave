# Time code and heartbeat in software

Four protocol-compiler families for time distribution and link supervision. They are software only: state-machine
programs on the unchanged 4.7 silicon. No register, pin or gate of the chip changed for them.

| family | SMs | instructions | what the chip does |
|---|---|---|---|
| `irig_b_tx` | 1 | 15 of 256 | sends IRIG-B elements (pulses of 2, 5 or 8 ms every 10 ms) with edges timed by the chip clock |
| `irig_b_rx` | 1 | 36 | measures every pulse, finds the frame start, gives the host ten words per second |
| `heartbeat_tx` | 1 | 10 | a pulse every period; optionally only while the host keeps feeding it |
| `heartbeat_rx` | 1 | 27 | watchdog on a heartbeat: an `alive` pin, lost / alive-again events, the interval between beats |

Code: `jx/pwc/protocols_time.jl`. Example spec: `examples/protocols/timecode.json` (all four on one chip). Host
tool: `tools/pwtime.py`. Tests: `jx/test_time.jl` (565 checks).

## What the chip adds, and what it does not

The chip has no calendar and no battery. The time of day comes from the host (`irig_b_tx`) or goes to it
(`irig_b_rx`). What the chip contributes is timing: element edges are made and sampled by the state machine at
multiples of the chip clock, not by host software with its scheduling jitter. The accuracy of the generated code is
that of the chip clock (the demo board's clock was measured 92 ppm fast, which is 8 s per day): for a traceable
time, discipline the host's time from a reference and let the chip only shape the pulses.

Done: IRIG-B DC level shift (IRIG standard 200, formats B00x) with BCD time of year, the two-digit year of formats
B004-B007, control bits and straight binary seconds. With another `element_us` the same programs give the other
pulse-width IRIG formats (1000 for IRIG-A, 100000 for IRIG-E at 10 pps).
Not done: the 1 kHz amplitude-modulated form (B12x), Manchester (B2xx), and the interpretation of the control bits
(IEEE 1344 / C37.118 leap-second and quality fields are passed through as 18 bits).

## IRIG-B in one paragraph

One frame is one second: 100 elements of 10 ms. Every element starts with a rising edge; the pulse is 2 ms for a
0, 5 ms for a 1 and 8 ms for a position identifier. Element 0 and every tenth element from 9 to 99 are position
identifiers, so two of them in a row (99, then 0) mark the start of a second. Between them: seconds (elements 1-8),
minutes (10-17), hours (20-26), day of year (30-41), year (50-58), control bits (60-78) and the seconds of the day
in binary (80-97), least significant bit first, BCD digits with an unused element between units and tens.

## `irig_b_tx`

The host pushes the elements, eight per word, two bits each, the first in bits 1:0 (0, 1, 2 = position
identifier). `PWC.irig_b_frame(second=, minute=, hour=, day=, year=)` gives the 100 elements of one second and
`PWC.irig_b_words` packs them. One element is exactly 100 SM ticks (tick = `element_us` / 100; clkdiv 1250 at
50 MHz): high from tick 0, low from tick 20, 50 or 80, on every path through the program.

The host must supply 12.5 words per second; the chip buffers 40 elements (0.4 s). If the host is late the program
stops between two elements with the line low, so a receiver sees a gap, never a pulse of a wrong width.

## `irig_b_rx`

The SM waits for a rising edge, samples the line 3.5 ms and 6.5 ms later (low/low = 0, high/low = 1, high/high =
position identifier) and collects the elements between two position identifiers into one word:

| bits | meaning |
|---|---|
| 15 | this group is the first of a frame (it follows two position identifiers in a row) |
| 14 | no pulse for three elements; the word carries nothing else |
| 13:10 | number of elements in the group: 8 for the first group of a frame, 9 for the others |
| 8:0 | the elements, the first one in the highest of those bits |

Ten words per second. A word is dropped when the RX FIFO is full; `PWC.irig_b_decode` marks a frame with a missing
or malformed group as `ok = false` and returns the time fields of the others.

The sampling points leave 1.5 ms to each pulse edge, so the receiver tolerates a sender whose clock differs by
several percent and edges that move by a few hundred microseconds (tested at +/- 2 % with jitter).

## `heartbeat_tx` and `heartbeat_rx`

`heartbeat_tx` puts a pulse of `pulse_ms` on `beat` every `period_ms`. With `host_kick=true` it takes one word
from the TX FIFO for every beat and stops when the FIFO is empty: the beat then means "this chip is clocked and its
host software is running". The FIFO holds four beats, so a host that hangs is visible on the wire within four
periods.

`heartbeat_rx` watches such a line. `alive` (an output pin, usable as the kill input of the order gate or as a
board-level interlock) is high while rising edges arrive less than `timeout_ms` apart, and goes low when one is
late or the line is stuck at either level. The host gets `0x8001` (lost) and `0x8002` (alive again); with
`report=all` it also gets, for every beat, the time since the beat before in ticks of the watching chip's clock
(`PWC.heartbeat_interval` converts it to seconds). That number compares the two clocks: a peer whose 1 s beat
arrives 1.0001 s apart runs 100 ppm slow against this chip.

This heartbeat is a wire-level signal, not a message format. The heartbeats of FIX and SoupBinTCP are in
[FIX.md](FIX.md).

## Tests (`jx/test_time.jl`)

The peers of `jx/peers_time.jl` share no code with the programs or the host helpers: a pulse source driven from a
list of edges, a meter that records every rising edge and pulse width in clocks, and an IRIG-B frame written as a
table of (element index, field, weight) from the standard.

| test | what is checked |
|---|---|
| frame builders | `PWC.irig_b_frame` equals the peer's table for 500 random times; the 10 ms configuration compiles to clkdiv 1250 |
| `irig_b_tx` | 400 elements: every rising edge exactly one element after the one before, every width exactly 0.2, 0.5 or 0.8 of an element, the sequence equal to the peer's frames |
| `irig_b_tx`, late host | the code pauses once, between elements, with the line low; no other width appears |
| `irig_b_rx` | four frames from a source running at the nominal rate, 2 % fast and 2 % slow with edge jitter: every field and the binary seconds; the lost-signal word when the source stops |
| `irig_b_rx`, damage | a frame with a position identifier received as a 1 is marked bad and the next frame is decoded |
| tx to rx on one chip | four times sent by one SM and decoded from another |
| `heartbeat_tx` | period and pulse exact to the clock; with `host_kick`: no beat without a word, one beat per word |
| `heartbeat_rx` | alive after the first beat, intervals within one tick of the source's period, lost after the timeout, alive again, lost when the line sticks high |
| both on one chip | the host stops kicking and the watchdog on the other SM reports it |

The tests use an element of 40 us instead of 10 ms and heartbeat periods of 0.2 ms instead of 1 s, because the
golden model runs about a million clocks per second. Only the clock divider and two loop counts differ from the
real configurations, which the tests also compile. There is no measurement against a real IRIG-B source or receiver
and no replay of this suite on the generated Verilog yet.

```sh
julia --project=<env with JSON> jx/test_time.jl      # 565 checks, about 30 s
python3 tools/pwtime.py selftest
```
