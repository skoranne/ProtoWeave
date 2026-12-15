# ProtoWeave user guide: adding a protocol

ProtoWeave can learn a protocol after the chip is made: you write a program for one state machine (SM), load it
over the host SPI port, and drive it from host software. This guide walks through the steps, using the USB 1.1
low-speed device in [`programs/usb_ls_dev.pws`](../programs/usb_ls_dev.pws) as the worked example. The instruction
set is in [ISA.md](ISA.md) and the register map and host protocol are in [ARCHITECTURE.md](ARCHITECTURE.md).

> Most users do not need this guide: the protocol compiler ([PROTOCOL_COMPILER.md](PROTOCOL_COMPILER.md)) generates
> the programs and the whole chip configuration from a JSON or table description of the interfaces, for the UART
> family, SPI, I2C, USB, CAN, 10BASE-T and NoC links, and a new protocol can be added to it as a short Julia
> function. This guide is for writing a protocol program by hand, and explains what the compiler's generators do.
> Property checking for a new protocol (Lean, SymbiYosys, gate level) is in [FORMAL.md](FORMAL.md).

A protocol consists of four things:

| piece | file | runs on |
|---|---|---|
| SM program and its configuration (clock divider, pin map, shifts, CRC) | `programs/<name>.pws` | the chip |
| host driver: FIFO formats, staging, decoding | `tools/pw<name>.py` (or your firmware) | the demo board MCU / PC |
| protocol peer model, written from the specification | `jx/peers.jl`, `test/test.py` | simulation |
| tests | `jx/test_protocols.jl` (golden model), `test/test.py` (RTL, gate level) | simulation |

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

## 8. Finish

- Add the program to the README table and its tests to [VERIFICATION.md](VERIFICATION.md).
- Run the whole Julia suite: a change to a shared helper (the bus model, the loader) must not break other
  protocols.
- Run `jx/trace_equiv.jl`. It replays every golden-model trace, including the new protocol's, on the generated
  Verilog, every output on every clock.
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
