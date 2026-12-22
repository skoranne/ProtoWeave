# Radio mode (silicon 4.8)

Two ProtoWeave chips exchange data without a wire between them: one keys a carrier from its ring oscillator onto a
pad, the other detects that carrier on an input pin. The carrier is on/off keyed by any pin a state machine or the
lane drives, and the detector's result is a virtual pin, so the protocols themselves do not change: a UART program
that wrote to a pad writes to the key, and one that read a pad reads the virtual pin.

This is on the branch `radio/ro-link`, not in the submission (`main`, `silicon/v4.7`): it changes the core, and with it
the 8x4 tile closes timing at 45.45 MHz (22 ns), not at 50 MHz (Results).

## Is it practical

| Part | Verdict |
|---|---|
| Transmit | Practical. A ring oscillator of standard cells, an AND gate and a pad are a transmitter; the pad supply sets the swing. |
| Tuning | Practical, and needed. The ring's frequency differs 2.4 : 1 between the fast and the slow corner, so each chip measures its own oscillator against its crystal clock and corrects it. One step is 1.1 % at 13.56 MHz. |
| Receive, logic | Practical. A counter over a window tells a carrier of the right frequency from noise and from other transmitters. |
| Receive, sensitivity | The limit. A digital input pad is a comparator with a fixed threshold, not a radio front end: the antenna voltage has to swing across that threshold. |
| Fit in the 8x4 tile | Yes at 45.45 MHz (22 ns clock): the whole flow passes. Not at 50 MHz: the slow-corner setup check fails by about 1 ns, because the tile was nearly full without it. |
| Range | Estimated, not measured: centimetres to a few tens of centimetres with two tuned loops and passive parts only (the regime of NFC, same band). Metres need a comparator or a transistor ahead of the input pin. |

What is established here is the logic, by simulation at three levels (golden model with two chips, generated RTL by
trace replay, top level with the oscillator in cocotb), and the oscillator's frequency range from the routed layout. What is not: everything analog. The
pad's threshold, hysteresis and bandwidth, the oscillator's drift with temperature and supply, and the field
strength have not been measured, and no silicon exists. The air in the tests is a model of the detector's input.

## Hardware

**Ring oscillator** (`src/pw_ro.v`, instance `osc`): one NAND gate (the enable) and IHP `sg13cmos5l_dlygate4sd3_1`
delay cells in a loop: 24 fixed, and eight segments of 1, 2, 4 ... 128 cells, each taken or bypassed by one bit of
TUNE. 279 delay cells, 8 multiplexers, 4,700 um2. It is the only part of ProtoWeave that is not generated from the
Julia source: it is not a function of a clock.

Half period = (12.9 + 0.394 TUNE) ns at the typical corner. These are the cell and wire delays of the routed layout,
summed round the loop from the post-layout SDF (`tools/timing/ro_freq.jl`):

| Corner | TUNE = 0 | TUNE = 255 | TUNE for 6.78 MHz | TUNE for 13.56 MHz |
|---|---|---|---|---|
| fast, 1.32 V, -40 C | 57.8 MHz | 6.49 MHz | 242 | 100 |
| typical, 1.20 V, 25 C | 38.8 MHz | 4.41 MHz | 159 | 62 |
| slow, 1.08 V, 125 C | 24.3 MHz | 2.77 MHz | 83 | 28 |

Every corner reaches 6.5 to 24.3 MHz, which holds the ISM bands at 6.78 and 13.56 MHz (6.78 MHz with little room at
the fast corner). One step of TUNE is 1.1 % at 13.56 MHz. The resizer is told not to touch the ring
(`RSZ_DONT_TOUCH_RX`), so one of its nets has a slow edge (0.43 ns against the 0.30 ns limit, typical corner); that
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

All reset to 0: the oscillator is off, the pads and virtual pins are as in 4.7. VERSION (`0x487`) reads `0x00040800`.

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
  frequency), or pad P alone into a wire. The pad then drives a few milliamperes at the carrier frequency.
- **Receive**: the same or a second loop, resonant, coupled through a capacitor to an input that a divider holds
  just below the pad's threshold. The gap between bias and threshold is the sensitivity; it has to be more than the
  noise at the pin.
- **Emission**: the carrier is a square wave with harmonics at every odd multiple. Keeping the fundamental in an
  ISM band and the loop small is the user's responsibility; so is the local regulation.

## Verification

| Level | What | Result |
|---|---|---|
| Golden model, `jx/test_radio.jl` | registers; hold-off; tuning at three corners and two clock rates; carrier and complement on the pads; band, filter, carrier sense; two chips with rings 47 % apart and clocks 150 ppm apart, UART both ways at 115200 baud on a shared antenna with noise; a detuned and a weak transmitter; 9-bit parity UART on 6.78 MHz from a compiled spec | 63 of 63 |
| Golden model, the other test files | unchanged behaviour with the radio off | all pass |
| Generated RTL, `jx/trace_equiv.jl` | every output on every clock: the radio tests' traces (`PW_TESTS=jx/test_radio.jl`), and those of `test_protocols.jl` on the new core | 18 traces, 4.32 M clocks, and 55 traces, 8.83 M clocks: 0 mismatches |
| Top level, `test/test.py::test_radio` | `project.v` with the behavioural oscillator: tune, carrier measured on the pad in simulator time, UART through pad, wire, input, detector, virtual pin | passes (10 of 10 with the nine older tests) |
| Gate level | not possible with the oscillator on: the cells' functional models have no delay, so the loop would not advance time. The test is skipped there; the other tests run with the loop in the netlist and off | 9 of 9 pass, 1 skipped |

## Results of hardening

LibreLane 3.1.0rc1, the Tiny Tapeout flow, run locally (spark-bc08). The only setting varied is the hold margin of the
timing repair after global routing (`GRT_RESIZER_HOLD_SLACK_MARGIN`). Worst slack after routing, with the number of
violating endpoints:

| Build | Margin | Hold, fast corner | Setup, slow corner | Routing DRC | LVS, antenna |
|---|---|---|---|---|---|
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

So the radio cannot be added to the 8x4 tile at no cost. The cost taken here is the clock: at 22 ns (45.45 MHz,
`src/config.json`, `info.yaml`) the timing-driven placement has room again, the hold repair after global routing needs
807 buffers instead of 2,019, and the flow completes with every check met. Hold does not depend on the period, and its
slack differs from run to run by more than the margin moves it (+0.074 ns and +0.052 ns at 22 ns with margins of 0.10
and 0.15 ns, +0.005 ns at 23.5 ns with 0.10 ns): each of these runs is one placement, and a hold slack of 0.05 ns is
what the flow gives here, not a figure to tune further with that margin. Everything in the chip
scales with the clock (the state machines' dividers, the lane, the detector's window counts): a host passes 45.45 MHz
where it passed 50 MHz. The alternatives, not tried: free about 3 % of the cells elsewhere, or a smaller radio
(narrower counters, write-only settings, a key from the virtual pins only: perhaps a third less logic).

## Limits

- No silicon, no analog simulation. The frequency table is from library delays; routing adds to them.
- The ring's frequency moves with temperature and supply. Retune when the count read back in SRC_RO mode has left
  the receiver's band; a receiver band of +/- 25 % leaves room.
- On/off keying only. Frequency-shift keying would need the ring's length changed while it runs, which the ring
  does not allow.
- One carrier, one detector per chip: half duplex.
