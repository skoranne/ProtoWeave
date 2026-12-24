# The ProtoWeave protocol compiler (PWC)

ProtoWeave is a programmable protocol chip. You should not have to write state-machine assembly to use it: describe
the interfaces you want, as JSON or as a table, and the compiler produces the programming of the chip.

```
spec (JSON / Markdown table / CSV / Julia Dict)
   -> one generator per channel (UART, SPI, I2C, USB, CAN, Ethernet, NoC links, your own ...)
   -> SM allocation, pin checks, rate calculation (clock dividers, achieved rate and error)
   -> assembler (tools/pwasm.py)
   -> image.json   the ordered host register writes that program the chip
      report.md    SMs, pins, rates, FIFO formats
      *.pws        the generated programs (readable, editable, re-assemblable)
```

Code: `jx/pwc/` (module `PWC`), examples: `examples/protocols/`, tests: `jx/test_compiler.jl` (117 golden-model tests,
every protocol against a separately written peer model or its partner protocol). Unknown parameters and machine numbers
outside 0 to 3 are errors, and every image first stops what an earlier one may have left running (all machines, the lane, the
learned engine, the radio).

## Quick start

```
julia --project=<env with JSON.jl> jx/pwc/pwc.jl examples/protocols/mixed.md -o out/
julia --project=<env> jx/pwc/pwc.jl --list          # every protocol with its pins, parameters and FIFO formats
```

`examples/protocols/mixed.md`:

```
clock_hz = 50M

| name    | protocol | sm | pins                             | params                            |
|---------|----------|----|----------------------------------|-----------------------------------|
| console | uart_tx  |    | tx=uo0                           | baud=115200                       |
| gps     | uart_rx  |    | rx=ui0                           | baud=9600 data_bits=7 parity=even |
| flash   | spi_ctrl |    | sck=uo1 mosi=uo2 miso=ui1 cs=uo3 | sck_hz=1M mode=0 bits=8           |
| sensor  | i2c_ctrl |    | sda=uio0 scl=uio1                | scl_hz=100k                       |
```

The same as JSON (`examples/protocols/mixed.json`):

```json
{ "clock_hz": 50000000,
  "channels": [
    {"name": "console", "protocol": "uart_tx", "pins": {"tx": "uo0"}, "baud": 115200},
    {"name": "gps", "protocol": "uart_rx", "pins": {"rx": "ui0"}, "baud": 9600, "data_bits": 7, "parity": "even"},
    ...
  ] }
```

Program the chip from Python (`tools/pwhost.py`) or Julia:

```python
pw = ProtoWeave(xfer)                       # your SPI transfer function
img = pw.load_image("out/image.json")       # stop, load, configure, start all SMs together
sm = pw.channel_sm(img, "console", "tx")
pw.push(sm, b"hello")
```

```julia
img = compile_spec(load_spec("examples/protocols/mixed.md"))
apply_image((addr, words) -> hwrite!(sim, addr, words), img)    # or any host-port write function
```

`report.md` for this spec:

| SM | channel | role | program | instructions | clkdiv |
|---|---|---|---|---|---|
| 0 | console | tx | console_tx | 4 / 256 | 13.5625 |
| 1 | gps | rx | gps_rx | 12 / 256 | 81.3789 |
| 2 | flash | spi | flash_spi | 12 / 256 | 3.125 |
| 3 | sensor | i2c | sensor_i2c | 49 / 256 | 17.8555 |

| channel | rates (requested -> achieved, error) |
|---|---|
| console | baud: 115200 -> 115207 (0.006 %) |
| gps | baud: 9600 -> 9600.15 (0.002 %) |
| flash | sck_hz: 1000000 -> 1.0e6 (0.0 %) |
| sensor | scl_hz: 100000 -> 100009 (0.009 %) |

## Spec format

Chip: `clock_hz` (default 50 MHz). Give the actual project clock: every protocol rate scales with it, and on the
demo board the RP2350 makes it from its 12 MHz crystal through a PLL, so a rate you ask for is rounded to what the PLL gives. Channel fields:

| field | meaning |
|---|---|
| `name` | unique; names the generated files and the image entries |
| `protocol` | a registered protocol (table below, or your own) |
| `sm` | optional: the SM (or list of SMs, one per program of the channel); otherwise the first free ones |
| `pins` | role -> pin: `uio0-7` (bidirectional), `uo0-6` (outputs), `ui0-4` (inputs), `v0-7` (virtual: shared between SMs, for links between channels), or numbers 0-31 |
| anything else | protocol parameters |

In a table, `pins` and `params` are `key=value` lists; values take `k`/`M` suffixes (`100k`, `1M`); `sm` can be
`0 1`. Chip settings go on `key = value` lines before the table.

The compiler checks: pins exist and can be driven / read (uo7 and ui5-7 are the host port), a pin used by two
channels (warning; virtual pins may be shared on purpose), at most 4 SMs including the SM quarters the fast lane
borrows as frame buffers, at most 256 instructions per SM, one fast-lane user, the clock divider range, and the rate
error against each protocol's tolerance (UART 1 %, CAN 0.5 %, ...). Errors name the channel and say what would fit
(e.g. the highest rate at this clock).

## Protocols

`jx/pwc/pwc.jl --list` prints the full documentation of each. SM tick = 4 x clkdiv clocks (the four SMs share one
execute datapath, docs/ARCHITECTURE.md); the compiler does that arithmetic.

| protocol | SMs | pins | main parameters | notes |
|---|---|---|---|---|
| `uart_tx` | 1 | tx | baud, data_bits 1-16, parity none/even/odd/mark/space, stop_bits 1/2, bit_order, invert | 8 ticks/bit |
| `uart_rx` | 1 | rx | same + error_flag (virtual pin) | 16 ticks/bit, centre sampling, framing errors dropped and flagged, parity checked on the host (`PWC.uart_check`, `pwcan.uart_check`) |
| `spi_ctrl` | 1 | sck, mosi, miso, cs | sck_hz, mode 0-3, bits 1-16, bit_order, cs_active | full duplex, CS held over n words |
| `i2c_ctrl` | 1 | sda, scl (uio, open drain) | scl_hz | START / repeated START / STOP, ACK / NACK, clock stretching (programs/i2c_ctrl.pws) |
| `usb_ls_device` | 1 | dp, dm (uio) | | USB 1.1 low speed, bit and link level only: no address or endpoint check and no enumeration on the chip (programs/usb_ls_dev.pws, docs/USER_GUIDE.md) |
| `usb_fs` | lane | dp, dm, rx_dp, rx_dm | | full-speed framing only, on the fast lane: NRZI, stuffing, CRC16, SYNC, SE0 EOP; shown in loopback; clock a multiple of 12 MHz (48 MHz) |
| `eth10` | 1-3 + lane | td_p, td_n, rd | rx_queue, autoneg | 10BASE-T at 40 MHz (within +-100 ppm): frames on the lane (Manchester, FCS), link pulses / FLP on an SM; needs external magnetics and a comparator (docs/ETHERNET_TUTORIAL.md) |
| `lane` | lane (+1) | tx_p, tx_n, rx_p, rx_n | code nrz/nrzi/manchester, bit_rate, stuffing, crc{...}, sync, tx_end, ... | any line code the fast lane supports, at up to clk/2 per unit |
| `can_tx`, `can_rx`, `can` | 1, 1, 2 | tx, rx | bitrate | CAN 2.0 bit level: the transmitter does arbitration and the ACK check; the receiver is listen-only, with resynchronisation; bit stuffing and CRC-15 are done on the host (below) |
| `axis_tx`, `axis_rx` | 1 each | clk, data, valid, ready | clk_hz, width 1-8 | AXI4-Stream style valid/ready with a forwarded clock |
| `hs4_tx`, `hs4_rx` | 1 each | data, req, ack | width | 4-phase bundled data (asynchronous NoC links) |
| `hs2_tx`, `hs2_rx` | 1 each | data, req, ack | width | 2-phase (transition signalling) bundled data |
| `credit_tx`, `credit_rx` | 1 each | data, valid, credit | width | credit-based flit link; the receiver grants one credit per free FIFO slot |
| `itch_moldudp64_rx` | 1 | data (8), req, ack, sop, gap | types, locates, locate_min/max, first_seq | NASDAQ ITCH 5.0 over MoldUDP64 on a 4-phase byte input: message filter by type and Stock Locate, sequence-gap markers; 1.98 MB/s parsed at 50 MHz ([FINANCE.md](FINANCE.md)) |
| `ouch_soupbin_tx` | 1 (+1 throttle) | clk, data (1/2/4), frame, kill, flag, tok, take | clk_hz, width, max_shares, throttle_orders, throttle_window_us | NASDAQ OUCH 4.2 Enter Order over SoupBinTCP with a pre-trade risk gate (max shares, throttle, kill); rejected orders never reach the wire ([FINANCE.md](FINANCE.md)) |
| `fix_rx` | 1 | data (8), req, ack, sop (optional) | extract (up to four tags), clkdiv | FIX tag=value on a 4-phase byte input: BodyLength and CheckSum checked per message, MsgType, MsgSeqNum and chosen tag values reported; 551 kB/s at 50 MHz ([FIX.md](FIX.md)) |
| `fix_tx` | 1 | clk, data (1/2/4), frame | clk_hz, width, frame_active | sends the host's message bytes and appends the computed `10=ddd` trailer; the session layer is on the host (`PWC.FixSession`) |
| `soupbin_rx` | 1 | data (8), req, ack, alive (optional) | types, heartbeats, head, silence_ms | SoupBinTCP framing: server heartbeats absorbed, chosen types reported, silence reported and shown on `alive` ([FIX.md](FIX.md)) |
| `soupbin_tx` | 1 | clk, data (1/2/4), frame | clk_hz, width, frame_active, heartbeat_ms | the host's packets, and a client heartbeat from the chip after `heartbeat_ms` without one |
| `irig_b_tx` | 1 | line | element_us (10000 = IRIG-B) | IRIG-B DC level shift: 2 / 5 / 8 ms pulses every 10 ms, each element exactly 100 SM ticks; elements from the host, eight per word ([TIMECODE.md](TIMECODE.md)) |
| `irig_b_rx` | 1 | line | element_us | measures each pulse, finds the frame start, one word per group of elements (ten per second); `PWC.irig_b_decode` |
| `heartbeat_tx` | 1 | beat | period_ms, pulse_ms, host_kick | a pulse every period; with host_kick one TX word per beat, so the beat stops when the host does |
| `heartbeat_rx` | 1 | beat, alive (optional) | timeout_ms, report events/all | watchdog: `alive` pin, lost / alive-again events, the interval between beats in ticks of this chip's clock |
| `lin` | 2 | bus (uio, open drain) or tx, rx | baud (1k-20k), break_bits >= 13, delimiter_bits, break_threshold, respond_id, trigger | LIN 2.x commander and responder: break / sync / PID, responder answers its PID (whole byte compared, so bad parity is ignored); PID and classic / enhanced checksum on the host ([user guide, Part II](USER_GUIDE.md#part-ii-with-the-protocol-compiler-lin-dmx512-midi-1-wire)) |
| `dmx_tx` | 1 | tx | break_us >= 88, mab_us >= 8 | DMX512 (E1.11) 250 kbaud 8N2, start code + up to 512 slots, two per FIFO word; 8 ticks/bit |
| `dmx_rx` | 1 | rx | break_us | break detection (timeout on the dominant), 0x100 packet marker, framing errors flagged; 16 ticks/bit |
| `midi_rx`, `midi_tx`, `midi` | 1, 1, 2 | rx, tx | drop (real-time bytes), error_flag | MIDI 1.0 31250 8N1; framing, running status, real time and SysEx on the host (`PWC.MidiParser`, `tools/pwserial2.py`) |
| `onewire` | 1 | bus (uio, open drain) | tick_hz, overdrive | 1-Wire master, AN126 standard + overdrive timing per command: reset / presence, 1-8 slots per FIFO word; CRC-8 and SEARCH ROM on the host |
| `spi_target` | 1 | sck, mosi, cs (inputs), miso (uio: released while CS is inactive) | mode 0-3, bits 2-16, bit_order, cs_active, fill | SPI peripheral, full duplex at clkdiv 1; SCK up to clock/24 (2.08 MHz at 50 MHz, each half >= 12 clocks); MISO word preloaded, driven within 10 clocks of CS ([user guide, Part IV](USER_GUIDE.md#part-iv-with-the-protocol-compiler-spi-and-i2c-targets)) |
| `i2c_target` | 1 | sda, scl (uio, open drain) | address, scl_hz (100k / 400k), requests | I2C peripheral (programs/i2c_target.pws): START / Sr / STOP, 7-bit address ACK, write to RX, read from TX until NACK, clock stretching on a full RX / empty TX FIFO; UM10204 timing checked by tick counting (Part IV) |
| `jtag_ctrl` | 1 | tck, tms, tdi (outputs), tdo (input); optional trst, srst (outputs), rtck (input) | tck_hz (up to clock/16), rtck_timeout_us | JTAG controller (IEEE 1149.1): TMS vectors, 1-16 bit shifts with TDO capture, reset pin levels; with rtck every TCK edge waits for the target (adaptive clocking) and a timeout halts the SM; TAP navigation, chain discovery and SVF on the host (`PWC.JtagHost`, `PWC.SvfPlayer`) ([user guide, Part V](USER_GUIDE.md#part-v-with-the-protocol-compiler-jtag-swd-and-ps2)) |
| `swd_ctrl` | 1 | swclk (output), swdio (uio) | swclk_hz (up to clock/16), idle_cycles, turnaround 1-4 | ARM SWD controller (ADIv5): a whole transaction per FIFO word (request, turnaround, ACK, data, parity made and checked on the chip); bit 9 of the word runs the data phase whatever the ACK (TARGETSEL for multi-drop, overrun detection); raw sequences for line reset, JTAG-to-SWD and dormant wake-up; DP / AP protocol on the host (`PWC.SwdHost`) (Part V) |
| `swo_rx` | 1 | swo (input) | baud (up to clock/32) | ARM SWO trace pin, asynchronous encoding: 16 ticks per bit up to clock/64, 8 above; one byte per RX word, whole bytes dropped on overflow; ITM / DWT packets decoded on the host (`PWC.itm_decode`) (Part V) |
| `ps2_host` | 1 | clk, data (uio, open drain) | | PS/2 host port: frames checked on the chip (start, odd parity, stop, timeouts), a full RX FIFO inhibits the device, commands with request-to-send and acknowledge check (Part V) |
| `ps2_device` | 1 | clk, data (uio, open drain) | clock_hz (10k-16.7k) | PS/2 keyboard / mouse side: makes the clock, sends bytes, gives way and resends when the host inhibits, clocks commands in and acknowledges them (Part V) |
| `radio` | 0 | p, n (pads), key (any pin), rx (uio, ui0-4), out (virtual) | carrier_hz, window_clocks, tolerance_pct, key_active, out_carrier, mute, hang, filter, tune | Silicon 4.8 ([RADIO.md](RADIO.md)): on/off-keyed carrier from the ring oscillator and a carrier detector. No state machine: `key` is another channel's output, `out` another channel's input |

### USB, I2C, Ethernet

`examples/protocols/usb.md` (low-speed device on one SM), `usb_fs.json` (full-speed framing on the lane),
`ethernet.json`:

```json
{"clock_hz": 40000000,
 "channels": [{"name": "eth", "protocol": "eth10", "pins": {"td_p": "uo0", "td_n": "uo1", "rd": "ui0"}, "rx_queue": true}]}
```

compiles to SM0 = link pulses, SM1 = receive queue, SM2 / SM3 quarters = TX / RX frame buffers, and the lane
registers `LMODE 0x06010892, LPINS 0x00100528, LSYNC 0xD5550000 / 0xFFFF0000, LEOP 0x00070019`, the values the
Ethernet tutorial derives by hand (the tests check that they are equal, and send and receive frames with the
compiled image).

### CAN

`examples/protocols/can_node.json`: a CAN node on two SMs (500 kb/s at 50 MHz) plus a debug UART. The state
machines handle bit timing; the host handles the framing, which keeps the programs small (37 + 28 instructions):

- **TX** (`can_tx`): waits for 11 recessive bit times, drives the host's stuffed bit stream, reads every bit back at
  70 % of the bit: a recessive bit read dominant inside the arbitration field (`X >= N - A`) is a lost arbitration,
  elsewhere a bit error; then the CRC delimiter and the ACK slot. One result word per frame: 1 ACKed, 2 no ACK,
  3 arbitration lost, 4 bit error. The rest of a lost frame is dropped from the FIFO, so the host just retries.
- **RX** (`can_rx`, listen-only): hard sync on SOF, then a sample per bit; after a recessive sample it waits for the
  next falling edge with a timeout (`wait 0 pin 0 timeout`): an edge in the window S+2..S+6 (S = sample tick, the
  nominal edge is S+3) starts a dominant bit and resynchronises; a timeout is a recessive bit. Raw bits go to the
  host 15 per word; 7 recessive bits in a row end the frame (end word 0x8000).
- Host: `PWC.can_tx_words(id, data)` / `PWC.can_rx_decode(words)` in Julia, `tools/pwcan.py` in Python (CRC-15,
  stuffing, destuffing, DLC parsing, CRC check).
- Tests (peers_generic.jl `CanNode`, a full CAN node model on a wired-AND bus): chip -> node with and without ACK,
  node -> chip at 0 and +-4000 ppm bit-rate error, and arbitration (the node joins the chip's SOF with a lower
  identifier: the chip reports 3 and its receiver decodes the winner's frame).
- Host bandwidth: the TX FIFO holds 64 bits and the RX FIFO 60, so the host must move one word per 16 bits each way
  while a frame is on the bus. Through the SPI host port (SCK <= clk/16) that is comfortable for one direction at
  500 kb/s and for both at 125 kb/s (the test that transmits and listens at once runs at 125 kb/s).

### LIN, DMX512, MIDI, 1-Wire

Software-only families added after the 4.6 core was frozen (`jx/pwc/protocols_serial2.jl`, host codecs in `host_serial2.jl` and
`tools/pwserial2.py`, examples `serial2.json` / `serial2.md` / `lin_midi.md`, tests `jx/test_serial2.jl`). The
worked example of how they were written, with the tick counting, peers, measured timing and what is not covered, is
[user guide, Part II](USER_GUIDE.md#part-ii-with-the-protocol-compiler-lin-dmx512-midi-1-wire).

### JTAG, SWD, SWO, PS/2

Software-only families added after the 4.6 core was frozen (`jx/pwc/protocols_debug.jl`, host layers in `host_debug.jl` and
`tools/pwdebug.py`, examples `debug.json` / `debug.md` / `probe.md` / `chain.svf`, tests `jx/test_debug.jl`).
`examples/protocols/probe.md` is a complete debug probe and a keyboard port on the four state machines:

```text
| name  | protocol  | sm | pins                                                        | params      |
|-------|-----------|----|-------------------------------------------------------------|-------------|
| jtag  | jtag_ctrl | 0  | tck=uo0 tms=uo1 tdi=uo2 tdo=ui0 trst=uo4 srst=uio7 rtck=ui1 | tck_hz=1M   |
| swd   | swd_ctrl  | 1  | swclk=uo3 swdio=uio6                                        | swclk_hz=1M |
| trace | swo_rx    | 2  | swo=ui2                                                     | baud=115200 |
| kbd   | ps2_host  | 3  | clk=uio2 data=uio3                                          |             |
```

Options are pins and parameters of the row. Leaving `rtck` out gives the fixed-rate program, `turnaround=2` a
program with one more clock in each turnaround, and so on: the generator writes the program for that row and the
chip is the same. The host side is a session object over the FIFOs:

```julia
jtag = JtagHost(io)                        # io(tx_words, nrx) -> rx_words: the SM's TX / RX FIFOs
jtag_pins!(jtag; trst=true); jtag_pins!(jtag)       # pulse TRST
jtag_chain!(jtag)                          # IDCODEs on the scan chain, nearest TDO first
jtag_ir!(jtag, 0b0010, 4); jtag_dr!(jtag, 0xbeef, 16)
svf_run!(SvfPlayer(jtag), read("design.svf", String))   # returns the number of TDO mismatches
swd = SwdHost(io2)
swd_connect!(swd)                          # JTAG-to-SWD, line reset, DPIDR (dormant=true, targetsel=id: see Part V)
swd_powerup!(swd); swd_mem_read!(swd, 0xe000ed00)   # a Cortex-M CPUID through the MEM-AP
packets, rest = itm_decode(trace_bytes); print(itm_text(packets))     # printf through ITM port 0
kbd = Ps2HostDriver(push, pop); ps2_kbd_init!(kbd)                    # reset, id, LEDs, enable
```

How they were written, what each feature cost the chip, the timing bounds and what is not covered:
[user guide, Part V](USER_GUIDE.md#part-v-with-the-protocol-compiler-jtag-swd-and-ps2).

### NoC links

`examples/protocols/noc.md`. These bring on-chip interconnect protocols out to pins, to talk to an FPGA or another
chip's NoC port, or to test one:

- **AXI4-Stream style** (`axis_tx` / `axis_rx`): the source forwards ACLK (16 ticks per period); TDATA/TVALID change
  after a rising edge; a beat moves on a rising edge with TVALID and TREADY high. The sink samples at the falling
  edge, drives TREADY right after the rising edge, and only offers TREADY when its RX FIFO will have room, so no
  beat is ever lost (back-pressure goes to the host's reads).
- **4-phase** (`hs4_*`): data, REQ up; ACK up; REQ down; ACK down. **2-phase** (`hs2_*`): one REQ / ACK transition
  per transfer. The receiver acknowledges only after the data is in its FIFO.
- **Credit-based** (`credit_*`): the receiver grants a credit (a CREDIT transition) per free FIFO slot; the sender
  sends a flit (data, then a VALID transition) only with a credit.
- Tests: each TX/RX pair on two SMs of one chip, wired through the virtual pins, with the host reading the RX FIFO
  at random times (40 transfers, no loss, no duplication, in order), plus wire-level checks: the 4-phase sequence
  and data stability while REQ is high; never more flits than credits.

## Adding a protocol

A protocol is a Julia function from a channel (`Ctx`: clock, pins, parameters) to a `Gen` (programs, lane registers,
FIFO formats, rates). `examples/protocols/ws2812.jl` adds WS2812 LED data in about 30 lines:

```julia
@protocol "ws2812" """WS2812 LED data. pins: dout. params: bit_rate=800000.""" function (c::Ctx)
    dout = pin(c, "dout"; out=true)                                       # checked: exists, can be driven
    q, act, err = divider(c, "bit_rate", Float64(param(c, "bit_rate", 800_000)), 10; tol=5.0)   # 10 ticks/bit
    p = Pws(c.ch.name * "_ws2812")
    hd!(p, ".clkdiv $(fmtdiv(q))"); hd!(p, ".sideset $dout 1"); hd!(p, ".shift out=left")
    raw!(p, ".wrap_target"); label!(p, "byte")
    op!(p, "pull block side 0"); op!(p, "out null, 8 side 0"); op!(p, "set x, 7 side 0")
    label!(p, "bit")
    op!(p, "out y, 1 side 0 [2]")          # T3: 3 ticks low
    op!(p, "jmp !y, zero side 1 [2]")      # T1: 3 ticks high
    op!(p, "jmp x--, bit side 1 [3]")      # T2: a 1 stays high 4 ticks
    op!(p, "jmp byte side 0")
    label!(p, "zero"); op!(p, "jmp x--, bit side 0 [3]")   # T2: a 0 is low
    raw!(p, ".wrap")
    Gen(programs=[("tx", text(p), nothing)], rates=[("bit_rate", param(c, "bit_rate", 800_000), act, err)])
end
```

After `include("examples/protocols/ws2812.jl")`, `"protocol": "ws2812"` works in any spec. Helpers: `pin`, `param`,
`divider` (SM ticks per unit -> clkdiv, achieved rate, error check), `Pws` / `hd!` / `op!` / `label!` / `raw!` /
`text` (program text), `template(file; defines, clkdiv)` (reuse a checked-in program with new pins and rate),
`uio_dirs`, `pinmask`. A generator can return several programs (`can`), lane registers and reserved buffer
quarters (`lane`, `eth10`, `usb_fs`), or extra host register writes.

Checklist for a new protocol:

1. **Timing on paper.** Count ticks on every path of the bit loop (comments like `; t7: sample`); every path
   through a bit must take the same number of ticks. The SM's instruction semantics are in docs/ISA.md.
2. **A peer model.** Write the other end from the protocol's specification, not from your program
   (`jx/peers_generic.jl`: UART, SPI, CAN node; `jx/peers.jl`: I2C, USB, Ethernet), and a test in
   `jx/test_compiler.jl` that compiles a spec, loads the image through the host port and checks what the peer saw
   (the WS2812 test measures the pulse widths with a `PinMonitor`). Test the corners: rate error, every mode,
   back-pressure, error cases.
3. **Properties.** State what must always hold (a frame is never truncated, a beat is never lost, the bit time is
   exact) and prove it on the program and the RTL: docs/FORMAL.md shows how, from the ISA semantics in Lean
   through the Julia model to the RTL and the gate-level netlist.
4. Run `jx/test_protocols.jl` and `jx/test_compiler.jl`.
