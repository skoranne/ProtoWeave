# ProtoWeave user guide: adding a protocol

ProtoWeave can be given a new protocol after the chip is made: you write a program for one state machine (SM), load it
over the host SPI port, and drive it from host software. This guide walks through the steps, using the USB 1.1
low-speed device in [`programs/usb_ls_dev.pws`](../programs/usb_ls_dev.pws) as the worked example. The instruction
set is in [ISA.md](ISA.md) and the register map and host protocol are in [ARCHITECTURE.md](ARCHITECTURE.md).

> Most users do not need this guide: the protocol compiler ([PROTOCOL_COMPILER.md](PROTOCOL_COMPILER.md)) generates
> the programs and the whole chip configuration from a JSON or table description of the interfaces, for the UART
> family, SPI, I2C, USB, CAN, 10BASE-T and NoC links, and a new protocol can be added to it as a short Julia
> function. This guide is for writing a protocol program by hand, and explains what the compiler's generators do.
> Property checking for a new protocol (Lean, SymbiYosys, gate level) is in [FORMAL.md](FORMAL.md).

> **Two ways to add a protocol.** Part I (sections 1-8 below) writes a state-machine program by hand, with USB low
> speed as the example. Parts II and III add protocols the recommended way, as **protocol-compiler families**: a
> short Julia generator turns a spec row into the programs, pin map, clock dividers and host formats, and the
> protocol is then used from a JSON or Markdown spec like the built-in ones. Part II adds LIN, DMX512, MIDI and
> 1-Wire; Part III adds the NASDAQ ITCH 5.0 / MoldUDP64 feed filter and the OUCH 4.2 / SoupBinTCP order gate. All of
> them were added after the 4.6 core was frozen, in software only, and run unchanged on 4.7.
>
> No silicon exists. "The chip" in this guide is the design as simulated: the Julia golden model, the generated RTL
> and the gate-level netlist. Every result quoted here is from simulation.
>
> - [Part II. With the protocol compiler: LIN, DMX512, MIDI, 1-Wire](#part-ii-with-the-protocol-compiler-lin-dmx512-midi-1-wire)
> - [Part III. With the protocol compiler: ITCH/MoldUDP64 and OUCH/SoupBinTCP](#part-iii-with-the-protocol-compiler-itchmoldudp64-and-ouchsoupbintcp)
> - [Part IV. With the protocol compiler: SPI and I2C targets](#part-iv-with-the-protocol-compiler-spi-and-i2c-targets)
> - [Part V. With the protocol compiler: JTAG, SWD and PS/2](#part-v-with-the-protocol-compiler-jtag-swd-and-ps2)

A protocol consists of four things:

| piece | file | runs on |
|---|---|---|
| SM program and its configuration (clock divider, pin map, shifts, CRC) | `programs/<name>.pws` | the chip |
| host driver: FIFO formats, staging, decoding | `tools/pw<name>.py` (or your firmware) | the demo board MCU / PC |
| protocol peer model, written from the specification | `jx/peers.jl`, `test/test.py` | simulation |
| tests | `jx/test_protocols.jl` (golden model), `test/test.py` (RTL, gate level) | simulation |

# Part I. By hand: a USB low-speed device program

## 1. Check that it fits

Do this on paper before writing any code. Most protocols that fail on ProtoWeave fail here.

**Step rate.** The four SMs share one datapath, so each SM executes one instruction (one *tick*) every 4 clocks:
12.5 M ticks/s at 50 MHz, or 12 M ticks/s at 48 MHz. The clock divider (`.clkdiv`, fractional) slows an SM down;
nothing makes one faster. Work out the ticks per bit (or per edge) and the instructions each bit needs.

| protocol | bit / edge rate | ticks available | verdict |
|---|---|---|---|
| UART 115200 | 115.2 kb/s | 108 per bit | easy |
| SPI controller | 3 MHz SCK | 4 per SCK period | fits (`spi_ctrl`) |
| USB low-speed | 1.5 Mb/s | **8 per bit** at 48 MHz | fits, with care (this guide) |
| USB full-speed | 12 Mb/s | 1 per bit | not on an SM; the lane does the NRZI / stuffing / CRC16 framing (bus turnaround and the protocol are not done) |
| 10BASE-T frames | 20 M half-bits/s | 0.6 per half-bit | not on an SM: use the fast serial lane ([tutorial](ETHERNET_TUTORIAL.md)) |
| 10BASE-T link pulses, auto-negotiation | pulses 62.5 us apart | 781 per slot | easy ([tutorial](ETHERNET_TUTORIAL.md)) |

**Deadlines.** List everything the protocol must answer within a fixed time. The host is far away: an SPI frame
takes tens of microseconds. Whatever has a deadline shorter than that must be done by the SM itself. For USB, the
handshake reply (ACK/NAK, or the DATA packet answering an IN token) is due within 7.5 bit times (5 us) of the
host's packet.

**Buffering and host bandwidth.** Each SM has a 4 x 16-bit TX FIFO and a 4 x 16-bit RX FIFO. The host moves 16
payload bits per 32-bit SPI word, and SCK is at most clk/16 by the [ARCHITECTURE.md](ARCHITECTURE.md) rule. That is
about 1.5 Mb/s of payload at 48 MHz, *before* the FSTAT reads that a host needs to know the FIFO levels. If a
received packet is longer than the FIFO, the host has to drain the FIFO while the packet is still arriving. A full
RX FIFO stalls an autopush, and the stall breaks bit timing.

**State.** Each SM has X, Y, Z, ISR and OSR (16 bits each), a 32-bit CRC unit, the Z and C flags, and 256
instructions. The eight virtual pins v0-v7 are shared flags that any SM can write and read, and which the host
can read.

For USB low-speed the numbers come out as follows:

- 8 ticks per bit is enough for one bit of receive work (sample, NRZI decode, unstuff, CRC, SE0 check, shift) if
  every instruction counts. See section 4.
- The handshakes have to be on the chip. So RX and TX run on the same SM, which is also how the bus works: USB is
  half duplex.
- An 8-byte DATA packet is 88 bits, about 6 FIFO words, plus 3 words for the SETUP token in front of it. The FIFO
  holds 4, so the host must drain it in real time. **In the golden model this works with SCK = clk/8 and fails at
  clk/12 and clk/16.** USB therefore needs a fast host: C firmware or PIO/DMA-driven SPI, not MicroPython's
  SoftSPI. The clk/8 host clock has to be confirmed on silicon.

## 2. Split the work between the SM and the host

Put on the SM only what has a deadline or a rate the host cannot keep up with. Everything else goes in host
software, where it is easy to change.

| USB function | where | why |
|---|---|---|
| SYNC detection, NRZI, bit stuffing, EOP, CRC16 | SM | per-bit deadlines |
| ACK for a good DATA packet, NAK / DATA reply to IN | SM | 7.5-bit-time deadline |
| descriptors, SETUP requests, SET_ADDRESS, data toggles, retries | host | no hard deadline |
| CRC5 check of tokens | host | the token is in the RX stream; nothing waits on it |

Then design the FIFO formats: what the host writes into the TX FIFO and what the SM pushes into the RX FIFO. Two
rules:

- **Frame the RX stream.** Packets have variable lengths, and reading an empty FIFO returns 0, so plain 16-bit words
  cannot mark where a packet ends. `usb_ls_dev` gives up one bit per word as a tag: bit 0 = 0 for 15 data bits,
  bit 0 = 1 for an end-of-packet word that carries the bit count and status.
- **Keep FIFO space for data.** The SM can move a header word into a register early. `usb_ls_dev`'s idle loop pulls
  the IN-reply header into OSR as soon as it arrives, which frees all four TX FIFO words for the 8 data bytes.

## 3. Map the pins and configure the SM

The directives set up the SM before it starts; [ISA.md](ISA.md) has the full list. For USB:

```
.clkdiv 1                           ; 8 ticks per bit with a 48 MHz clock
.in DP                              ; `in pins` / `mov x, pins`: bit 0 = D+ (uio0), bit 1 = D- (uio1)
.jmp_pin DP                         ; `jmp pin` tests D+
.set DP 2                           ; `set pins, v` / `set pindirs, v` drive D+ and D- together
.out v0 8                           ; `mov pins, ...` writes the virtual pins (used as storage, see below)
.shift in=right out=right autopush=15 autopull=16
.crc poly=0xA001 init=0xFFFF check=0xB001   ; USB CRC16, reflected; 0xB001 is the good-packet residue
.init_pins (1<<DP)|(1<<DM) (1<<DM)  ; output levels before the SM starts
.init_dirs (1<<DP)|(1<<DM) 0        ; not driving
```

Things to check:

- Pin numbering is the 32-pin space: uio0-7 = 0-7, uo0-6 = 8-14, ui0-7 = 16-23, v0-v7 = 24-31. The assembler
  accepts the names (`uio0`, `v3`, ...).
- Inputs pass a 2-flop synchroniser, so an SM sees a pin change 2 clocks (half a tick) late. Edge-to-sample timing
  has that much uncertainty, plus up to one tick from waiting.
- Bidirectional pins need their direction set: `set pindirs`, `.init_dirs`, or `.od` for open drain (I2C).
- `autopush` / `autopull` thresholds count bits, 1-16.
- The CRC unit works LSB-first by default (`.crc ... msb` for MSB-first). `jmp crcok` compares the register with
  `check`. Feed it per bit with the `crc` flag on `in` / `out`, or with the `crc` instruction.

## 4. Write the program

### Timing discipline

When a protocol has fewer than about 20 ticks per bit, write the program as *bit bodies*: code blocks that each
handle one bit, where **every path through a body takes exactly the same number of ticks**. Annotate each
instruction with its tick offset and check each path by hand:

```
next instruction time = this instruction's time + 1 + delay        ; `[d]` = d idle ticks
```

Every jump, taken or not, still pays its own delay. Put a delay on the instruction that comes *after* a branch
point, not on the branch.

`usb_ls_dev` uses two fixed offsets: RX samples D+ at tick +0 of a bit (its centre), and TX changes the line at tick
+3. Here is the receive body for "the line was K in the previous bit" (from the data phase):

```
DK:     jmp pin, DK1                   ; +0  sample D+
        mov z, ~pins                   ; +1  D+ low: J or SE0
        tst z, 2                       ; +2
        jmp nz, eop                    ; +3  D- low as well: SE0, end of packet
        jmp !x, DK_st                  ; +4  K -> J: zero (or a stuffed zero after six ones)
        in null, 1 crc                 ; +5
        set x, 6                       ; +6
        jmp y--, DJ                    ; +7  -> +8
DK_st:  set x, 6                       ; +5  drop the stuffed bit
        jmp DJ                   [1]   ; +6  -> +8
DK1:    jmp !x, abort                  ; +1  K -> K: one (a seventh one is an error)
        in pins, 1 crc                 ; +2
        sub x, 1                       ; +3
        jmp y--, DK              [3]   ; +4  -> +8
```

The first USB build had a `[4]` where a `[3]` belonged. It moved one path to 9 ticks, sampling slid a tick per bit,
and the SM read a K edge as an SE0. Count every path. Section 6 shows how to find such bugs with a trace.

### Techniques that save ticks and instructions

- **Keep state in the program counter.** NRZI needs the previous line level. Rather than keep it in a register and
  XOR it, `usb_ls_dev` has two copies of each body, one for "line was J" and one for "line was K". The branch on
  the sampled pin chooses the next copy. This saves the XOR and the register.
- **Count down with jump conditions.** `jmp x--` / `jmp y--` / `jmp z--` test and decrement in one tick; `jmp !x`
  tests for zero without decrementing. `usb_ls_dev` uses X as "ones left before a stuffed zero" and Y as the bit
  counter, which gets `y--` for free on the loop jump.
- **Free constants.** `mov z, ~pins` turns D+ = 0 into a 1 in bit 0, `in pins, 1` shifts D+ itself, `in null, 1`
  shifts a 0. None of them needs a register that holds a constant.
- **Switch phases in the slack.** A packet has phases (PID, data, CRC). The last bit of a phase jumps to a 2-tick
  stub instead of looping, and the stub falls straight into the next phase's body at the next bit:
  `jmp !y, PK_end [1]` at +4 lands at +6, the stub runs at +6 and +7, and the next body starts at +8.
- **Make a stuffed bit a whole extra bit.** The stuff path takes 16 ticks and rejoins the same bodies.
- **Use subroutines.** Labels can be used as immediates: the caller does `set x, ack_pid` then `jmp tx_sync`, and
  the subroutine returns with `mov pc, x`. `usb_ls_dev` shares its SYNC preamble between ACK, NAK and DATA this
  way. The call and the return each cost one tick, which the caller's timing has to include.
- **Use `.wrap` for free loops.** `.wrap_target` / `.wrap` jump back without spending an instruction.
- **Use the virtual pins as storage.** `mov pins, ::isr` saves the received PID (bit-reversed) into v0-v7 in one
  tick when no register is free. `mov z, ::pinshi` reads it back the right way round. The host can read the
  virtual pins too, through PINS (0x482).
- **Write straight-line code for fixed sequences.** The ACK and NAK packets are constant, so they are lists of
  `set pins, J/K [d]` instructions with no loop.

### Instruction budget

The assembler refuses programs over 256 instructions. `usb_ls_dev` is 251; the first draft was 263, and the shared
SYNC subroutine and the `.wrap` in the idle loop brought it under. Run `python3 tools/pwasm.py prog.pws` for the
listing: one line per instruction with its address, plus the configuration registers.

## 5. Model the other side and test it

### Write the peer from the specification

A test that checks the program against your own understanding of the program proves nothing. Write the other end of
the link, the *peer*, from the protocol specification and without reading your SM code. `UsbHost` in
[`jx/peers.jl`](../jx/peers.jl) (and its Python twin in [`test/test.py`](../test/test.py)) builds packets from
USB 1.1 chapters 7 and 8: SYNC, PID, CRC5/CRC16, bit stuffing, NRZI and EOP. It drives D+/D- push-pull only while
it transmits. It decodes the device's packets with an edge-resynchronised receiver and records:

- the **turnaround**: bit times from the end of its own EOP to the device's first SYNC edge (must be 2-7.5);
- the **edge jitter**: how far any device edge falls from the bit grid (it is 0 clocks);
- **contention**: both sides driving at once (the bus model counts it).

The bus model has pull-ups by default. `sim.pull` (Julia) or `Board.pull` (cocotb) turns individual lines into
pull-downs; USB needs D+ pulled down at the host and D- pulled up at the device.

### Test the golden model first

The Julia model runs orders of magnitude faster than the RTL simulation (the whole USB testset takes seconds), so
develop against it:

```sh
julia --project=<env with JSON> jx/test_protocols.jl
```

Every host access in these tests goes through the bit-level SPI pins, so host timing (how fast the RX FIFO is
drained, for example) is simulated too. The USB testset checks:

| test | checks |
|---|---|
| IN -> staged DATA1, 8 bytes incl. 0xFF 0xFF (bit stuffing), host ACK | bytes and CRC16 as decoded by the host, turnaround, jitter 0, RX stream shows IN + ACK, no contention |
| IN with nothing staged -> NAK; then a 3-byte DATA0 | NAK, odd-length packing of the TX FIFO |
| IN -> zero-length DATA1 | CRC16 0x0000 path |
| SETUP + DATA0 (GET_DESCRIPTOR) -> ACK | the RX FIFO drained over SPI while the packets arrive; both packets decoded, CRC16 good |
| corrupted DATA0 | no handshake, CRC flag clear in the RX stream |
| host bit rate +-0.25 % (5x the USB host tolerance), OUT + DATA1 full of stuffing | ACK, data intact |

Results: 19 / 19 USB checks pass, and all 72 earlier checks still pass.

### Then RTL and gate level

`test_usb_ls` in [`test/test.py`](../test/test.py) runs SETUP + DATA0 -> ACK, then IN -> DATA1 -> host ACK, on the
Verilog with the SRAM model: `cd test && make -B` (about 65 s for this test), and `GATES=yes` after hardening. It
uses `Board.half = 4` (SCK = clk/8) for the RX drain rate.

## 6. Debug with a program-counter trace

When a test fails, log the head SM's PC, line level and registers on every tick in which it executes. In the Julia
model that is a few lines:

```julia
prog = assemble("programs/usb_ls_dev.pws"); lab = Dict(v => k for (k, v) in prog["labels"])
for _ in 1:5000
    sim.s.slot == 0 && println(sim.cyc, " ", sim.s.sm[1].pc, " ", get(lab, Int(sim.s.sm[1].pc), ""),
                               " line=", sim.line & 3, " x=", sim.s.sm[1].x, " y=", sim.s.sm[1].y)
    cycle!(sim)
end
```

With the time printed in bit units relative to the peer's packet start, a timing slip shows up at once: with the
`[4]` bug above, the body start moved one tick (1/8 bit) later on every bit that took that path. The logged PC is the instruction
about to execute; during a delay the PC already points at the next instruction.

## 7. Write the host driver

Put the FIFO formats in one module that both the tests and the firmware use. [`tools/pwusb.py`](../tools/pwusb.py):

```python
import pwhost, pwusb
pw = pwhost.ProtoWeave(xfer)                       # any SPI transport
pw.load(prog, sm=0)                                # JSON from pwasm.py
rx = pwusb.RxParser()
while True:
    n = pw.rx_level(0)
    for pkt in rx.feed(pw.pop(0, n)) if n else []:
        ...                                        # pkt["bytes"] starts with the PID; pkt["crc_ok"], pkt["error"]
    # to answer the next IN on this endpoint:
    pwusb.stage_in_reply(pw, 0, pwusb.PID_DATA1, descriptor[0:8])
```

The driver has to keep up with the protocol. For USB that means a C or PIO/DMA host at SCK = clk/8 (section 1);
this Python loop shows the structure, not the speed.

**Bring-up on the demo board.** Before the first SPI access the board firmware must select the project, start the
project clock and pulse `rst_n`: flip-flops do not start at a known value. The clock is generated by the RP2350's
PLL, and protocol rates scale with it, so give the tools the actual clock (`clock_hz` in a compiler spec,
`.clkdiv` in a hand-written program). When the project is deselected it is powered down and loses all state:
programs and registers must be reloaded after reselection.

## 8. Finish

- Add the program to the README table and its tests to [VERIFICATION.md](VERIFICATION.md).
- Run the whole Julia suite: a change to a shared helper (the bus model, the loader) must not break other
  protocols.
- Run `jx/trace_equiv.jl`. It replays every golden-model trace, including the new protocol's, on the generated
  Verilog, every output on every clock. The replay and the RTL build need JuliaXLS (https://juliaxls.ai, the
  author's Julia high-level-synthesis framework; it is not public). The golden-model
  tests and the protocol compiler need only Julia with JSON.jl and Python 3.
- Run the gate-level cocotb tests on the hardened netlist.

## Checklist

1. Ticks per bit, deadlines, FIFO depth and host bandwidth worked out on paper (section 1).
2. SM / host split and FIFO formats decided; the RX stream can be framed (section 2).
3. Directives: pins, directions, shifts and thresholds, CRC, divider (section 3).
4. Every path through every bit body counted; the same length on all paths (section 4).
5. Under 256 instructions.
6. Peer written from the specification; timing, contention and error cases checked (section 5).
7. Golden model, RTL and gate-level tests pass, and the existing tests still pass.
8. Host driver module shared by the tests and the firmware.

## Reference: `usb_ls_dev`

| | |
|---|---|
| pins | D+ = uio0, D- = uio1; external 1.5 kOhm pull-up on D- to 3.3 V (low-speed), series resistors |
| clock | 48 MHz (`clkdiv 1`: 8 ticks per bit); other clocks: `clkdiv = f_clk / 12 MHz`, with fractional jitter |
| SM resources | 1 SM, 251 instructions, virtual pins v0-v7 |
| on the SM | SYNC, NRZI, bit (un)stuffing, EOP, CRC16 check and generation, ACK for good DATA, DATA/NAK reply to IN |
| TX FIFO | header `[7:0]` PID (0xC3 / 0x4B), `[15:8]` 8n-1 for n = 1..8 bytes or 0 for zero length; then data, 2 bytes per word, low byte first |
| RX FIFO | tag 0: 15 bits in `[15:1]`, oldest in bit 1; tag 1: end of packet, `[15:4]` Y (bits = 8 + 4095 - Y), bit 1 CRC16 good, bit 2 bit-stuff error; the word before it holds the last (bits mod 15) bits, top aligned |
| turnaround | about 2.9 bit times for an IN reply (USB: 2 to 7.5) |

Limitations:

- **Bit and link level only.** No address or endpoint check and no enumeration are done on the chip (details
  below). It has been run only in simulation.
- **Host bandwidth.** SETUP + DATA0 needs SCK = clk/8 and a host that polls continuously (section 1). The clk/8
  timing of the host port has been simulated but not measured on silicon.
- **No resynchronisation inside a packet.** The receiver aligns on the SYNC edges only. It tolerates a host bit-rate
  error of +-0.25 % (tested), five times the USB 1.1 host limit of +-0.05 %, but not the +-1.5 % allowed for
  devices. So it is for a device on a host port, not for listening to other devices.
- **One device, one reply staged at a time.** Address and endpoint are not checked on the chip. An IN token on any
  endpoint gets the staged reply, so the host should stage replies only for the endpoint it expects to be polled.
  The host learns that a reply was delivered from the ACK in the RX stream; it handles data toggles and retries.
- **Electrical.** USB low-speed specifies edge rates of 75-300 ns and a crossover voltage window. The TT pads are
  faster, so use series resistors and small capacitors on D+/D-, or an external USB transceiver.
- The enumeration logic (descriptors, SET_ADDRESS, SET_CONFIGURATION) belongs in the host firmware and is not part
  of this example.

# Part II. With the protocol compiler: LIN, DMX512, MIDI, 1-Wire

This chapter shows how four serial protocol families were added after the 4.6 core was frozen, in software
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

### 1. The spec rows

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

### 2. The generator, walked through: LIN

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

#### Tick counting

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

#### Pitfalls I hit (and what the tests caught)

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

### 3. The other three

#### DMX512 (`dmx_tx`, `dmx_rx`)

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

#### MIDI (`midi_rx`, `midi_tx`, `midi`)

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

#### 1-Wire (`onewire`)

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

### 4. Peers, written from the specifications

`jx/peers_serial2.jl` does not look at the generated programs. Each peer has its own parity, checksum and CRC code,
and the tests check the host codecs against them.

| peer | from | what it does |
|---|---|---|
| `LinNode` | LIN 2.2A | receives frames: a break is dominant for >= 11 bits; bytes are UART 8N1 sampled at the bit centres. It measures the break and delimiter lengths and the byte start times, answers the IDs in its table (classic, enhanced, or a deliberately corrupt checksum), and sends headers with any raw PID byte (for bad parity) and dominant pulses of any length. Open drain or TXD/RXD. |
| `dmx_analyze` | E1.11 | decodes a pin log: break and MAB lengths, bytes (8N2, both stop bits checked), the inter-slot marks, and the largest deviation of any edge from the 4 us grid of its character |
| `DmxSource` | E1.11 | sends packets with any break / MAB / inter-slot time and bit-rate error |
| `GUartTx` / `GUartRx` | (peers_generic.jl) | the MIDI wire format |
| `OwSlave` | DS18B20 data sheet, AN126 | a DS18B20-like device: reset (>= 400 us), presence (30 us after, 120 us long), samples at 30 us, holds a 0 for 30 us. It supports READ / MATCH / SKIP / SEARCH ROM and OVERDRIVE SKIP (then overdrive timing), READ SCRATCHPAD (with CRC) and CONVERT T (read slots give 0 while converting). |

### 5. The tests (`jx/test_serial2.jl`, 787 checks)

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

#### Measured (50 MHz, golden model)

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

#### Rates at other clocks

| clock | LIN 19200 | DMX TX | DMX RX | MIDI | 1-Wire |
|---|---|---|---|---|---|
| 10, 12 MHz | 0.016 %, 0 % | 0 % | does not fit (clkdiv < 1) | 0 % | does not fit (needs 16 MHz for 0.25 us ticks) |
| 16-66 MHz | <= 0.01 % | 0 % | 0 % | 0 % | 0 % |

The compiler rejects a clock that does not fit with an error naming the channel, rather than producing a bad image.

### 6. What is not covered

- **LIN.**
  - No auto-baud: a responder does not re-time itself on the sync field. Its rate is the chip clock divided, so it
    is as accurate as that clock and the `clock_hz` given to the compiler (Part I, section 7, "Bring-up on the demo
    board"). The tests show responses at +-1.5 % being received.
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
- **JTAG, SWD and PS/2** were not part of this step. They were added later as their own families
  ([Part V](#part-v-with-the-protocol-compiler-jtag-swd-and-ps2)).

### 7. Checklist, as applied

1. Count the ticks on every path (the comments in the generated `.pws` carry them).
2. Write the peer from the specification, then test the corners: rate error, every mode, bad parity / checksum /
   framing, thresholds just below and above the limit, and two devices on one wire.
3. Put on the host only what the chip cannot do in the time available, and document the split in the generator's
   doc string. The doc string is what `pwc.jl --list` prints.
4. Run `jx/test_serial2.jl`, `jx/test_compiler.jl` and `jx/test_protocols.jl`.

# Part III. With the protocol compiler: ITCH/MoldUDP64 and OUCH/SoupBinTCP

This chapter is a worked example of adding protocols to ProtoWeave without changing the core. It covers two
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

### 1. What the user writes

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

### 2. Choosing the interface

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

### 3. The generator, walked through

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

### 4. Counting ticks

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

### 5. The peers: written from the specifications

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

### 6. The tests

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

### 7. The host side

Each family has a FIFO codec in Julia (in the generator file, inside `PWC`) and in Python (`tools/pwfin.py`):
- `itch_decode` / `ItchDecoder.feed` turn the RX words into `msg`, `gap`, `eos` and `framing` events. The Python one
  is streaming: it keeps an incomplete message for the next call.
- `ouch_order_words` turns a 49-byte Enter Order into the 25 TX words.

`pwfin.py` also builds test traffic (ITCH messages of every type, MoldUDP64 packets, Enter Orders, SoupBinTCP
packets) and has a `selftest`. It works with `pwhost.py`'s `load_image` / `channel_sm` / `push` / `pop` like the
other host tools.

### 8. Pitfalls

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

# Part IV. With the protocol compiler: SPI and I2C targets

The chip already had the controller roles (`spi_ctrl`, `i2c_ctrl`). This part adds the target (peripheral) roles,
again in software only, as two protocol-compiler families. With both, one chip can be an SPI or I2C controller and a
target at the same time, on different state machines.

| family | protocol | SMs | file |
|---|---|---|---|
| SPI target, modes 0-3 | `spi_target` | 1 | `jx/pwc/protocols_targets.jl` (the program is generated) |
| I2C target, 100 / 400 kHz | `i2c_target` | 1 | same; the program is `programs/i2c_target.pws`, loaded with `template` |

The other files:
- `jx/peers_targets.jl`: the controller peers (an SPI controller from the mode table, an I2C controller from NXP
  UM10204) and board wires for one-chip loopback.
- `jx/test_targets.jl`: the tests.
- `examples/protocols/targets.{md,json}`: all four roles on one chip.
- `PWC.I2cRegisterFile` / `PWC.i2c_regfile!` (in `protocols_targets.jl`): an EEPROM-style register file served by
  the host.

### 1. The spec rows

```
clock_hz = 50M

| name   | protocol   | sm | pins                                  | params                           |
|--------|------------|----|---------------------------------------|----------------------------------|
| flash  | spi_ctrl   | 0  | sck=uo1 mosi=uo2 miso=uio2 cs=uo3     | sck_hz=1M mode=3 bits=8          |
| periph | spi_target | 1  | sck=ui0 mosi=ui1 miso=uio2 cs=ui2     | mode=3 bits=8 sck_hz=1M          |
| bus    | i2c_ctrl   | 2  | sda=uio0 scl=uio1                     | scl_hz=400k                      |
| dev    | i2c_target | 3  | sda=uio4 scl=uio5                     | address=0x50 scl_hz=400k         |
```

This is `examples/protocols/targets.md`. On a board, wires join uo1-uo3 to ui0-ui2, MISO is the one pin uio2 (the
compiler warns that two channels use it, which is intended here), and uio0/uio1 and uio4/uio5 are joined into one
I2C bus with pull-ups. For a real peripheral, use only the target rows.

Pins and parameters:
- **`spi_target`**: `sck`, `mosi`, `cs` are inputs (ui0-4, uio, or virtual pins). `miso` is an output. On a uio pin
  it is released (input) while CS is inactive, so several targets can share MISO; on a uo or virtual pin it is
  always driven. Parameters: `mode` 0-3, `bits` 2-16, `bit_order` msb / lsb, `cs_active` 0 / 1, `fill` (the MISO
  word sent when the TX FIFO is empty, default 0xffff), and optionally `sck_hz`, which the compiler checks against
  the maximum.
- **`i2c_target`**: `sda` and `scl` must be uio pins: the generator sets them open drain, and they need external
  pull-ups. Parameters: `address` (7 bit, 0x08-0x77), `scl_hz` (100k or 400k: the timing the compiler checks the
  program against), and `requests` (below).

### 2. What goes where

A target cannot pace the bus. The controller's clock decides when every bit happens, so everything that has to
happen within a bit time is on the chip, and the host only moves words:

| on the chip | on the host |
|---|---|
| SPI: following SCK, sampling MOSI, shifting MISO, CS framing, releasing MISO | the words to send, before the controller asks for them |
| I2C: START / STOP detection, address match, ACK, data bits, clock stretching | the register-pointer logic of an EEPROM-style device (optional) |

**SPI has no flow control.** The controller will not wait. Two rules follow:
- when the TX FIFO is empty, the target sends the `fill` word;
- when the RX FIFO is full, the word is dropped (`push noblock`). The bit alignment is kept, so the next word is
  correct.

**I2C has flow control: clock stretching.** The target holds SCL low while the host is behind, so nothing is ever
lost. It stretches at the ACK of a written byte when the RX FIFO is full, and before a read byte when the TX FIFO is
empty.

**FIFO formats:**

```
spi_target  TX: MISO words (low `bits` bits)        RX: MOSI words (low `bits` bits)
i2c_target  RX: 0x100 | address byte (R/W in bit 0) at each START that addresses us, then one word per written byte
            TX: one read byte per word (low 8 bits)
            requests=true: RX also gets 0x200 each time the controller asks for another read byte
```

### 3. The timing model: what an SM can see

Both targets run at clkdiv 1. Three facts set every limit below:

1. **An SM steps once every 4 clocks.** The four SMs share one execute datapath (the barrel), so each one steps every
   4 clocks. At 50 MHz that is 80 ns per step.
2. **Inputs are synchronised.** A pin that changes at clock e is visible to the SM from e + 2 (two flip-flops). A
   `wait` that is already waiting therefore passes at e+2 .. e+5, depending on where e falls in the 4-clock step
   grid. The tests run every edge at all four phases of that grid.
3. **Outputs are registered.** A pin written by the step at clock t is on the pad at t + 1.

**A `wait` can watch only one pin.** Both programs need to watch two lines at once: SPI watches SCK and CS, I2C
watches SCL and SDA. The building block is a `wait ... timeout` with Y = 0. It does not stall: it sets the C flag
when the pin is not at the level. Both programs keep Y at 0 for the whole run. So `wait 0 gpio CS timeout` followed
by `jmp c` is a one-step test of a second pin, and `jmp pin` (EXECCTRL jmp_pin) tests the first.

### 4. The SPI target, walked through

The generator `spi_target_program` writes a program of 41-95 instructions (8 bits: 67). It is unrolled: one block per
bit of the word. That way the extra work at the end of a word can go into whichever half-period has room for it.
Mode 0, 8 bits, MSB first, CS active low, MISO on uio2 (abridged):

```
    mov x, ~null            ; X = fill word
    set y, 0                ; Y = 0 for the one-step tests
    mov osr, x / out null, 8 / out pins, 1     ; bit 0 of the pending word is in the pin register
idle_f1:                    ; a fill word is pending
    jmp txne, refill side 0 ; data arrived: use it instead
    wait 0 gpio CS timeout side 0
    jmp c, idle_f1 side 0
    jmp gap_f side 1        ; CS active: drive MISO
refill: pull block / out null, 8 / out pins, 1
idle_r1:                    ; a FIFO word is pending
    wait 0 gpio CS side 0   ; MISO released (side-set pindirs) until CS asserts
    jmp gap_r side 1        ; MISO driven 5 clocks later at most
b0: in pins, 1              ; bit 0 (the gap loop saw the leading edge)
    out pins, 1             ; MISO bit 1, right after the sampling edge
    wait 0 gpio SCK
    wait 1 gpio SCK         ; bit 1 .. bit 6: wait, in, out, wait
    ...
    wait 0 gpio SCK         ; end of bit 6
    jmp txne, next_r        ; choose the next MISO word: FIFO or fill
    mov osr, x
    wait 1 gpio SCK         ; bit 7, fill copy
    in pins, 1
    push noblock            ; the MOSI word
    out null, 8
    out pins, 1             ; MISO bit 0 of the next word
    wait 0 gpio SCK
gap_f:                      ; between words: the next leading edge, or CS inactive
    jmp pin, b0
    wait 0 gpio CS timeout
    jmp pin, b0
    jmp nc, gap_f
    jmp idle_f
next_r: pull block          ; then the same last bit and gap loop, for the FIFO copy
    ...
```

The design decisions:
- **MISO changes right after the sampling edge.** The mode table says a target shifts on the opposite edge.
  Waiting for that edge would put another `wait` on the critical path. Instead, the target changes MISO 11-14
  clocks after the sampling edge. That is a hold time of at least 220 ns, with the data valid long before the next sampling edge. A
  controller that samples on its sampling edge, as the mode table says, sees no difference. A controller that
  samples late (a "delayed sampling" option) is not supported.
- **The first bit is preloaded.** Bit 0 of the pending word is already in the pin register while MISO is released.
  CS asserting only switches the direction (side-set on `jmp gap_r`). MISO is therefore driven with valid data at
  most 10 clocks (200 ns) after CS asserts.
- **The fill word is tracked by position.** The next word is chosen in the low phase of the second-to-last bit. If
  the target pulled a fill word there and CS then went inactive, the host's next push would land behind it, shifted
  by one word. To prevent that, the program forks at `jmp txne`. The rest of the word and its gap loop exist twice:
  the fill copy exits to `idle_f`, which keeps polling the TX FIFO and swaps in real data (`refill`); the FIFO copy
  exits to `idle_r`.
- **CS is checked between words, not inside a word.** Checking CS inside a word would cost a step per bit. The gap
  loop checks SCK every 8 clocks and CS every 16. CS may therefore change only between words, which is what SPI
  controllers do. After the last word of a frame, the gap loop sees CS go inactive within 17 clocks, and MISO is
  released within 34 (the peer allows 40).
- **CPHA 1** has the same structure. The sampling edge is the trailing one, the gap loop waits for the leading edge,
  and the word is pushed at the start of the next word (`push iffull noblock`, push_th = bits) or when CS goes
  inactive. This keeps the end of the last bit short. The `iffull` stops an empty word being pushed at the first
  word.

#### Tick counting: the maximum SCK

Let r be a leading edge at the pin, f = r + H the trailing edge, and the next leading edge r + P, with P = H + L.
Take mode 0 (sampling on the leading edge). For one bit:

```
wait 1 gpio SCK     ; passes at t1 = r+2 .. r+5
in pins, 1          ; t1+4 <= r+9: MOSI must not have changed yet. The controller changes it at f, visible at f+2,
                    ;   so H >= 8
out pins, 1         ; t1+8: pad at r+11 .. r+14 (MISO hold >= 11 clocks)
wait 0 gpio SCK     ; t1+12 <= r+17: must still see the low level, i.e. come before r+P+2, so P >= 16
```

That is 4 steps (16 clocks) per bit. The limit comes from three places, each of which needs 12 clocks:
- **The end of a word.** The second-to-last bit has two extra steps in its low phase (choosing the word). The last
  bit has up to two extra steps in its high phase (`push`, and `in null` or `out null` when bits < 16).
  - A low phase with two extra steps puts the next `wait 1` at f+5+12 = f+17. That must be by r'+5, so L >= 12.
  - A high phase with two extra steps puts the trailing `wait` at t1+20 <= r+25. The next `wait 1` is then at
    r+29, which must be by r+P+5, so P >= 24.
- **The gap loop.** It sees the next word's leading edge at most 8 clocks after it becomes visible (by r+9), and
  `in` runs by r+13. That must come before f+2, so H >= 12.

The maximum is therefore **each half >= 12 clocks: SCK <= clock / 24 = 2.083 MHz at 50 MHz, at 50 % duty**.
- **CPHA 1:** the extra steps sit in the last bit's high phase (choosing the word, before the trailing sampling
  edge). Its tail after the last `in` is at most 3 steps, so the same 12 + 12 holds.
- **The compiler** rejects `sck_hz` above clock / 24.

Measured in the tests:
- **At the limit:** 12 + 12 clocks passes in all 4 modes, for 8 and 16 bits MSB first and 8 and 5 bits LSB first,
  at all 4 phases of the step grid. 12 + 13 (a drifting phase) also passes.
- **Over the limit:** 11 + 11 clocks fails in some phase in every mode.
- **The limit is per half-period, not per period.** In the sweep during development, 13 + 11 and 11 + 13 failed for
  some configurations, as the L >= 12 and H >= 12 bounds predict.

**Response latency:**
- **A FIFO word is pending:** CS active to MISO driven is <= 10 clocks. The tests run CS to the first edge at 12
  clocks, which leaves 2 clocks of setup, which the controller checks.
- **A fill word is pending:** the idle loop also polls the TX FIFO, so CS is seen within 12 clocks and MISO is
  driven within 22.

### 5. The I2C target, walked through

The program is checked in as `programs/i2c_target.pws` (141 instructions; it reads better as one listing than as a
generator), and `i2c_target` loads it through `template` with these defines:
- `SDA` and `SCL`;
- `AW` = address << 1;
- `SU` = extra setup ticks, computed from `scl_hz`.

With `requests=true`, the generator also inserts three instructions before the read path's `pull`.

**Following the bus.** jmp_pin = SDA. After each SCL rise the program samples SDA (`jmp pin`, then `in pins, 1`).
While SCL stays high it polls, 3 steps per round:

```
ap0: jmp pin, ac0               ; SDA rose
     wait 0 gpio SCL timeout    ; C = SCL still high
     jmp c, ap0
     jmp x--, abit              ; SCL fell: next bit
ac0: wait 0 gpio SCL timeout    ; SDA changed: is SCL still high one step later?
     jmp c, i1                  ; yes: STOP
     jmp x--, abit              ; no: data changed right after SCL fell (tHD;DAT = 0 is legal)
```

**Telling START and STOP from data.** An SDA change counts as START or STOP only if SCL is still high one step
(4 clocks) after the change is seen. Two facts make this exact:
- the poll checks SCL every 12 clocks, and an SCL low phase is at least 65 clocks, so SCL cannot have fallen and
  risen in between;
- SDA and SCL go through the same synchroniser, so a data change after SCL fell is never seen before the fall.

The same loop, with no bit counting, is the idle state (`idle` / `i0` / `i1`). It follows other targets'
transfers until a START.

**Address.**
- At START, ISR = 1. After 8 bits it holds 0x100 | address byte, which is also the RX marker word.
- The last bit is unrolled, and its high phase computes the match: `xor isr, AW` then `tst isr, 0xfe` gives Z = ours.
  The poll that follows only changes C.
- After SCL falls, `jmp nz, idle` lets a wrong address go without an ACK. Otherwise the target pulls SDA low, holds
  SCL, restores the word, and pushes it (`push block`, so it stretches while the RX FIFO is full). It then releases
  SCL for the ACK clock.

**Write:**
- Each byte has 7 counted bits and an unrolled last bit.
- At the last bit's fall the target ACKs, holds SCL, and pushes the byte (`push block [SU]`). It then releases SCL.
- If the host keeps up, the hold ends long before the controller's own tLOW does, so the stretch is invisible: the
  tests measure 0 stretched clocks.

**Read:**
- `pull block` (stretching while the TX FIFO is empty) and `out null, 8` put the byte in OSR[15:8].
- Each bit is `out pins, 1` after the fall. An open-drain pin written 1 is released, so `out` both drives a 0 and
  releases for a 1.
- After the 8th bit the target releases SDA and samples the controller's ACK. On NACK it goes to `i1` and waits for
  STOP or a repeated START. Nothing is prefetched, so words the controller did not read stay in the FIFO.

#### Tick counting against UM10204

At 50 MHz, worst cases from the comments in the program (f / r = the SCL falling / rising edge at the pin):

| quantity | worst case | limit at 100 kHz | limit at 400 kHz | margin at 400 kHz | measured |
|---|---|---|---|---|---|
| SCL rise to the last SDA sample | 13 clocks (260 ns) | tHIGH >= 4.0 us | tHIGH >= 0.6 us | 340 ns | |
| SDA edge to the check that confirms a START | 17 (340 ns) | tHD;STA >= 4.0 us | tHD;STA >= 0.6 us | 260 ns | |
| SCL fall to ACK on SDA (address; data ACK 26) | 30 (600 ns) | tVD;ACK <= 3.45 us | tVD;ACK <= 0.9 us | 300 ns | 24 / 26 clocks |
| SCL fall to a read bit on SDA | 14 (280 ns); first bit of a further byte 22 (34 with requests) | tVD;DAT <= 3.45 us | tVD;DAT <= 0.9 us | 460 ns (220) | |
| SCL fall to SCL held (stretch) | 34 (680 ns) | tLOW >= 4.7 us | tLOW >= 1.3 us | 620 ns | |
| SDA set to SCL released after a stretch | 8 + 4·SU: SU = 2 -> 16 (320 ns); SU = 0 -> 8 (160 ns) | tSU;DAT >= 250 ns | tSU;DAT >= 100 ns | 60 ns (70 ns at 100 kHz) | 16 / 8 clocks |

- **Where the timing is checked.** `i2c_target` computes these margins (`i2c_target_clocks`) for the requested mode
  and clock. It refuses a combination that misses one: 400 kHz at a 10 MHz clock is rejected. The margins go into
  `report.md`.
- **How the measurements are taken.** The controller peer measures the largest SCL-fall-to-SDA time and the smallest
  setup time on the bits the target drives. The tests check them against UM10204 and against the worst cases above.
- **Faster than nominal 400 kHz.** The target also passes at the fast-mode minimums (tLOW 1.3 us, tHIGH 0.6 us, i.e.
  526 kHz).

### 6. The peers

They are written from the specifications, not from the programs (`jx/peers_targets.jl`):

- **`SpiController`** drives SCK / MOSI / CS on chip inputs with exact edge times:
  - `hi` / `lo` clocks per half, CS-to-first-edge `tcss`, gaps between words, CS toggling between words;
  - from the mode table: CPHA 0 presents bit 0 at CS and shifts on trailing edges; CPHA 1 shifts on leading edges;
  - it samples MISO at the sampling edge and flags any MISO change within 2 clocks either side (setup / hold);
  - it counts clocks in which the chip drives MISO while CS has been inactive for more than 40 clocks.
- **`I2cController`** queues START, repeated START, STOP, byte writes and reads with ACK / NACK as micro-operations:
  - timing from UM10204 table 10: tLOW, tHIGH, tSU;STA, tHD;STA, tSU;STO, tBUF;
  - tHD;DAT is selectable, and 0 (SDA changes in the same clock as SCL falls) is the hardest case for START / STOP
    detection;
  - clock stretching as the standard requires: after releasing SCL it waits for the line to go high, then counts
    tHIGH.
  - Its monitor records: tVD (in low phases that were not stretched); the setup time of target-driven bits; any SDA
    change while SCL is high that the controller did not make; and stretched clocks.
- **`BoardWires`** joins pins as on a board: uio pairs into one open-drain net, and chip outputs to ui inputs.
  - Two SMs cannot make a wired-AND on one pin: the chip has one output register bit per pin. The loopback
    therefore puts the I2C controller and target on different pins, joined by wires.

### 7. The tests

`jx/test_targets.jl`, about 3 minutes:

- **SPI, the main matrix:**
  - all 4 modes × (8 MSB, 8 LSB, 16 MSB, 16 LSB with CS active high, 12 LSB, 5 MSB with CS active high), at 1 MHz;
  - two CS frames of 3 back-to-back words each;
  - checks: MOSI words in the RX FIFO, MISO words at the controller, no setup / hold violation, and MISO released
    while CS is inactive.
- **SPI, CS toggling:** CS toggled between every word (one-word frames), in all 4 modes.
- **SPI, maximum SCK:**
  - 12 + 12 clocks in all modes, 8 / 16 / 5 bits, MSB and LSB first, at 4 phases, plus a 12 + 13 clock period;
  - over the limit: 11 + 11 fails in some phase in every mode.
- **SPI, response latency:** CS to the first edge in 12 clocks, all modes and phases.
- **SPI, fill and refill:**
  - an empty FIFO gives fill words, and data pushed while CS is inactive replaces the pending fill word;
  - an underrun inside a frame;
  - RX overflow drops words, and the next frame is still aligned.
- **SPI, compiler checks:** SCK too fast, 1-bit words, MISO on the host pin.
- **I2C, at 100 kHz and 400 kHz, with tHD;DAT 0 and 15 clocks:**
  - a write (with its address word);
  - a read ended by a NACK (the unread word stays queued);
  - a combined write-index + repeated START + read;
  - a wrong address (NACK, ignored), including an address one bit off.
  - Every one checks the UM10204 timing and that the target never changes SDA while SCL is high.
- **I2C, clock stretching under back-pressure:**
  - 10 bytes written while the host pops only every 400 us;
  - a read whose bytes the host provides 300 us late.
  - Nothing is lost, SCL is held, and the timing is still met.
- **I2C at the fast-mode minimums** (526 kHz).
- **I2C, an EEPROM-style register file served by the host** (`requests=true`): write with an index, then
  index + repeated START + read across several transactions.
- **I2C, compiler checks:** a non-uio pin, 1 MHz, a clock too slow for 400 kHz, a reserved address.
- **Spec formats:** `targets.json` and `targets.md` compile to the same image.
- **Loopback, both roles concurrently:** `examples/protocols/targets.md` on one chip, with board wires.
  - SM0 `spi_ctrl` (mode 3, 1 MHz) sends three CS frames of 4 words to SM1 `spi_target` and reads its 12 words back;
  - meanwhile SM2 `i2c_ctrl` (400 kHz) writes 3 bytes to SM3 `i2c_target`, then reads 3 back;
  - checks: every word in both directions, the I2C ACKs and address words, and no bus contention.

Result: 290 of 290 checks pass. `jx/test_protocols.jl` (203), `jx/test_compiler.jl` (90), `jx/test_serial2.jl`
(787) and `jx/test_finance.jl` (186) still pass.

### 8. What is not covered

- **SPI:**
  - CS deasserted in the middle of a word: the target finishes the word with the next frame's bits. Restart the SM
    (CTRL) to resynchronise.
  - SCK above clock / 24, or a half-period under 12 clocks.
  - Controllers that sample MISO late.
  - 1-bit words; dual / quad SPI.
  - An RX overflow flag (overflowing words are dropped silently).
- **I2C:**
  - 10-bit addresses, general call, more than one address.
  - Fast-mode Plus (1 MHz): tVD;ACK <= 0.45 us is 22 clocks, less than the 30 the address-ACK path needs.
  - The 50 ns spike filter: the synchroniser does not filter, so a glitch on SCL longer than about 2 clocks can be
    taken as a clock edge.
  - A START or STOP while the target is driving a read byte.
  - SMBus timeouts and bus clear (a target that holds SDA low forever is not released).
  - Without `requests=true`, the host cannot tell how many read bytes the controller will want. It should push only
    what a read may consume, because nothing is prefetched and unread words stay for the next read.

### 9. Pitfalls

Items 1, 3 and 4 were hit as failing runs. Item 5 was found while writing the timing table. The others were
designed around before the first run.

1. **Undriven inputs float high in the model.** With CS active high, CS was "asserted" from reset until the
   controller peer drove it. The target drove MISO, which counted as 24 clocks of driving while CS was inactive. The
   test now drives the bus idle before the image is loaded, as a real board's pull resistors would.
2. **Two SMs cannot share an open-drain pin.** Each pin has one output register bit, and the last SM to write it
   wins, so a controller SM and a target SM on the same SDA do not form a wired-AND. Use two pin pairs and join them
   on the board.
3. **`const` inside a `@testset`.** Julia rejects it, as in Part III. The helpers live at top level.
4. **tVD is not defined while the target stretches.** The first monitor reported a "tVD" of 3681 clocks: the
   register-file test stretches while the host fetches a byte, and only the setup time to the SCL rise matters
   then. The monitor now skips stretched low phases, and the setup time is checked instead.
5. **Setup after a stretch.** The first read path released SCL 4 clocks (80 ns) after putting bit 7 on SDA. That is
   less than tSU;DAT (100 ns). Writing the timing table above found it. The fix was to output the bit before
   `set x` and put the [SU] delay on `set x`. The minimum setup is now 8 + 4·SU clocks, and the tests measure 8
   (400 kHz) and 16 (100 kHz).
6. **The SPI limit is per half-period.** 13 + 11 clocks (P = 24) fails where 12 + 12 passes. State the limit as a
   minimum half-period, not as a frequency.
7. **Y must stay 0.** Every `wait ... timeout` relies on it. A `jmp y--` or `set y` anywhere would turn the
   one-step tests into stalls.
8. **START / STOP versus a data change with tHD;DAT = 0.** An SDA change seen in the same poll round as the SCL
   fall would look like a START. The check one step later, in the I2C program, is what keeps 0 hold times legal. The
   tests run both tHD;DAT = 0 and 15 clocks.

# Part V. With the protocol compiler: JTAG, SWD and PS/2

The contest brief names JTAG, SWD and PS/2 beside UART, SPI and I2C. This part adds them in software only: five
protocol-compiler families, their host layers, peers written from the standards, and tests. The core did not
change. [Section 6](#6-how-the-frozen-core-took-these-on) shows, feature by feature, what it took.

| family | protocol | SMs | program (generated) |
|---|---|---|---|
| JTAG controller (IEEE 1149.1), reset pins, adaptive clocking | `jtag_ctrl` | 1 | 35 instructions (55 with TRST, SRST and RTCK) |
| SWD controller (ARM ADIv5 SW-DP), multi-drop, overrun detection | `swd_ctrl` | 1 | 73 instructions (97 with a 4-period turnaround) |
| SWO trace receiver (asynchronous encoding) | `swo_rx` | 1 | 12 instructions |
| PS/2 host port (the PC side) | `ps2_host` | 1 | 85 instructions |
| PS/2 device (keyboard / mouse side) | `ps2_device` | 1 | 55 instructions |

Files:

- `jx/pwc/protocols_debug.jl`: the five generators.
- `jx/pwc/host_debug.jl` and `tools/pwdebug.py`: the host layers, in Julia and Python. TAP navigation, chain
  discovery and an SVF player (Julia only); ADIv5 register and memory access, TARGETSEL, dormant wake-up; the ITM
  packet decoder; PS/2 scan codes, mouse packets, keyboard and mouse firmware, and the PC-side driver. The two
  languages give the same words on nine cross-check vectors.
- `jx/peers_debug.jl`: the peers.
- `jx/test_debug.jl`: the tests.
- `examples/protocols/debug.{md,json}`, `probe.md`, `chain.svf`: example specs and an SVF file.

```text
clock_hz = 50M
| name  | protocol  | sm | pins                                                        | params      |
|-------|-----------|----|-------------------------------------------------------------|-------------|
| jtag  | jtag_ctrl | 0  | tck=uo0 tms=uo1 tdi=uo2 tdo=ui0 trst=uo4 srst=uio7 rtck=ui1 | tck_hz=1M   |
| swd   | swd_ctrl  | 1  | swclk=uo3 swdio=uio6                                        | swclk_hz=1M |
| trace | swo_rx    | 2  | swo=ui2                                                     | baud=115200 |
| kbd   | ps2_host  | 3  | clk=uio2 data=uio3                                          |             |
```

This is `examples/protocols/probe.md`: a complete debug probe and a keyboard port on the four state machines.
`debug.md` has `ps2_device` in place of the trace pin, wired to the host port of the same chip.

### 1. Split the work

| | on the chip | on the host |
|---|---|---|
| JTAG | TCK, TMS, TDI with exact setup and hold; TDO sampling; 1-16 bits per sequence; TRST and SRST levels; waiting for RTCK on every edge | TAP navigation, which register is scanned, chain discovery, reset pulse lengths, SVF (`PWC.JtagHost`, `PWC.SvfPlayer`) |
| SWD | the whole transaction: request, turnaround of 1-4 periods, ACK, the data phase the ACK allows (or always, for TARGETSEL and overrun detection), both parities, idle cycles | which register, WAIT retries, the DP / AP register protocol, target selection, dormant wake-up (`PWC.SwdHost`) |
| SWO | start-edge detection, centre sampling at 16 or 8 ticks per bit, stop-bit check, dropping whole bytes on overflow | ITM / DWT packet decoding (`PWC.itm_decode`) |
| PS/2 host | framing, start / parity / stop checks, timeouts, inhibit on a full FIFO, request-to-send, acknowledge check | scan code decoding, the command dialogue, resend (`PWC.Ps2HostDriver`) |
| PS/2 device | the clock, framing, parity, bus-idle check, abort and resend on inhibit, command reception and acknowledge | scan codes, mouse packets, the replies, typematic repeat (`PWC.Ps2Keyboard`, `PWC.Ps2Mouse`) |

Two choices are worth a note:

- **JTAG is a sequence primitive, not a TAP state machine.** A header word gives the bit count, the kind (shift,
  TMS vector, reset pins), a level and whether TDO is captured; a data word gives the bits. That is the primitive
  a CMSIS-DAP probe has, so any JTAG layer can sit on it. The chip never needs to know where the TAP is.
- **SWD is a transaction, not a sequence.** The ACK decides what follows within one clock period, which is too
  fast for a host round trip. The program reads the three ACK bits and branches: read the data and check its
  parity, write the data with a parity it computes, or skip the data phase.

### 2. Timing, by counting ticks

An SM tick is 4 x clkdiv clocks. A step at clock t changes a pad from t + 1, and an input edge is visible two
clocks after it happens.

**JTAG shift.** `out pins, 1 side 0 [1]` / `in pins, 1 side 1` / `jmp x--, sb side 1`: TCK is low for 2 ticks and
high for 2. TDI changes at the falling edge, so it has 2 ticks of setup and 2 of hold. `in pins` runs in the step
that raises TCK, so it reads TDO as it was before the edge. TDO must be valid 8 x clkdiv - 3 clocks after TCK
falls: 5 clocks (100 ns) at the maximum rate, clock / 16 = 3.125 MHz. The tests run a peer with a TDO delay of 5
clocks (passes) and 6 (fails).

**JTAG with RTCK.** The two delays become waits: `wait 0 gpio RTCK timeout` before the rising edge and
`wait 1 gpio RTCK timeout` after it. TCK then runs as fast as the target returns it and never faster. A bit takes
10 ticks at least, so the ceiling is 0.4 x tck_hz. Measured with tck_hz = 1 MHz:

| target clock (it synchronises TCK through two flip-flops) | TCK the chip reaches |
|---|---|
| 50 MHz | 403 kHz |
| 6.25 MHz | 417 kHz |
| 833 kHz | 208 kHz |
| 125 kHz | 31 kHz |

A fixed 1 MHz TCK on the 833 kHz target reads a wrong IDCODE; that run is the control in the tests. Each wait
counts Y down (1000 us by default, `rtck_timeout_us`). When RTCK does not follow in that time, the program
drives TCK low and executes `halt`. The host reads CTRL bit 0 as 0, with the program counter on the `halt`, and
restarts the SM.

**SWD.** The same three steps as the JTAG shift, 4 ticks per SWCLK period. Both ends sample SWDIO on the rising
edge and change it after one. The program numbers the rising edges of a transaction R1 to R46 (turnaround 1):

| edges | what |
|---|---|
| R1-R8 | request, driven by the chip |
| R9 | turnaround; the target starts to drive ACK0 |
| R10-R12 | the chip samples ACK0-2 |
| R13-R45 | read: 32 data bits and the parity, sampled by the chip. Write: R13 is the turnaround, R14-R46 data and parity |
| R46 | read: turnaround |

The target's output must be valid 16 x clkdiv - 3 clocks after the rising edge: 13 clocks at clock / 16. The tests
run 13 (passes) and 14 (the ACK is misread and the model reports bus contention).

**SWO.** 16 ticks per bit up to clock / 64, as `uart_rx`; above that 8 ticks per bit, up to clock / 32
(1.5625 Mbaud at 50 MHz). The first sample is 1.5 bits after the step that saw the start edge, the stop bit is
checked at its centre, and the push and the return to `wait` take 2 ticks of the remaining half bit. Both modes
receive a stream whose rate is 2 % off.

**PS/2 host.** 2 us ticks. The idle loop is two steps, so DATA is read within 10 us of a falling clock edge; the
clock stays low for 30-50 us. Each clock cycle of a frame has a 300 us timeout, and a device has 15 ms to start
clocking a command.

**PS/2 device.** 16 ticks per clock period. DATA changes 4 ticks after the rising edge and 4 before the falling
edge: 20 us of setup and hold at 12.5 kHz, where the protocol asks for 5.

### 3. The peers

They are written from the standards, not from the programs (`jx/peers_debug.jl`):

- **`JtagChain`**: any number of TAPs in series, each with the 16-state controller of IEEE 1149.1, an instruction
  register of its own length, IDCODE (or none), a read / write data register, and BYPASS. The TAPs power up in
  arbitrary states. TRST resets them without TCK; SRST changes are logged. With `rtck` the TAPs are clocked by TCK
  synchronised through two flip-flops of a target clock, and return that clock. It checks TMS and TDI setup and
  hold and measures the TCK high and low times.
- **`SwdTarget`**: an SW-DP with a MEM-AP, from ADIv5: line reset, the JTAG-to-SWD sequence, the dormant state
  with the Selection Alert sequence and activation code, request parity, the DPIDR-first rule, WAIT and FAULT,
  sticky flags and ABORT, posted AP reads, RDBUFF, the banked registers DLCR / TARGETID / DLPIDR, turnarounds of
  1-4 periods, overrun detection, and multi-drop selection by TARGETSEL. It checks SWDIO setup and hold on every
  edge it samples. Two of them on the same pins make a multi-drop bus.
- **`SwoSource`** with its own ITM packet encoders: a trace stream as 8N1 frames, back to back or paced.
- **`Ps2Device`** and **`Ps2Port`**: a keyboard and a PC port. The keyboard waits for an idle bus, gives way when
  the host inhibits, resends, and clocks commands in. The port measures clock low / high, setup and hold.

### 4. The tests (`jx/test_debug.jl`, 417 checks)

| area | what is checked |
|---|---|
| JTAG | reset from an arbitrary state; IDCODE; instruction and data scans; a chain of three TAPs with 4-, 5- and 8-bit instruction registers, one without IDCODE (discovery, then a write to the middle TAP through two BYPASS registers); 100 kHz, 1 MHz, 2 MHz at a 48 MHz clock, and the 3.125 MHz maximum with TDO delays 0 / 2 / 5 (6 fails) |
| JTAG reset pins | TRST resets the TAP with no TCK and IDCODE is selected again; SRST is open drain: low when asserted, undriven when released, no contention when the target holds it low |
| JTAG adaptive clocking | targets with 50 MHz, 6.25 MHz, 833 kHz and 125 kHz clocks: chain discovery and scans correct, TCK never ahead of RTCK; the same slow target with a fixed TCK fails; a target whose clock stops: the SM halts with TCK low after the timeout, the host restarts it and reads the IDCODE again |
| SVF | `chain.svf` on the three-TAP chain: header and trailer bits, sticky TDI / MASK, RUNTEST, a scan that ends in Pause-DR; a wrong expectation is reported; TRST through the pin; masked bits ignored |
| SWD | select from JTAG; DPIDR; power-up; MEM-AP IDR; memory write and read-back; WAIT retried for reads and writes; FAULT and the sticky flags; write parity made on the chip; read parity checked on the chip; requests with bad parity and the DPIDR-first rule (no answer, recovery by line reset); 100 kHz, 1 MHz and the maximum with output delays 1 / 6 / 13 (14 fails) and 0 / 8 idle cycles |
| SWD turnaround | 2, 3 and 4 periods: memory access, WAIT, DLCR read back; a chip compiled for another length gets no usable answer |
| SWD multi-drop | two targets on one bus: neither answers a plain DPIDR read; TARGETSEL selects one; TARGETID and DLPIDR show which; each one's memory is written and only its own changes; an id nobody has selects nobody; no contention at any time |
| SWD overrun detection | with ORUNDETECT set, WAIT is followed by the data phase and the two stay in step, for reads and writes; the control (host skipping the data phase) loses step until a line reset |
| SWD dormant | a dormant DP ignores line reset and JTAG-to-SWD, wakes on the alert sequence, goes dormant again on 0xE3BC |
| SWO | an ITM stream (sync, text, 32-bit value, timestamps, a DWT packet, overflow) at 115200 to 1562500 baud, and 1.5 Mbaud from 48 MHz; a 2 % rate error both ways at 16 and at 8 ticks; a continuous stream at 460800 baud arrives whole, at 781250 baud bytes are lost whole; frames with a bad stop bit dropped; with nobody reading, four bytes kept, the rest dropped whole, the stream still aligned |
| PS/2 host | bytes at 30 / 40 / 50 us half periods; bad parity and stop; a device that stops in a frame; typed text decoded; a full RX FIFO inhibits the device and nothing is lost; commands with acknowledge; a command racing a scan code at 16 offsets; no device (0x500) |
| PS/2 device | frames at 10, 12.5 and 16 kHz with clock and setup / hold limits; an inhibit in the middle of a frame (the byte is sent again); commands from the host, with good and bad parity; a command while a scan code waits |
| PS/2 keyboard and mouse | the chip's device port with keyboard firmware against its host port with the PC driver: reset, id, LEDs, typematic rate, an unknown command refused, typing with Shift, keys with the 0xE0 prefix, Pause, repeats of a held key; a mouse with and without the wheel, movement packets with sign and overflow; a resend after a parity error |
| together | `debug.json` and `debug.md` give the same image; `probe.md`: JTAG with RTCK and reset pins, SWD, an ITM trace and a keyboard at once; `debug.md`: a JTAG scan and an SWD memory access interleaved while the chip's PS/2 device types into its own host port |

Result: 417 of 417 checks pass, also when the model returns garbage from a disabled SRAM (`PW_MEN_X=1`). Every
trace of the suite but one (longer than 4 M clocks) was then replayed on the generated Verilog, comparing every
output on every clock: 83 traces, 31.08 M clocks, 0 mismatches.

### 5. What is not covered, and why

Everything in this list needs something the chip does not have. Nothing here is left out for lack of a program.

- **JTAG, SWD and SPI above clock / 8.** A bit needs two steps, one for each clock phase, and an SM steps once
  every 4 clocks: 6.25 MHz at 50 MHz. `swd_ctrl` reaches that on version 4.6 with `fast=true` (its loops were two
  instructions already). `jtag_ctrl` and `spi_ctrl` need output and input in the same step, which is the XCHG
  instruction of version 4.7 ([section 8](#8-version-47-what-a-small-change-in-the-core-buys)); on 4.6 they
  stop at clock / 16 and clock / 32. Faster than clock / 8 needs a state machine that steps every clock.
- **Continuous SWO at the top line rate.** The RX FIFO is four words and the host reads it over SPI. With the host
  clock at clock / 16, a stream at 460800 baud (46 k bytes/s) is received whole and 781250 baud back to back loses
  bytes. The host port also runs at clock / 8, and in the model that carries 781250 baud (78 k bytes/s) whole;
  that setting is measured but not yet in the test file. At clock / 4 the host port no longer works. So
  1.5625 Mbaud back to back (156 k bytes/s) needs a deeper FIFO or a faster host port: a change to the core. Faster lines
  work today when the bytes come in bursts of up to four (the tests pace 1.5625 Mbaud at 17 k bytes/s). Bytes are
  dropped whole, so the packets after a gap decode again.
- **Adaptive clocking above clock / 40.** With the timeout a bit is ten steps: 1.25 MHz at 50 MHz.
- **Typematic repeat without the host.** The repeat timer is in the firmware (`ps2_kbd_tick!`); the chip sends
  what the host queues.
- **Electrical levels.** The pads are 3.3 V. A 5 V PS/2 device or a 1.8 V debug port needs level shifters, and
  PS/2 and SRST need pull-ups.

Not attempted, although the core may allow it:

- **SWO in Manchester encoding.** The fast lane decodes Manchester at the full clock rate and can start a frame on
  a one-bit sync pattern, so single frames of up to 8 bytes look possible. Frames that follow each other closely
  would need the lane re-armed between them by an SM, and that latency has not been measured. The asynchronous
  encoding above is what was built and tested.

Host software that was not written: boundary-scan description (BSDL) handling, the SVF `PIO` / `PIOMAP` commands
(parallel pins), and SWD overrun recovery beyond the line reset.

### 6. How the frozen core took these on

None of these protocols was in the design when the 4.6 core was frozen. Each arrives on the chip the same
way:

1. **A row in a spec.** `| jtag | jtag_ctrl | 0 | tck=uo0 ... rtck=ui1 | tck_hz=1M |`.
2. **The generator runs.** `jx/pwc/pwc.jl` calls the family's function with the pins and parameters. It writes a
   state-machine program for exactly that row: the pins become `.define` lines, the rate becomes a clock divider,
   and options add or remove instructions.
3. **The assembler** (`tools/pwasm.py`) turns the program into 32-bit instruction words and the SM's register
   values.
4. **The image.** `image.json` is the ordered list of host register writes: 24 writes for `probe.md`.
5. **The host loads it over SPI** into the SM's quarter of the program SRAM and starts the SMs together.

So a feature is adopted by changing the program the compiler emits, never the hardware under it:

| feature | what changed | cost on the chip | instructions it rests on |
|---|---|---|---|
| JTAG shifts and TMS vectors | new family | 35 instructions, 1 SM | `out pins` / `in pins` with side-set for TCK; `set pins` for TMS |
| TRST, SRST | two optional pins in the row; a third command kind | +4 instructions per pin | `setp` (write one absolute pin); the open-drain mask for SRST on a uio pin |
| Adaptive clocking, with a timeout | one optional pin, `rtck`; parameter `rtck_timeout_us` | +12 instructions | `wait 0 / 1 gpio ... timeout` on an arbitrary pin, counting Y down, with the side-set still applied while it waits; `jmp c`; `halt` |
| SWD transaction | new family | 73 instructions, 1 SM | `dirp` to turn SWDIO round; `cmp` and `jmp nz` on the ACK; `par` and `xor` for both parities; `tst` on the RnW bit |
| Turnaround of 2-4 periods | parameter `turnaround` | +8 instructions per extra period | two `nop side` per extra clock, at the four places a turnaround occurs |
| Multi-drop, overrun detection | bit 9 of the TX word | +6 instructions | `shr` and `jmp z` in the WAIT / FAULT path jump into the read or write code that is already there |
| Dormant wake-up, JTAG-to-SWD, line reset | none: host words | 0 | the raw-output command the first version already had |
| SWO | new family | 12 instructions, 1 SM | `wait 0 pin`, delays, `in pins`, `jmp pin`, `push noblock` |
| ITM decoding, SVF, chain discovery | none: host code | 0 | - |
| PS/2 host and device | two new families | 85 and 55 instructions | open-drain pins, `wait ... timeout` counting down Y, `par` for the parity, `mov y, status` to see a full FIFO |
| Scan codes with 0xE0, Pause, Shift, mouse packets, keyboard and mouse firmware, resend, typematic | none: host code | 0 | - |

One instruction set carried all of it. Three properties of the chip did the work:

- **Per-instruction side-set and delay.** A clock and a data pin change in the same step, with a known number of
  ticks between steps. That is what makes the setup and hold figures above exact instead of measured.
- **An ALU with flags, and parity as an operation.** The SWD program decides on the ACK and makes and checks
  parity in the turnaround, where the wire leaves no time for the host. The PS/2 programs check a frame before
  the host sees it.
- **`wait` on any pin, with an optional timeout.** Adaptive clocking is two `wait`s, and their timeout is what
  turns a dead target into a halted SM. PS/2 follows a clock it does not own and still notices a device that
  stops.

What changed between two variants of a family is small and visible. The shift loop of `jtag_ctrl`, without and
with `rtck`:

```text
sb: out pins, 1 side 0 [1]      |  sb: out pins, 1 side 0
    in pins, 1 side 1           |      set y, 4000 side 0
    jmp x--, sb side 1          |      wait 0 gpio RTCK timeout side 0 [1]
                                |      jmp c, tmo side 0
                                |      in pins, 1 side 1
                                |      set y, 4000 side 1
                                |      wait 1 gpio RTCK timeout side 1
                                |      jmp c, tmo side 1
                                |      jmp x--, sb side 1
```

(4000 ticks of 250 ns is the 1000 us default at tck_hz = 1 MHz. The capture flag moves from Y to Z to free Y for
the count.)

`julia jx/pwc/pwc.jl examples/protocols/probe.md -o out/` writes these programs as `.pws` files beside the image,
so what the chip runs for a given row can always be read.

### 7. Pitfalls

The programs of the first step (JTAG, SWD, PS/2) passed their first run; the twelve checks that failed then were
wrong expectations in the test. The second step (reset pins, RTCK, turnaround, multi-drop, overrun detection,
dormant, SWO, the PS/2 layers) had fourteen failing checks in its first run. One was a bug in the host code, one a
bug in a peer, the rest were the test. Each is a point about the protocols or the chip:

1. **A fractional clkdiv is exact on average, not per period.** At 1 MHz from 50 MHz clkdiv is 3.125, so a
   4-tick TCK period is 48 or 52 clocks. JTAG and SWD do not care. The tests check the average and the shortest
   period; rates with an integer divider (the maximum, and 2 MHz at 48 MHz) are exact.
2. **The host port has priority.** Two commands pushed back to back are sent back to back, before the device's
   0xFA to the first. A driver waits for the reply, as a PC does.
3. **A broken frame needs the timeout to end it.** A frame that follows within 300 us of a device that stopped is
   read as the rest of the broken one.
4. **A command queued during a frame waits.** The chip finishes reading the scan code first. The real race is a
   command and a start bit in the same few microseconds; the test sweeps that offset and the keyboard gives way.
5. **Request bytes have known values.** The test checks the six every probe sends (0xA5, 0x81, 0x8D, 0xB1, 0xBD,
   0xBB) and the TARGETSEL word.
6. **Integer literals have a width.** `0xf << 13` is 0 in Julia (a UInt8 shift). This cost three test expectations
   and one line of the SWD peer, where `0x1a << 4` never matched the activation code.
7. **DP register 0x4 is banked.** After reading DLPIDR, SELECT still pointed at bank 3 and the power-up sequence
   wrote the wrong register. `swd_powerup!` now selects bank 0 first. This was the host bug.
8. **A scan that ends in Pause-DR is not updated.** Its bits stay in the shift register and come out of the next
   scan. The SVF file expects them there; the test first expected an Update that the standard does not make.
9. **Serve every FIFO in every loop.** With a trace stream running, a host that polls the SWO FIFO only between
   JTAG scans loses bytes. The host loop now reads all FIFOs on each pass.
10. **Pins before the image is loaded.** Every uo pin is low from reset until the image sets it, so TRST on a uo
    pin holds the target in reset while the chip is configured. The chain model counts that reset. SRST belongs on
    a uio pin, which is an input until then.
11. **`const` inside a `@testset`,** again (Parts III and IV).

### 8. Version 4.7: what a small change in the core buys

Everything above runs on version 4.6. Version 4.7 is the same core with the changes below. The first three were
chosen from what this part ran into:

| change | where | why |
|---|---|---|
| `xchg dst, n`: an `out` that also shifts n bits in from the pins, in the same step ([ISA](ISA.md#xchg-version-47)) | one flag bit of `out`, no new registers | JTAG and SPI move a bit each way per clock. With `out` and `in` as separate steps a bit is three instructions; with `xchg` it is two, and the input is sampled at the end of the bit, where the target's output has had a whole period |
| The RX read word carries the FIFO level in bits [18:16] | host read multiplexer | a host can drain the FIFO in one streaming transfer and stop at level 0. In 4.7 and 4.8 that could lose a word that arrived while the empty FIFO was read ([fixed in 4.9](VERIFICATION.md#6-defects-of-version-48-fixed-in-49)) |
| Reset synchroniser | `src/project.v`, two flip-flops | `rst_n` comes from the board, not from the clock. It is asserted asynchronously and released on a clock edge through two flip-flops, so every register leaves reset in the same clock |
| The lane receiver's done and CRC-good flags are set one clock after the frame end | fast lane, one flip-flop | the CRC check uses the registered CRC |
| The FIX engine is removed | registers `0x496`-`0x49F` are reserved: they read 0 and ignore writes | fixed-function logic for one message format; `tools/pwcop.py` no longer has FIX helpers |

`fast=true` selects the two-step loops:

| family | 4.6 | 4.7 with `fast=true` |
|---|---|---|
| `jtag_ctrl` | TCK clock / 16 = 3.125 MHz | clock / 8 = 6.25 MHz; TDO delays 0 / 2 / 5 clocks pass, 6 fails (the same bound as before, at twice the rate) |
| `spi_ctrl` | SCK clock / 32 = 1.5625 MHz | clock / 8 = 6.25 MHz, modes 0-3, 5 to 16 bits, both bit orders |
| `swd_ctrl` | SWCLK clock / 16, or clock / 8 with `fast=true` | the same (it needs no XCHG) |

Tests: `jx/test_v47.jl` (160 checks) for the instruction, the level field and the fast loops; every other suite
passes unchanged apart from three checks of the version register and the FIX tests of `jx/test_cop.jl`, which were
removed with the engine. A program without `xchg` assembles to the same
words on both versions. All programs and compiler images written for 4.6 run unchanged on 4.7 (the whole test set
passes on it).

