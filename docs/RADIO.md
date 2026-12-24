# Radio mode (silicon 4.8)

Two ProtoWeave chips exchange data without a wire between them: one keys a carrier from its ring oscillator onto a
pad, the other detects that carrier on an input pin. The carrier is on/off keyed by any pin a state machine or the
lane drives, and the detector's result is a virtual pin, so the protocols themselves do not change: a UART program
that wrote to a pad writes to the key, and one that read a pad reads the virtual pin.

It came with version 4.8, is part of 4.9 unchanged in its logic, and closes timing in the 8x4 tile at 22 ns (45.45 MHz) at the
slowest corner (Results).
The link has been simulated from the RTL of two chips down to the extracted layout of the transmitter
([below](#the-link-in-three-stages)); there is no silicon, antenna or board.

## Is it practical

| Part | Verdict |
|---|---|
| Transmit | Practical. A ring oscillator of standard cells, an AND gate and a pad are a transmitter; the pad supply sets the swing. |
| Tuning | Practical, and needed. The ring's frequency differs 2.4 : 1 between the fast and the slow corner, so each chip measures its own oscillator against its own clock and corrects it. One step is 1.1 % at 13.56 MHz. |
| Receive, logic | Practical. A counter over a window tells a carrier of the right frequency from noise and from other transmitters. |
| Receive, sensitivity | The limit. A digital input pad is a comparator with a fixed threshold, not a radio front end: the antenna voltage has to swing across that threshold. |
| Fit in the 8x4 tile | Yes. 4.8 closed at 50 MHz in one run, by 0.69 ns; 4.9 is constrained to 45.45 MHz at the slowest corner which leaves margin for that. |
| Range | Simulated, not measured: about 6 cm with a fixed bias divider, 9 cm with a trimmed one, for two tuned 25 mm loops and passive parts only; nothing at 20 cm. More needs a comparator or a transistor ahead of the input pin. |

What is established here, all by simulation: the logic at three levels, the ring and the pads as transistors, and data
crossing between two chips through a pair of coupled loops. What is not: anything measured, and the field of a real
antenna; distances below come from a textbook coupling formula.

## Hardware

**Ring oscillator** (`src/pw_ro.v`, instance `osc`): one NAND gate (the enable) and IHP `sg13cmos5l_dlygate4sd3_1`
delay cells in a loop: 24 fixed, and eight segments of 1, 2, 4 ... 128 cells, each taken or bypassed by one bit of
TUNE. 279 delay cells, 8 multiplexers, 4,700 um2. It is the only part of ProtoWeave that is not generated from the
Julia source: it is not a function of a clock.

Half period = (10.7 + 0.38 TUNE) ns at the typical corner. These are the cell and wire delays of the routed layout,
summed round the loop from the post-layout SDF (`tools/timing/ro_freq.jl`):

| Corner | TUNE = 0 | TUNE = 255 | TUNE for 6.78 MHz | TUNE for 13.56 MHz |
|---|---|---|---|---|
| fast, 1.32 V, -40 C | 69.3 MHz | 6.93 MHz | 255 (6.93 MHz) | 115 |
| typical, 1.20 V, 25 C | 46.6 MHz | 4.69 MHz | 168 | 69 |
| slow, 1.08 V, 125 C | 29.2 MHz | 2.94 MHz | 95 | 32 |

These are the figures of the submitted 4.9 layout (4.8's were within 3 %, with TUNE 69 and 33 for 13.56 MHz at the
typical and slow corners); each chip's TUNE will differ a little (the host measures it). The SDF sums come out about 1 %
faster than the transistor-level simulation of the same routed ring (stage 3 below). The first radio build had longer wires in the ring and ran 7 % slower at
TUNE 62; the behavioural models (`src/pw_ro.v`, `jx/pw_sim.jl`) keep its constants, 12.9 + 0.394 TUNE. Every corner
reaches 6.9 to 30 MHz. One step of TUNE is 1.1 % at 13.56 MHz. The resizer is told not to touch the ring
(`RSZ_DONT_TOUCH_RX`; from 4.9 on ordinary buffers stand in front of its control inputs, so that the long wires to them can
be repaired), so one of its nets has a slow edge (0.43 ns against the 0.30 ns limit, typical corner); that
adds to the delay and is in the numbers above.

TUNE may only change while the ring is stopped, and the ring must stay stopped longer than its loop delay, or a
second edge could be left travelling round it. The core does this itself: a write to CTRL or TUNE holds the enable
low for 31 clocks. The enable comes from a flip-flop.

**Carrier path**: the oscillator output goes into the core as an input and from there to the pads through
combinational logic (`pad_out` in `jx/pw_core.jl`), so the pad carries the oscillator itself and not a 50 MHz sample
of it. While the key is on, pad P is the oscillator and pad N (optional) its complement; both are low while it is
off. A loop or a dipole between P and N sees twice the pad swing and no DC.

**Detector**: the selected input goes through the core's two synchronisers (rising and falling clock edge: two
samples per clock). The detector counts level changes over a window of W = 16 << WEXP clocks; a carrier of frequency
f gives 2 f W / f_clk of them. The window result is "carrier" when the count is in [LO, HI]. Counting changes rather
than detecting activity matters: an input biased at its threshold toggles on noise alone, more often than the carrier
does, and another transmitter toggles it at its own rate. Options: FILT (two equal windows before the result
changes: a window that holds the start or end of a carrier can have any count), MUTE (ignore this chip's own key, and
HANG more windows after it, while the antenna rings down).

With the oscillator as the detector's source (SRC_RO), CNT is the oscillator's frequency in units of
f_clk / 2W: that is how the host tunes it.

**Cost** at synthesis: 146 flip-flops, 9 clock gates, the ring, and about 600 gates of logic: 18,400 um2, 3.2 % more
than 4.7. What that does to place and route is in Results.

## Registers (`0x4C0 + r`)

| r | Name | Bits |
|---|---|---|
| 0 | CTRL | [0] OSC oscillator on, [1] TX, [2] RX, [3] KEY_INV carrier while the key pin is low, [4] OUT_INV result pin low while a carrier is present, [5] MUTE, [6] FILT, [7] N_EN pad N on, [8] SRC_RO detector counts the oscillator, [9] CW carrier on regardless of the key |
| 1 | TUNE | [7:0] ring length; larger is slower |
| 2 | PINS | [3:0] pad P (0-14), [7:4] pad N, [12:8] key pin (0-31), [19:16] receive input (0-7 uio, 8-12 ui0-4), [22:20] v: result on virtual pin 24 + v |
| 3 | WIN | [2:0] WEXP, [6:4] HANG |
| 4 | BAND | [12:0] LO, [28:16] HI |
| 5 | STAT | [12:0] CNT of the last window, [16] carrier, [17] carrier seen since the last write to STAT, [18] oscillator running, [19] key. Read only; any write clears [17] |

All reset to 0: the oscillator is off, the pads and virtual pins are as in 4.7. VERSION (`0x487`) reads `0x00040900`.

## Using it

1. **Tune** once per chip: `rf_tune!(sim, 13.56)` (Julia, `jx/peers_radio.jl`) or `pwradio.tune(pw, 13.56e6)`
   (Python, `tools/pwradio.py`). Eight to ten measurements of one window each.
2. **Set the link up before the receiving state machine starts.** The result pin is low until RX is on, which a UART
   reads as a start bit.
3. Load the programs with the transmitter's output as the key and the result pin as the receiver's input.

From the protocol compiler the link is a channel like any other, and uses no state machine:

```json
{"clock_hz": 50e6, "channels": [
  {"name": "air", "protocol": "radio", "pins": {"p": "uio0", "n": "uio1", "key": "v6", "rx": "ui0", "out": "v2"},
   "carrier_hz": 13.56e6},
  {"name": "t", "protocol": "uart_tx", "pins": {"tx": "v6"}, "baud": 115200},
  {"name": "r", "protocol": "uart_rx", "pins": {"rx": "v2"}, "baud": 115200}]}
```

The image holds PINS, WIN, BAND and CTRL; TUNE stays what the host set, since it differs from chip to chip.

**Bit rate.** A level change of the result pin is up to two windows late (three with FILT) and the antenna rings
for its own time. At 13.56 MHz the shortest useful window is 32 clocks (17 level changes, band 13 to 22), which carries
115200 baud with margin: one bit is 13 windows. The key and the result are levels, so any protocol with one line per
direction goes through; wired-AND buses are untested.

**Carrier sense.** The result pin is a pin: a state machine can `wait` on it before it transmits.

## Board

Not built. What the design assumes:

- **Transmit**: pads P and N across a series-resonant loop (a few turns of 2 to 3 cm, with a capacitor for the carrier
  frequency), or pad P alone into a wire. With the 30 mA pads and the loop
  simulated below that is 22 mA peak and 52 mW from the 3.3 V supply; a 4 mA pad gives 6 mA peak.
- **Receive**: the same or a second loop, resonant, coupled through a capacitor to an input that a divider holds
  just below the pad's threshold. The gap between bias and threshold is the sensitivity; it has to be more than the
  noise at the pin.
- **Do not place the loops too close.** Below about 3 cm (k above 0.017) the receiving loop swings beyond the pad's
  supply rails: at k = 0.03 the benches show -1.1 to +4.4 V, with the pad's clamp diodes left out of the model. A chip's own
  transmit loop beside its receive loop does the same, and MUTE does not protect the pad. Put a series resistor and a
  clamp at the input.
- **Emission**: the carrier is near 13.56 MHz but **cannot be kept inside the ISM allocation** (13.553 to 13.567 MHz):
  one TUNE step is 1.1 %, ten times that width, and 1 K moves it by 0.14 %. The carrier is a square wave, so it has
  harmonics at every odd multiple. Use it on a shielded bench or within the local limits for unlicensed low-power
  emission; that is the user's responsibility.

## Verification

| Level | What | Result |
|---|---|---|
| Golden model, `jx/test_radio.jl` | registers; hold-off; tuning at three corners and two clock rates; carrier and complement on the pads; band, filter, carrier sense; two chips with rings 47 % apart and clocks 150 ppm apart, UART both ways at 115200 baud on a shared antenna with noise; a detuned and a weak transmitter; 9-bit parity UART on 6.78 MHz from a compiled spec | 63 of 63 |
| Golden model, the other test files | unchanged behaviour with the radio off | all pass |
| Generated RTL, `jx/trace_equiv.jl` | every output on every clock: the radio tests' traces (`PW_TESTS=jx/test_radio.jl`), and those of `test_protocols.jl` on the new core | 18 traces, 4.32 M clocks, and 58 traces, 20.35 M clocks: 0 mismatches |
| Top level, `test/test.py::test_radio` | `project.v` with the behavioural oscillator: tune, carrier measured on the pad in simulator time, UART through pad, wire, input, detector, virtual pin | passes (10 of 10 with the nine older tests) |
| Gate level | not possible with the oscillator on: the cells' functional models have no delay, so the loop would not advance time. The test is skipped there; the other tests run with the loop in the netlist and off | 9 of 9 pass, 1 skipped |
| Mixed signal, transistors, extracted layout | the link between two chips, next section | "BANSHEE" received |

## The link in three stages

Stages 1 and 2 were run on version 4.8; version 4.9 has the same radio logic. Stage 3 was run on the submitted 4.9 layout
(GitHub's build of commit `6cfad08`, the GDS that goes to Tiny Tapeout).

The order is that of an analogue design: settle the protocol with behavioural models, replace the models by transistors,
then add the layout. The message is `BANSHEE`, seven UART bytes at 115200 baud on a 13.6 MHz carrier. Chip A's ring is
15 % fast and chip B's 25 % slow (each tuned), and chip B's clock is 150 ppm off and out of phase.

| | stage 1: mixed signal | stage 2: before layout | stage 3: after layout |
|---|---|---|---|
| files | `analog/ams/` | `analog/link_cosim.jl` | `analog/post_layout.jl` |
| chips | RTL of both (`project.v`, `pw_core.v`), programmed through their SPI pins | golden model, equal to the RTL by trace replay | golden model |
| ring | behavioural | the model's constants | 289 cells as transistors with extracted RC, one burst; its period and duty for the message |
| gates from ring to pad | RTL | golden model (no delay) | 16 cells as transistors with extracted RC, one burst; their edge delays for the message |
| output pads, input pad | Verilog-A, fitted to the pad benches | PDK transistors (30 mA pads) | PDK transistors |
| loops | Verilog-A, coupled inductors | coupled inductors | coupled inductors |
| simulator | ngspice with Icarus Verilog inside (`d_cosim`) and OpenVAF | ngspice | ngspice |

The loops are 1 uH with Q = 50, the transmitter's in series resonance with 100 ohm between pads P and N, 5 pF of board
at each pad; the receiver's input is biased 20 mV below its threshold with 5 mV rms of noise on the bias. No simulator
in the tool image takes full Verilog-AMS, so stage 1 joins Verilog and Verilog-A in one ngspice run.

### Stages 1 and 2: does the message arrive?

| coupling k | distance for 25 mm loops (formula) | signal at the input pad | stage 1: chip B's host reads | stage 2: chip B decodes |
|---:|---:|---:|---|---|
| 0.003 | about 6 cm | 283 mV | not run | `BANSHEE`, no framing error |
| 0.001 | about 9 cm | 94 mV | `BANSHEE` | `BANSHEE`, no framing error |
| 0.0001 | about 20 cm | 9 mV | nothing | nothing |

The last row is meant to fail: the signal is smaller than the bias offset. In stage 1 the answer is what chip B's host
reads from the RX FIFO over SPI.

![One byte: UART line of chip A, its pad, the input pad of chip B, its output, the detector](radio/link_byte.svg)

*Stage 2, the byte `S`. The detector follows the line 1.5 to 3 us late: the loop needs 1.2 us to ring up and rings down
through the threshold for about 2 us, and the detector wants two equal windows. A bit is 8.7 us.*

![The first microseconds of the start bit](radio/link_start.svg)

*Stage 2, the start of the carrier. The pad's swing is not a clean square: the loop's current pulls it (22 mA peak).*

### Pads (`analog/pad_spice.jl`)

- The input pad has no hysteresis (below 0.2 mV) and follows a 0.5 mV sine at 40 MHz when biased exactly at its
  threshold. So the bias decides the sensitivity, not the pad (noise aside): an input biased 10 mV below its threshold needs 10 mV.
- The threshold is 1.653 V at 3.3 V, 1.491 V at 3.0 V and 1.818 V at 3.6 V (within 1 % of half the I/O supply), and moves by 74 mV
  from -40 to 125 C and by +/- 55 mV with skewed transistors. A fixed divider therefore has to leave about 100 mV, or be
  trimmed: with 100 mV the k = 0.001 signal is lost in the benches. The 9 cm row needs a trimmed bias.
- The receiving loop is much narrower than the detector's band. A transmitter 1 % high loses 16 % of the signal, 2 % loses
  half and 5 % loses 78 %. Drift does the same: at k = 0.001 the 94 mV fall below the 20 mV bias offset at about 4.6 %, which is
  33 K or 33 mV of core supply. So the host should measure the ring (SRC_RO) and retune when it has moved by about 1 %,
  not when the detector's band is left.

### Stage 3: after layout

The netlist of the routed chip gives the ring (289 cells) and the 14 gates between it and the two pads; the SPEF gives 1.5 pF
and 687 resistors on their nets. They are simulated for one 1 us burst of the key, with a time step of at most 0.1 ns. That gives the
period, the duty cycle and the delay of every edge; `link_cosim.jl` then sends the whole message with those edges through
the pads and loops, since simulating the ring for the 0.7 ms of the message is out of reach.

| transistors | TUNE | carrier | from the layout's SDF | high time, P / N | ring to output, rise / fall of P, rise / fall of N | signal at the input pad, k = 0.001 | chip B decodes |
|---|---:|---:|---:|---:|---:|---:|---|
| typical, before layout | 76 | 13.49 MHz | | 51.3 / 48.4 % | 0.59 / 0.51, 0.64 / 0.52 ns | not run | |
| typical, 1.20 V, 25 C | 68 | 13.57 MHz | 13.71 MHz | 50.1 / 47.9 % | 1.85 / 1.06, 2.19 / 1.53 ns | 120 mV | `BANSHEE`, no framing error |
| slow, 1.08 V, 125 C | 32 | 13.37 MHz | 13.54 MHz | 49.6 / 47.3 % | 2.98 / 1.70, 3.52 / 2.49 ns | 67 mV | `BANSHEE`, no framing error |
| fast, 1.32 V, -40 C | 114 | 13.53 MHz | 13.68 MHz | 50.2 / 48.6 % | 1.20 / 0.70, 1.42 / 1.01 ns | 145 mV | `BANSHEE`, no framing error |

TUNE was set per corner by interpolating a sweep of three settings on the same layout (transistors, extracted RC) to 13.56 MHz. The signal is
the largest excursion of chip B's input pad from that corner's threshold during the fourth byte.

![After layout: key, ring, and the two pad signals](radio/post_layout_start.svg)

The wires slow the loop by about seven steps of TUNE (at TUNE 76 the routed ring gives 12.55 MHz, against 13.49 MHz
before layout). The gates to the pads add 1 to 3.5 ns and a few tenths of a nanosecond between P and N, against a period
of 74 ns. The carrier starts and stops within 3 ns of the key; the pulse at either end can be short (7.8 ns at the
shortest), which the loop does not notice. Each corner uses its own pads, supplies,
and a bias set 20 mV below that corner's threshold. The signals differ mostly by how near the tuned carrier is to the
loops' 13.56 MHz (1.4 % low at the slow corner) and by the strength of the pads.

Not in any stage: jitter of the ring, supply noise from the chip's own logic, the package, the Tiny Tapeout multiplexer
between the tile and the pads, which pad cell the shuttle uses, interference, and a real antenna. ngspice's Verilog
bridge reports that it was called back in time 222 times in stage 1, by at most 0.4 ns: an edge at chip B's input can
be that much off, against 20 ns between samples.

## Results of hardening

LibreLane 3.1.0rc1, the Tiny Tapeout flow, run locally except the first row, which is GitHub's build of the submitted commit. The first four rows are without the FIX engine; the others are
the history on the core that still had the FIX engine, and explain why that engine and the radio did not fit together. The only setting varied is the hold margin of the
timing repair after global routing (`GRT_RESIZER_HOLD_SLACK_MARGIN`). Worst slack after routing, with the number of
violating endpoints:

| Build | Margin | Hold, fast corner | Setup, slow corner | Routing DRC | LVS, antenna |
|---|---|---|---|---|---|
| **4.9: this repository, 22 ns clock, GitHub `gds` workflow (the submitted GDS)** | 0.30 ns | **+0.23 ns** | **+0.19 ns** | 0 | pass: flow complete, precheck passes |
| 4.9, the same sources, local run | 0.30 ns | +0.20 ns | +3.08 ns | 0 | pass: flow complete, precheck passes |
| 4.9, 20 ns | 0.15 ns | +0.042 ns | -0.73 ns | 0 | fails setup at the slow corner |
| 4.8, radio, no FIX engine, 20 ns | 0.15 ns | **+0.089 ns** | **+0.69 ns** | 0 | pass: flow complete, precheck passes |
| 4.7 (`421f10f`) | 0.05 ns | -0.041 ns (3) | +2.13 ns | 0 | pass |
| 4.7 | 0.15 ns | +0.133 ns | +2.00 ns | 0 | pass |
| 4.8, radio | 0.05 ns | -0.182 ns (20) | -0.95 ns (40) | 0 | pass |
| 4.8, radio | 0.10 ns | +0.010 ns | -1.05 ns (44) | 0 | pass |
| 4.8, radio | 0.15 ns | -0.054 ns (7) | -1.68 ns (50) | 0 | pass |
| 4.8, radio, **22 ns clock** | 0.10 ns | +0.074 ns | +1.15 ns | 0 | pass: flow complete, precheck passes |
| 4.8, radio, 22 ns clock | 0.15 ns | +0.052 ns | +0.77 ns | 0 | pass: flow complete |
| 4.8, radio, 23.5 ns clock | 0.10 ns | +0.005 ns | +3.99 ns | 0 | pass: flow complete |

The radio adds 1,813 cells before placement (4.5 %: 289 in the ring, 146 flip-flops, the rest logic). That is enough to
move the tile from routable to congested:

| | 4.7 | 4.8, radio |
|---|---|---|
| Placement density (cells with padding / free area) | 76.1 % | 78.7 % |
| Global route: usage, overflow | 55.2 %, 0 | 62.2 %, 358 |
| Routed wire | 2.46 M um | 2.80 M um |
| Timing-repair buffers | 8,570 | 10,861 |

With congestion the delays after routing are 1 to 1.4 ns longer than the timing repair estimated in the slow corner,
and the hold repair needs three to five times as many buffers after global routing (1,726 against 355 at 0.05 ns). The failing setup path is not in
the radio: it is in the learned protocol engine, with nine hold-delay cells on it that the repair placed when its
estimate still had room. The ring itself came through as drawn (289 cells, LVS clean, not buffered or resized).

At 22 ns the timing-driven placement had room again and the flow completed. Removing the FIX engine (18 % of the cell
area) gave 4.8 the same room at 20 ns in one run (+0.69 ns, against +2.37 ns without the radio). 4.9, placed anew, missed 20 ns by
0.73 ns, so the constraint went back to 22 ns.

## The ring as transistors, and self-heating

The ring is the one analogue thing on the chip, so it is simulated as transistors: ngspice with the IHP SG13CMOS5L
models, the PDK's transistor netlists of the cells, the loop as instantiated (the gate, 24 + 255 delay cells, 8
multiplexers, the output buffer) and on every loop net the wire capacitance of the routed layout, from its SPEF
(`analog/ro_spice.jl`, `analog/run_spice.sh`). Not in it: wire resistance, supply noise, mismatch.

**Frequency** at the end points and at the setting for 13.56 MHz, on the layout of the first radio build (2.8 pF of wire in
the ring; the present one has 1.2 pF):

| transistors | supply | temp | TUNE | ngspice | from that layout's SDF | supply current | energy per period |
|---|---:|---:|---:|---:|---:|---:|---:|
| fast | 1.32 V | -40 C | 0 | 56.84 MHz | 57.8 MHz | 894 uA | 20.8 pJ |
| fast | 1.32 V | -40 C | 100 | 14.00 MHz | 13.56 MHz | 227 uA | 21.4 pJ |
| fast | 1.32 V | -40 C | 255 | 6.69 MHz | 6.49 MHz | 102 uA | 20.2 pJ |
| typical | 1.20 V | 25 C | 0 | 38.01 MHz | 38.8 MHz | 513 uA | 16.2 pJ |
| typical | 1.20 V | 25 C | 62 | 13.63 MHz | 13.56 MHz | 187 uA | 16.5 pJ |
| typical | 1.20 V | 25 C | 159 | 6.94 MHz | 6.78 MHz | 87 uA | 15.0 pJ |
| slow | 1.08 V | 125 C | 0 | 23.70 MHz | 24.3 MHz | 283 uA | 12.9 pJ |
| slow | 1.08 V | 125 C | 28 | 13.50 MHz | 13.56 MHz | 163 uA | 13.0 pJ |
| slow | 1.08 V | 125 C | 100 | 5.92 MHz | | 70 uA | 12.7 pJ |

The SDF column is that layout's SDF. The two methods agree within 3 %, which is what the comparison is for; the
tuning table above is of the present layout.

**The energy per period does not depend on TUNE.** Every delay cell toggles in every period, whether its segment is
in the loop or bypassed: each segment's chain is driven from the segment's input in both cases. The ring's power is
therefore its frequency times 21 pJ (fast corner; about 16 pJ at 1.20 V): 1.2 mW at 57 MHz, 0.2 mW at 13.56 MHz.
Gating the bypassed chains would save most of it at low TUNE; it is not done.

**What moves the carrier** (the whole ring at TUNE 62, typical transistors; a 5-stage ring of the same cell,
`analog/ro_tempco.jl`, gives the same within 5 %):

| quantity | effect on the carrier | in TUNE steps (1.1 % each at 13.56 MHz) |
|---|---:|---:|
| temperature | -0.141 % per K | -40 to 125 C: 23 %, 21 steps |
| core supply | +1.39 % per 10 mV | 1.14 to 1.26 V: 17 %, 15 steps |
| transistors, supply and temperature, fast / slow corner against typical | x 1.48 / x 0.63 | the reason for tuning each chip |

**Self-heating** (`analog/self_heating.jl`). The transistor models of the PDK (PSP for the 1.2 V devices) have no
thermal node, so ngspice knows temperature only as one global number; what follows is a lumped estimate from the
simulated power and the temperature coefficient, not an electro-thermal simulation.

- *No hot spot.* The ring is not a block in the layout: the placer spread its 289 cells over the right half of the die (x
  from 508 to 1717 um, y from 4 to 703 um). One cell dissipates 0.78 uW at 13.6 MHz; with the spreading resistance of a
  16 um2 source on silicon (730 K/W) that is 0.6 mK above the die. The ring sees the die's temperature, not its own.
- *Listening.* The core's 14.7 mW (the flow's figure, typical corner) through a junction-to-ambient resistance of 35 K/W (a
  QFN with exposed pad on a board: 25 to 45) is 0.5 K above ambient: the carrier sits 0.07 % low.
- *Transmitting.* The ring adds 0.2 mW, the two pad drivers much more: with the loop of the benches they draw 15.9 mA
  from 3.3 V, of which 28 mW go into the 100 ohm resistor on the board and about 24 mW stay on the die. That is another
  0.9 K with the carrier on without a pause and half of it when keyed with data: the carrier moves by 0.12 %, a ninth of
  a TUNE step, over the time the die takes (about 1 ms) and then the package and board (seconds to minutes). Within one
  bit (8.7 us) nothing moves, so the carrier does not chirp with the data.
- *What matters more.* 10 mV on the core supply moves the carrier as much as 10 K. The regulator's tolerance and the drop
  in the supply decide where the carrier is; self-heating does not. A retune at about 1 % of change
  covers both.

Consequences for the next build: place the ring as one block (shorter loop wires, a defined neighbourhood), and
give it a quiet supply before worrying about temperature.

## Limits

- No silicon, no antenna, no board. The link is simulated, with ideal loops and a coupling factor instead of a field.
- The reach depends on a bias held close to the input's threshold, which moves with supply, temperature and process.
- The ring's frequency moves with temperature and supply: measure it in SRC_RO mode and retune at about 1 % of change.
- On/off keying only. Frequency-shift keying would need the ring's length changed while it runs, which the ring
  does not allow.
- One carrier, one detector per chip: half duplex.
