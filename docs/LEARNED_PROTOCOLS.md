# Learned protocols: a feasibility study

**Question.** Can the chip learn a protocol from examples? In training mode it watches a device
(the *teacher*) answer a master. In run mode it answers in the teacher's place.

**Answer.** In simulation, yes, for the reactive part of I2C, CAN and USB low speed, with these conditions:

- The teacher here is a simulated device model. No silicon exists and nothing has run on hardware.
- The engine needs a third pin that tells it when the teacher is driving.
- All three protocols were learned in the stand-alone model study. The test inside the core covers USB low speed
  only (12 transactions).

Some of the learning happens on chip and some on the host:

- **On chip:** the timing, the frame sync pattern and the response tables.
- **On the host:** a handful of hyper-parameters, chosen by a small search over validation traffic.

The engine is written in JuliaXLS style (`jx/learn/lpe.jl`) and compiled to Verilog (`jx/learn/rtl/lpe_core.v`):

| | |
|---|---|
| Std-cell area | 55,400 µm² (about 20% of the core's 271,000 µm²) |
| Flip-flops | 519 |
| Slow-corner slack (22 ns, before layout) | +3.9 ns |
| SRAM | two quarters of the 1024x32 SRAM |

It is now **integrated in the core** (version 0x00040400, see [On the chip](#on-the-chip)). Run J, the earlier
submission candidate, does not have it.

## What the engine does

The bus is one or two pins (A and B). Each pin can be open drain (I2C, CAN) or push-pull (USB D+/D-).

**Slots.**
- The engine cuts the bus into slots of one bit time, or one half bit for I2C.
- Edges resynchronise the slots, as a UART or CAN controller does.
- At the middle of each slot it samples a 2-bit symbol.
- A frame starts on an edge and ends after `idle` equal symbols.

**Features of a slot:**

| feature | meaning |
|---|---|
| `hist` | the last K symbols |
| `eq` | length of the current run of equal symbols |
| `pos` | slots since the start of the segment |
| `posd` | the same, without stuff bits (a symbol after `stuff` equal ones is a stuff bit) |
| `field` | pin A at four destuffed positions `foff..foff+3`, latched once per segment |

The field is what tells the engine which kind of frame it is in:

| protocol | what the field captures |
|---|---|
| CAN | DLC |
| I2C | R/W bit and the address ACK |
| USB | PID |

**Tables.** For every slot the engine predicts the next slot: drive or not, and to which levels. It uses two
tables in two SRAM quarters:

- **T0:** direct-mapped, indexed by (field, posd). It holds 2048 four-bit entries: empty, conflict, or "learned:
  drive yes/no, levels".
- **T1:** the exceptions to T0. It is a 2-way set-associative hash table with 16-bit entries (valid, conflict,
  levels, and a 12-bit tag of a 20-bit hash).
  - Its key is the context: `hist` (the last K symbols) mixed with `eq`, `field` and optionally `pos`.
  - While a response is being driven, the key becomes (key that started the response, slots since then).
  - A drive is stored in T1 only where T0 would get it wrong.
  - A slot that contradicts a T1 entry makes it a conflict.

The lookup order is T1, then T0. If neither has a usable entry, the engine does not drive.

**Modes.** The host sets the mode in register 0.

| mode | name | what happens |
|---|---|---|
| 1 | timing | The slot period, measured to 1/16 clock. The engine finds the shortest edge interval, then sums 16 intervals of between 1 and 1.5 slots, which needs no divider. |
| 2 | sync | The first 8 symbols of every frame; kept only if every frame agrees. This learns USB's KJKJKJKK. CAN and I2C have no sync pattern. A sync match restarts the segment only at the frame start or after a symbol outside the pattern (USB: the SE0 of EOP), so payload that looks like SYNC does not restart it. |
| 3 | train | The teacher's drive is the target for each slot's prediction. The traffic is played three times, so that T1 also learns what it missed before T0 settled. |
| 4 | run | The engine drives its prediction at each slot boundary. |
| 5 | clear | Clears both tables. |

**SRAM bandwidth.** The engine uses one SRAM access in four clocks, the same scheme as the fast lane. Each
slot needs at most six accesses (24 clocks), and the shortest slot is 30 clocks (USB low speed). The
"late slots" counter stayed at 0 in every run.

**Host search.** The host searches over these hyper-parameters:

| hyper-parameter | meaning |
|---|---|
| K | history length |
| pos | whether `pos` is in the T1 key |
| field | the field's start |
| stuff | the stuff rule: 0, 5 or 7 |
| T0first | table order |

The search is coordinate descent, started once per stuff rule. It also tries K and the field together when
it gets stuck. A candidate's score is (failed validation transactions, table entries). Each candidate is a
full on-chip training run in the model. The search takes 42–264 candidates and 10–60 s per protocol.

## Training procedure (host side)

The host talks to the engine through twelve 16-bit registers, at `0x4A0 + reg` on the chip. A write takes effect
one clock later.

| reg | name | contents |
|---|---|---|
| 0 | MODE | write: 0 idle, 1 timing, 2 sync, 3 train, 4 run, 5 clear; read: [2:0] mode, [4] in a frame, [5] responding |
| 1 | CFG | [4:0] K, [5] `pos` in the T1 key, [6] T0 before T1, [7] pin B used, [8] slots from pin B edges only (a clock pin), [9] open drain, [10] field on, [12:11] first SRAM quarter |
| 2 | STUFF | [7:0] stuff run (0 = none), [15:8] field start `foff` |
| 3 | IDLE | equal symbols that end a frame |
| 4 | PER | slot period in 1/16 clock (learned in mode 1, or written) |
| 5, 6 | SYNCW, SYNCM | learned sync pattern and mask (or written) |
| 7 | ENTRIES | table entries written; a write clears this and the next two |
| 8, 9 | CONFLICTS, LATE | entries that became conflicts; slots whose table work was late |
| 10 | NFR | frames seen in mode 2 (writable, so that a written sync pattern can be enabled: it needs 2 or more) |
| 11 | PINS | [4:0] pin A, [9:5] pin B, [14:10] teacher-drives pin (the chip's pin space: uio 0-7, uo 8-14, ui 16-23, virtual 24-31) |

Learning a protocol:

1. Write CFG (pins, open drain or push-pull), STUFF and IDLE with the search's candidate.
2. Mode 1 while the teacher traffic plays: the slot period.
3. Mode 2 while the traffic plays again: the sync pattern (if every frame starts the same way).
4. Mode 5: clear the tables (512 clocks).
5. Mode 3 while the traffic plays three times: the tables. The engine must know when the teacher drives:
   - On the chip this is one pin (PINS[14:10]), for example wired to the teacher's output enable, or a virtual
     pin that an SM or the host sets.
   - The teacher's levels are what the bus shows while it drives.
6. Mode 4 with a validation stream: count the transactions the engine gets wrong.

The host repeats steps 1, 4, 5 and 6 per candidate. Timing and sync are learned once. It keeps the best candidate,
trains it, and leaves the engine in mode 4.

## A worked example: USB IN → NAK and DATA0 → ACK

1. **Timing.** Mode 1 sees D+ edges 30 and 31 clocks apart and learns PER = 485, which is 30.3 clocks.
2. **Sync.** Mode 2 sees every packet begin with K J K J K J K K and learns SYNCW = 0x6665, mask 0xFFFF.
3. **Packet start.** On each packet, the SYNC match restarts `pos` and `posd`.
   - The field (D+ at destuffed positions 3..6) latches PID bits that tell IN, OUT, SETUP and DATA0 apart.
   - EOP is SE0 SE0 J. SE0 is outside the SYNC alphabet, so it re-arms the matcher for the next packet.
4. **IN → NAK: T0 alone is enough.** An IN token always has the same length.
   - (field = IN, `posd`) reaches the same values in every IN transaction, and the teacher drove the same 19 slots
     of SYNC + NAK + EOP after them.
   - T0 learns those slots and T1 stores nothing.
5. **DATA0 → ACK: T1 is needed.** A DATA0 packet carries 0–8 bytes, so the ACK starts at a different `posd` each
   time. A longer packet passes the same `posd` in its payload without a response, so T0 marks those entries
   conflicts.
   - The first ACK slot follows a context that only the end of a packet produces: the last 6 symbols are
     SE0 SE0 J J J J, with `eq` = 4 and field = DATA0. T1 stores "drive K" for it.
   - Once the engine drives, the T1 key becomes (key that started the response, slots since then). The rest of the
     ACK replays from T1, wherever T0 cannot predict it.
   - With K = 4 the context misses the SE0 and matches J runs inside payloads. That is why the search picks K = 6.
6. **OUT and SETUP tokens.** They reach the same points with a different field and were never followed by a drive,
   so the engine stays silent.

## Results

Run with `julia jx/learn/test_lpe.jl`. Each protocol was trained on fresh random traffic, tuned on a
validation set and scored on 100 unseen test transactions. A transaction fails if any bus level the master
checks differs from what the teacher model would have produced.

| protocol | traffic | train / val | learned | hyper-parameters | test |
|---|---|---|---|---|---|
| I2C target 0x50, 100 kHz | random reads and writes of 1–3 bytes to 0x50 and to 5 other addresses; reads return a fixed ROM | 60 / 30 | slot 227.0 clk (true 227.3) | K=12–16, pos, field 15..18 | **100/100** |
| CAN, 500 kb/s, ±1500 ppm | random IDs and data, DLC 0–8; the teacher ACKs | 45 / 27 | slot 90.8 clk (true 90.9) | K=0–4, stuff 5, field 15..18 (DLC) | **100/100** |
| USB low speed, ±1000 ppm | IN → NAK; SETUP/OUT + DATA0 (0–8 bytes) → ACK; no answer to OUT/SETUP tokens | 40 / 20 | slot 30.3 clk (true 30.3), SYNC 0x6665 | K=6, stuff 5 or 7, field 3..6 (PID) | **100/100** |

- **Repeatability:** the same three results held for seeds 1–4 (12 of 12 runs at 100/100).
- **Engine size:** 180–530 table entries per protocol.
- **Untuned defaults** (K=0, no field) for comparison: 0/100 for CAN and USB. I2C scores about 60/100, but only
  because transactions to other addresses need no answer.
- **Negative behaviour is learned too:**
  - I2C: the engine does not ACK other addresses.
  - USB: it answers neither OUT nor SETUP tokens.
  - USB: it gives NAK for IN and ACK for DATA0, and does not mix them up.

### What made it work (bugs found on the way)

- **Period to 1/16 clock.** With integer clocks, USB's 30.3-clock bit drifted out of the slot over a
  19-bit response.
- **Sync arming.** Without it, a DATA0 payload that matched SYNC restarted the segment.
- **T1 as an exception table.** Earlier designs failed in two ways:
  - Storing every slot filled the 2-way T1, so I2C's read data was evicted.
  - Writing random data created useless entries.
- **Stuff slots get their own T0 index.** At CAN's ACK after a CRC ending in 1111, the delimiter plus
  ACK look like a stuff bit. That gave the ACK the same key as the delimiter and created a conflict.
- **Response start needs the end of the packet in the context.** For USB, K=6 sees the SE0 of EOP.
  T0's (field, posd) cannot see it, because the end position depends on the payload length.

## Limits (what this does not show)

- **The host search is part of the learning.** The chip learns timing, sync and the tables by itself.
  The protocol's structure (how long a context, where the field is, whether there is bit stuffing) comes
  from the host trying configurations against validation traffic. That is a few seconds of host
  computation, not a fixed configuration. But a pure on-chip learner would need the search in hardware
  or in the barrel-core firmware.
- **Responses must be a function of the recent bus.** The engine replays what it saw. It cannot:
  - compute a CRC over new data;
  - toggle USB DATA0/DATA1;
  - count addresses it never saw;
  - answer with data that changes (I2C reads return a fixed ROM here, and USB returns only handshakes).
  A complete device needs the barrel core for those; the engine could handle the fixed parts.
- **Coverage.** A context that never appeared in training gets no answer. For example, an I2C 3-byte read
  that never occurred in training fails at byte 3.
- **Only simulated bus models.** The teacher is a simulated device model, not hardware. There is no analogue
  behaviour, no glitches, and no bus errors or arbitration loss in CAN.
- **A third pin is needed.** In training the engine must be told when the teacher drives (PINS[14:10]). A bus with
  no such signal available cannot be learned this way.
- **In the core, only USB low speed is tested** (12 unseen transactions, [On the chip](#on-the-chip)). I2C and CAN
  were learned in the stand-alone model study only.
- **Timing of the stand-alone engine is pre-layout.** Inside the core, the chip's sign-off covers it
  (see below).

## On the chip

**Sharing the SRAM.** The engine shares the SRAM through the core's SRAM multiplexer (`pw_step`). Priority, highest
first:

1. host program access;
2. fast lane;
3. learned protocol engine;
4. multiply-accumulate coprocessor, or the memory BIST, which shares its input (they never run together);
5. instruction fetch.

The engine has a deadline (the next slot), so it comes before the coprocessor.

**Slots.** Its two tables live in two quarters chosen by CFG[12:11]: T1 in the first, T0 in the next. Their SMs
must be stopped. Each request comes from the engine's registers (`lpe_req`) and is granted in that quarter's fetch
slot, once every 4 clocks. That is the cadence the stand-alone model assumed.

**Pins.** The engine reads its pins from the synchronised pin space. In run mode it drives them through the pad
logic (`pad_out`), in one of two ways:
- push-pull on pins A and B;
- pin A low on an open-drain pin (set ODMASK and leave PINOUT high).

**Golden-model test (`jx/test_lpe_core.jl`).** A simulated USB low-speed function on uio0/uio1, with the
teacher-drives flag on ui0:
- The core learns the slot period (30.3 clocks) and the SYNC pattern (0x6665).
- It learns the tables from 30 transactions, played three times, with no late slots.
- It then answers 12 unseen transactions with no failure and no bus contention.
- Without training it fails all 12.

The test is part of `jx/test_protocols.jl`, so the trace replay runs it on the Verilog too.

## Files

| file | contents |
|---|---|
| `jx/learn/lpe.jl` | the engine: `lpe_step(Lpe, LpeIn)`, written in JuliaXLS style |
| `jx/learn/lpe_sim.jl` | the testbench, in four parts: (1) a clock-level chip wrapper with its SRAM; (2) bus models; (3) traffic generators with teachers (I2C target, CAN ACK, USB LS function, the USB one with a decoder for what the host sees); (4) the host training procedure and search |
| `jx/learn/test_lpe.jl` | the study above |
| `jx/test_lpe_core.jl` | the engine inside the core: USB LS learned and answered on the chip's pins |
| `jx/learn/build_lpe.jl` | the JuliaXLS compile: `julia --project=<JuliaXLS> jx/learn/build_lpe.jl` gives `jx/learn/rtl/lpe_core.v`. It needs a JuliaXLS checkout (https://juliaxls.ai; its source is not public at the time of writing); the study and the core test need only Julia (the core test also JSON.jl) |
| `jx/learn/area.ys`, `jx/learn/sta.tcl` | Yosys area and OpenSTA slow-corner timing, run in the LibreLane container |
