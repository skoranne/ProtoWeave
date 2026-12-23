# Tutorial: 10BASE-T Ethernet

This tutorial adds Ethernet to ProtoWeave, following the steps of the [user guide](USER_GUIDE.md): check the budget,
split the work, write the programs, test them against a model written from the standard, and connect the hardware.
Part 1 (sections 1-9) generates and decodes the link pulses and auto-negotiation that raise the link on a switch,
using only state machines. Part 2 (section 10) sends and receives frames on the fast serial lane, enough to answer
ARP and ping.

Nothing here has run on hardware: no silicon exists. The link partner and the 10BASE-T transceiver are models
written from 802.3, in simulation. Section 8 is the circuit to build, not a tested one.

| piece | file |
|---|---|
| transmit: NLPs and FLP bursts (SM0) | [`programs/eth10_flp_tx.pws`](../programs/eth10_flp_tx.pws) |
| receive: FLP bursts and NLPs (SM1) | [`programs/eth10_flp_rx.pws`](../programs/eth10_flp_rx.pws) |
| host: code words, arbitration, resolution | [`tools/pweth10.py`](../tools/pweth10.py) |
| receive queue for frames on the fast lane (SM1) | [`programs/eth10_rxq.pws`](../programs/eth10_rxq.pws) |
| link-partner model (802.3) and tests | [`jx/peers.jl`](../jx/peers.jl), [`jx/test_protocols.jl`](../jx/test_protocols.jl), `test_eth10_link_pulses` in [`test/test.py`](../test/test.py) |

## 1. What fits, and what does not

Start with the budget (user guide section 1). A 10BASE-T *frame* is Manchester coded: 10 Mb/s is 20 M half-bits
per second on the wire. ProtoWeave gives one SM 12.5 M ticks per second at 50 MHz.

| | needed | ProtoWeave | |
|---|---|---|---|
| line rate | 20 M half-bits/s, one decision each | 12.5 M ticks/s per SM | 0.6 ticks per half-bit |
| receive | lock to the sender's clock within the 64-bit preamble | sampling every 4 clocks (80 ns, almost a whole bit) | no |
| buffering | up to 1518-byte frames, back to back | 4 x 16-bit FIFOs | no |
| host bandwidth | 10 Mb/s sustained | about 1.5 Mb/s at SCK = clk/16 | no |
| line driver | 2.2-2.8 V differential into 100 ohm, pre-distorted | 3.3 V CMOS pins | external parts |

So the state machines cannot carry Ethernet frames, and no program can change that. They are 8x too slow for
Manchester sampling, and the host link is 7x too slow for sustained data. Frames need the fast serial lane (part 2):
the line rate is no longer a problem there, while the host bandwidth still limits the frame rate.

The link *signalling* is a different matter. Before any frame is sent, 10BASE-T devices announce themselves with
link pulses: single 100 ns pulses spaced by milliseconds (IEEE 802.3 clause 14), or bursts of them that carry a
16-bit code word (clause 28, auto-negotiation). The timing is in microseconds, which gives hundreds of ticks per
event. This is what makes the link LED on a switch come on, and it is how a switch tells its partner that it can do
100BASE-TX full duplex. It fits easily.

## 2. The signals

From IEEE 802.3 clauses 14 and 28:

| | timing |
|---|---|
| normal link pulse (NLP) | one pulse every 16 +- 8 ms while idle (link integrity) |
| fast link pulse (FLP) burst | 17 *clock* pulses 125 +- 14 us apart, burst length 2 +- 0.1 ms, every 16 +- 8 ms |
| data pulses | a pulse 62.5 +- 7 us after a clock pulse means a 1, none means a 0; 16 bits, D0 first |
| pulse | about 100 ns wide, positive on the TD+/TD- pair |

The 16-bit base page (link code word):

| bits | field |
|---|---|
| 4:0 | selector, 00001 = IEEE 802.3 |
| 5 | 10BASE-T |
| 6 | 10BASE-T full duplex |
| 7 | 100BASE-TX |
| 8 | 100BASE-TX full duplex |
| 9 | 100BASE-T4 |
| 10, 11 | pause, asymmetric pause |
| 13 | remote fault |
| 14 | acknowledge |
| 15 | next page follows |

A device that sends only NLPs does not auto-negotiate. A switch that sees NLPs links at 10BASE-T half duplex
anyway ("parallel detection"), so NLPs alone are enough to bring up a link LED.

## 3. Split the work

| function | where | why |
|---|---|---|
| pulse timing on transmit (125 us, 62.5 us, 16 ms) | SM0 | +-7 us tolerance; the host cannot time that over SPI |
| pulse timing on receive, decoding the 16 bits | SM1 | the same |
| repeating the current word every 16 ms | SM0 | the host only writes when the word changes |
| arbitration (match 3 bursts, set Ack, count Ack bursts) | host | events come every 16 ms |
| choosing the common mode, next pages | host | no deadline |

The FIFO formats follow from this. The TX FIFO takes a code word, or 0 for NLPs. Every FLP burst received is one
word in the RX FIFO, and an NLP is a 0. A real code word is never 0, because the selector is not 0, so the 0 can't be
mistaken for one. The traffic is one word per 16 ms in each direction, nothing like the USB example's real-time
draining.

## 4. Transmit program

`eth10_flp_tx.pws` is 22 instructions:

```
.set TP 2                           ; set pins: 1 = pulse (TD+ high, TD- low), 0 = idle
.out TP 1                           ; out pins: TD+ = the data bit
.shift out=right                    ; D0 first
.wrap_target
burst:  pull noblock                ; the next code word, or the last one again
        mov x, osr
        jmp !x, nlp                 ; 0: normal link pulses
        set y, 15                   ; 16 data bits
clk:    set pins, 1                 ; t: clock pulse
        set pins, 0                 ; t+1
        set z, HALF1                ; t+2
d1:     jmp z--, d1                 ; t+3 ... t+780
        out pins, 1                 ; t+781: data pulse if the bit is 1
        set pins, 0
        set z, HALF2
d2:     jmp z--, d2
        jmp y--, clk                ; next clock at t+1562
        ...
```

Points to note:

- **Repeat the last word for free.** `pull noblock` on an empty FIFO copies X into OSR. The program keeps the
  current word in X (`mov x, osr`), so with nothing new from the host it resends the same word. The host never has
  to refill the FIFO.
- **A data pulse costs no branch.** `out pins, 1` writes the next bit straight onto TD+, so a 1 makes a pulse and a 0
  leaves the line low. The next `set pins, 0` ends the pulse either way.
- **Count the delay loops exactly.** `set z, N` followed by `jmp z--, self` takes N + 1 ticks. With HALF1 = 777 the
  data slot is at 3 + 778 = 781 ticks (62.48 us at 50 MHz). With HALF2 = 776 the next clock is at 1562 ticks
  (124.96 us). Both are well inside +-7 us and +-14 us.
- **Make the long interval a nested loop.** 16 ms is 200,000 ticks, and `set` takes a 13-bit immediate (8191 at
  most). The gap loop is (GAP + 1) x (GAPN + 3) ticks: 21 x 8194 = 172,074 ticks (13.8 ms), plus the 2 ms burst,
  gives a 15.8 ms interval.
- **Defines make it portable.** The timing constants are `.define` expressions of the clock, `MHZ` (default 50).
  For the fast lane's 40 MHz clock use `pwasm.py -D MHZ=40`; the time-scaled RTL test overrides `HALF1` etc.
  directly.

The pulse is one tick wide: 80 ns at 50 MHz. At a 40 MHz clock it is 100 ns, matching the 802.3 template. Partners
detect pulses by threshold; the partner model accepts 80 ns. It has not been tried through the magnetics of
section 8.

## 5. Receive program

`eth10_flp_rx.pws` is 26 instructions, built on one idea: **`wait ... timeout` measures time.** The timeout counts Y
down by one per tick while it waits, and sets C when Y reaches 0. So "is there a pulse within T?" takes two
instructions:

```
bit:    set y, DWIN                 ; 93.8 us: halfway between a data pulse (62.5) and the next clock (125)
        wait 1 pin 0 timeout        ; a pulse before the window closes?
        jmp c, zero                 ; no: the bit is 0
        wait 0 pin 0                ; yes: a data pulse, the bit is 1
        in z, 1                     ; (Z holds 1)
        set y, DCWIN
        wait 1 pin 0 timeout        ; then the clock pulse
        ...
zero:   in null, 1
        set y, CWIN                 ; the clock must follow within 62.5 us more
        wait 1 pin 0 timeout
        jmp c, lone                 ; none: the burst is over (or it was a lone NLP)
```

Each window boundary sits halfway between two legal events, so the receiver accepts the full +-14 us clock and
+-7 us data tolerance with margin. There is no bit clock to recover: every bit decision is relative to the previous
clock pulse, so timing errors do not accumulate.

Error handling stays in the SM:

- A burst that stops part way (x != 15 when no clock pulse arrives) is dropped.
- A lone pulse (x == 15) is reported as an NLP.
- `push noblock` drops a word if the host has not read the FIFO, so the SM never stalls and never loses sync.

The input is a comparator on the receive pair, high during a positive pulse. Pulses must be at least one tick wide
(80 ns at 50 MHz) to be seen reliably, since an SM samples once per tick. 802.3 link pulses are about 100 ns.

## 6. Host arbitration

[`tools/pweth10.py`](../tools/pweth10.py) runs the clause 28 arbitration on the received words:

1. Send the base page (e.g. `code_word(T10 | T10FD)` = 0x0061).
2. **Ability match:** three consecutive identical words from the partner (ignoring Ack). Push the word again with
   Ack set (0x4061). The TX SM picks it up at its next burst and repeats it.
3. **Complete acknowledge:** the partner's words carry Ack, and we have sent 6-8 more bursts with Ack. The host
   counts received bursts: they arrive at the same rate.
4. **Resolve** the highest common ability (802.3 Annex 28B.3 priority: 100BASE-TX FD > T4 > TX > 10BASE-T FD > 10BASE-T).
5. Push 0: the TX SM sends NLPs from then on, which keeps the link up.

Three NLPs in a row mean the partner does not auto-negotiate, and the link is 10BASE-T half duplex (parallel
detection).

```python
import pwhost, pwasm, pweth10
pw.load(tx_prog, sm=0); pw.load(rx_prog, sm=1)
neg = pweth10.Autoneg(pweth10.T10 | pweth10.T10FD)
pw.push(0, [neg.word()])
while not neg.complete:
    for w in neg.feed(pw.pop(1, pw.rx_level(1))):
        pw.push(0, [w])
print(pweth10.describe(neg.partner), "->", neg.resolved)
pw.push(0, [0])
```

Against a 10/100 partner (the model of section 7), this prints `802.3: 100BASE-TX full duplex, 100BASE-TX, 10BASE-T
full duplex, 10BASE-T -> 10BASE-T full duplex`. The deadlines are in milliseconds, so MicroPython on the demo board
should be fast enough; that has not been tried.

## 7. Tests

**The link-partner model** (`FlpPartner`, `FlpMonitor` and `flp_decode` in [`jx/peers.jl`](../jx/peers.jl)) is
written from the 802.3 timing table, not from the programs:

- It generates bursts with adjustable clock and data spacing and pulse width.
- It decodes what the DUT sends and checks every interval against the tolerance windows.
- It runs its own clause 28 arbitration against the DUT's bursts.

Golden model (`julia jx/test_protocols.jl`), all at nominal 50 MHz timing, 16 checks:

| test | checks |
|---|---|
| TX: NLPs while the FIFO is empty, then a word | NLPs first; then the same FLP burst repeated; every interval in 8-24 ms; 17 clocks + one data pulse per 1 bit; burst 2 +- 0.1 ms; pulse 4 clocks, TD- low |
| RX at the timing limits | NLP, then three different words, received correctly at nominal timing and at the four corners (clock 111 / 139 us x data 55.5 / 69.5 us), with 80 ns and 100 ns pulses |
| RX: a burst cut short | dropped; the next burst decodes |
| auto-negotiation with an 802.3 partner | the host arbitration completes on both sides; resolves 10BASE-T full duplex against a 10/100 partner; NLPs afterwards |

RTL (`test_eth10_link_pulses`, cocotb): the 16 ms interval is 800,000 clocks, too long for RTL simulation, so the
test assembles both programs with every interval scaled down 16x (`program("eth10_flp_tx", HALF1=45, ...)`). It
loops uo0 back into ui0 and checks NLPs, then the code word, and the exact pulse spacing. The golden model covers
the nominal timing. `jx/trace_equiv.jl` shows that the golden model and the Verilog agree on every clock.

## 8. Hardware

```
                 TT pins                         RJ45 with integrated magnetics (e.g. HanRun HR911105A)
  uo0 (TD+) --- 50R ---+
                       +------------------------ TX+ / TX-   (100 ohm line; about 1.6 V differential with 50R)
  uo1 (TD-) --- 50R ---+
  ui0 (RD)  <--- comparator (+-300 mV hysteresis, < 20 ns) <--- RX+ / RX-   (100 ohm termination)
```

- **Transmit.** TD+ high with TD- low gives 3.3 V across the pair. Two series resistors of about 50 ohm into the
  100 ohm line bring it to about 1.6 V. Use about 25 ohm for 2.2 V, the 802.3 minimum. The transformer AC-couples the
  pulse and adds the negative tail itself.
- **Receive.** Use any fast comparator or LVDS receiver across the RX pair, with the 100 ohm termination. 802.3
  requires rejecting signals below 300 mV (squelch). If the comparator output is high during negative pulses, the
  pair is reversed: swap RX+ and RX-.
- The TT outputs are 3.3 V CMOS with slow edges at this load. That is fine for link pulses, which are not
  Manchester data.
- **Expected result (not tested on hardware).** NLPs only (push 0) should light the link LED on a 10/100 switch:
  the link is 10BASE-T half duplex. With auto-negotiation the switch should report "10 Mb/s full duplex".
- With part 1 alone the switch's port counters stay at 0. That is a legal state: an idle 10BASE-T link carries only
  link pulses, so the switch keeps the link up. Part 2 adds frames.

## 9. Exercises

- **Next pages.** Send a message page (bit 15) to read a gigabit switch's 1000BASE-T abilities (clause 40). This is
  host-only work.
- **Link integrity timer.** Clause 14 declares the link failed after 50-150 ms without pulses. Have the RX program
  report silence: a `wait` with a long timeout, and push a distinct word such as 0xFFFF.
- **Parallel detection of 100BASE-TX.** A 100BASE-TX partner sends continuous scrambled idle, which looks like
  pulses far closer together than 55 us. Count them, and report "100 Mb/s partner".
- **Remote fault.** Set bit 13 and watch the switch log it.

## 10. Part 2: frames on the fast serial lane

The [fast serial lane](ARCHITECTURE.md#fast-serial-lane) runs at the full clock rate and does the bit-level work no
state machine can: Manchester coding, preamble / SFD sync, FCS generation and checking, TP_IDL. Everything is set by
registers, so the same lane does NRZI, bit stuffing and CRC16 for USB full-speed framing.

**Clock.** 10 Mb/s Manchester is 20 M half-bits/s. At 40 MHz a half-bit is exactly 2 clocks, so transmit edges land
on the 802.3 50 ns grid. Run the chip at 40 MHz and assemble the link-pulse programs with `-D MHZ=40`.

**Clock source and tolerance.** 10BASE-T needs the 40 MHz clock within +-100 ppm. On the Tiny Tapeout demo board the
project clock is generated by the RP2350's PLL (measured by Tiny Tapeout at +92 ppm, close to the limit), so for 10BASE-T a dedicated 40 MHz oscillator on the
clock pin is advised.

**Budget at 40 MHz.**

| | needed | lane |
|---|---|---|
| transmit edges | 50 ns grid | 2 clocks per half-bit, exact |
| receive sampling | find mid-bit edges with +-10 ns or more of jitter | both clock edges: 12.5 ns resolution; clock recovery tracks the sender |
| buffering | up to 1518 bytes per frame | 1 KB per stopped SM quarter; a frame may span quarters |
| memory bandwidth | one 32-bit word per 3.2 us | one SRAM access per 100 ns (that quarter's fetch slot) |
| host bandwidth | up to 10 Mb/s | about 1.5 Mb/s at SCK = clk/16: fine for ARP, ping and control traffic, not for bulk data |

**The split.**

| quarter / SM | use |
|---|---|
| SM0 | `eth10_flp_tx`: NLPs / FLP bursts on TD+/TD-; the lane overrides the pins while it sends a frame |
| SM1 | `eth10_flp_rx` (link status), or `eth10_rxq` (frame queue: re-arms the lane and reports each frame) |
| SM2 quarter | transmit buffer (SM2 stopped) |
| SM3 quarter | receive buffer (SM3 stopped) |

**Configuration** (`pweth10.lane_setup_eth10`):

| register | value | meaning |
|---|---|---|
| LMODE | `0x0601_0892` | Manchester, TX appends 4-byte FCS after the 8 preamble bytes, half-bit = 2 clocks, RX edge window 6 half-clocks |
| LPINS | `0x0010_0528` | TD+ = uo0, TD- = uo1 = !TD+, RD = ui0 |
| LSYNC / LSMASK | `0xD555_0000` / `0xFFFF_0000` | the last preamble byte and the SFD (newest bit in bit 31) |
| LEOP | `0x0007_0019` | TP_IDL: TD+ high for 6 half-bits (300 ns); RX frame ends after 7 clocks without an edge |
| LCRC* | reset values | IEEE CRC-32 |

**Transmit.** The host writes preamble + SFD + frame into the TX quarter and writes LTX; the lane appends the FCS
and TP_IDL, then hands the pins back to SM0. Frames shorter than 60 bytes are padded by the driver.

**Receive.** Armed with LRX, the lane hunts for the sync word, then writes the frame and FCS into the RX quarter and
sets LSTAT: done, CRC good, overflow, and the bit count. The clock recovery accepts a mid-bit edge in a window
around its prediction and moves the prediction by half the error, so the sender's +-100 ppm and edge jitter do not
accumulate.

**Host loop: answer ARP and ping.**

```python
import pweth10 as e
e.lane_setup_eth10(pw)
me, ip = bytes.fromhex("020000000001"), bytes([192, 168, 1, 50])
e.arm_receive(pw)
while True:
    r = e.poll_frame(pw)
    if r is None:
        continue
    frame, ok, ovf = r
    e.arm_receive(pw)
    if not ok:
        continue
    reply = e.arp_reply(frame, me, ip) or e.icmp_echo_reply(frame, me, ip)
    if reply:
        e.send_frame(pw, reply)
```

With one receive buffer, a frame that arrives while the host is still reading the previous one is missed (the lane
is not armed). Broadcast-heavy networks will lose frames; `ping` on a quiet link works. `eth10_rxq` moves the
re-arm into SM1, which shortens the blind window but does not remove it.

**Tests** (golden model, `fast serial lane` testset; RTL `test_lane_eth10_loopback`):

- transmit while SM0 sends NLPs on the same pins; the 802.3 receiver model checks TD- = !TD+, every half-bit,
  TP_IDL >= 250 ns, and the FCS;
- receive 64 / 300 / 1000-byte frames at +-100 ppm with +-10 ns random jitter per edge (the measured limit is about
  +-13 ns); a bad FCS is flagged; a 1100-byte frame sets overflow and keeps the first 1024 bytes;
- three frames through `eth10_rxq`;
- RTL: TX looped back into RX, both clock edges sampled by `project.v`.

**Hardware.** As in section 8, but the receive comparator must be fast: under 10 ns propagation skew between rising
and falling outputs, since that skew is edge jitter to the lane. The 50 ohm series resistors give about 1.6 V
differential, below the 2.2 V minimum of 802.3: that is out of specification, and whether a given switch accepts it
has not been tested. Use about 25 ohm for full amplitude. The TT output pads' edge rate is the main analogue
unknown.

## 11. The short way: the protocol compiler

Everything in this tutorial (the link-pulse program with its MHZ timing, the receive queue, the lane registers,
the buffer quarters) is what the `eth10` generator of the protocol compiler emits
([PROTOCOL_COMPILER.md](PROTOCOL_COMPILER.md)):

```
$ cat examples/protocols/ethernet.json
{"clock_hz": 40000000,
 "channels": [{"name": "eth", "protocol": "eth10", "pins": {"td_p": "uo0", "td_n": "uo1", "rd": "ui0"}, "rx_queue": true}]}
$ julia --project=<env> jx/pwc/pwc.jl examples/protocols/ethernet.json -o eth/
SM0: eth/link (22 instructions)
SM1: eth/rxq (13 instructions)
```

`eth/image.json` holds the register writes, including `LMODE 0x06010892`, `LPINS 0x00100528` and `LEOP 0x00070019`
derived in section 10; `jx/test_compiler.jl` sends and receives frames with the compiled image. `pw.load_image()`
in `tools/pwhost.py` loads it, and `tools/pweth10.py` works unchanged on top.

## 12. Property checking

To check properties of these programs (the transmitter's bit time, the receive queue's FIFO protocol) from the ISA
semantics in Lean to the RTL, see [FORMAL.md](FORMAL.md): Lean theorems on the program, tick-exact conformance with
the Julia golden model, replay on the RTL, and program-independent RTL invariants proved with SymbiYosys. The RTL to
gate-level step is still checked by simulation (trace replay); the formal equivalence proof does not finish yet.
