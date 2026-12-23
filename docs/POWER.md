# Power: SRAM enable gating and clock gating

ProtoWeave cuts its dynamic power in two places: the program SRAM, and the clocks of registers that are not
changing.

## 1. SRAM enable gating (in the RTL)

**The problem.** The 1024 x 32 program SRAM is the costliest thing in the design that switches every clock. Its
`A_MEN` input was tied high, so the macro made an access in every clock, whether or not the core used the result.

**What the core does now.** `pw_step` drives a `men` output (`jx/pw_core.jl`, wired to `A_MEN` in `src/project.v`).
It is off in every clock whose access nothing would use. With `A_MEN` low, the macro makes no access and holds its
output.

**When an instruction is fetched.** The instruction fetch for state machine k happens two clocks before k reaches
the head of the barrel. It is made only if k will actually execute then, which needs all of:
- k is running;
- its instruction is valid;
- no delay is pending;
- its divider ticks (or SMEN resets the divider phase in this clock).

Ring stages do not count, so the divider and delay values seen at the fetch are the ones k will have at the head.

**What this means in practice.**
- A stopped state machine is never fetched.
- A slow one is fetched once per step. For example, a UART at 115200 baud with a 50 MHz clock steps once every
  14 barrel turns.
- Host, lane, coprocessor, learned-engine and MBIST accesses enable the SRAM exactly as before.

**The one corner case.** SMEN can reset the divider phase of a state machine that is already running. If that state
machine's fetch was skipped one clock earlier, its instruction is marked invalid and it is read in the next turn,
so that state machine loses one barrel turn. Normal use (the protocol compiler, `pwhost.py`) only resets the phase
when starting stopped state machines, whose instruction is invalid anyway.

**Measured SRAM duty.** The fraction of clocks with the SRAM enabled, from the golden model (`jx/men_duty.jl`).
Before this change it was 100 % in every case.

| Workload | SRAM enabled |
|---|---|
| Reset, all state machines stopped | 0.0 % |
| `mixed.json`: UART TX 115200, UART RX 9600, SPI 1 MHz, I2C 100 kHz, waiting for data | 11.6 % |
| One UART TX at 115200 baud, sending continuously | 0.4 % |
| One SPI controller at 1.5 MHz (its maximum at 50 MHz), sending continuously | 12.0 % |

**Checking that nothing reads a disabled SRAM.** The golden model has a switch, `PW_MEN_X=1`, that returns garbage
instead of the held value whenever `men` is off. The golden-model tests pass with it on and with it off (176 of `jx/test_protocols.jl`). The
Verilog replay compares `men` on every clock.

## 2. Clock gating (in synthesis)

**What it does.** LibreLane's synthesis runs Yosys `clockgate` with `SYNTH_CLOCKGATE_MIN_WIDTH = 1`
(`src/config.json`). Every group of flip-flops that shares an enable, down to a single flip-flop, gets an IHP
integrated clock gate (`sg13cmos5l_lgcp_1`, latch-based). The flip-flops then lose their enable multiplexers.
JuliaXLS writes every hold-or-update register as a multiplexer that feeds the flip-flop's own output back, and
Yosys turns those into enables. Those registers are:
- the host port and its pending accesses;
- the lane;
- the multiply-accumulate coprocessor;
- the learned protocol engine;
- the BIST and repair registers;
- the pin registers.

**Sweep over the minimum group width** (synthesis of the 4.6 RTL, which had 4,809 flip-flops with the FIX engine;
IHP typical library. The 4.8 layout has 100 clock gates on 1,591 of 4,233 flip-flops):

| Minimum width | Clock gates | Flip-flops gated | Cell area (µm²) |
|---|---|---|---|
| no gating | 0 | 0 of 4809 | 596,858 |
| 1 | 115 | 1894 (39.4 %) | 570,615 (−4.4 %) |
| 2 | 94 | 1873 | 573,269 |
| 4 | 85 | 1852 | 581,833 |
| 8 | 79 | 1824 | 578,937 |

**Area.** Width 1 gates the most flip-flops and gives the smallest area: each clock gate replaces the enable
multiplexers of its group.

**Power estimate.** OpenSTA at the typical corner on the synthesised netlist, before clock-tree synthesis and with
no wires, at the default activity (0.1 at the inputs):

| | No gating | Gating, width 1 |
|---|---|---|
| Sequential | 12.4 mW | 8.25 mW |
| Total | 13.8 mW | 9.7 mW (−30 %) |

This estimate predates SRAM enable gating, so the SRAM shows at its full 1.19 mW in both columns. In most
applications the coprocessor, the learned engine and the BIST are idle, so their enables are mostly inactive and the
saving is expected to be larger than this default-activity figure. That has not been estimated with a workload, and
nothing here is a measurement on hardware: no silicon exists.

## What is not gated, and why

**The four state machines' registers.** They sit in a ring that rotates every clock, so the barrel needs no
per-state-machine multiplexers. That is the area-saving choice behind the whole design. A rotating register has no
enable, so these flip-flops (most of the ungated 60 %) are clocked every cycle. Gating them would need a register
file with a 4:1 read multiplexer for every field, which costs more area and timing than the clock power it saves.

**The rest:**
- The 16 falling-edge input samples for the lane's receiver are not gated.
- The two-flop input synchronisers are not gated.
- The pad output registers are not gated.
