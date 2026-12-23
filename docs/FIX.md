# FIX and SoupBinTCP sessions in software

Four protocol-compiler families for the session side of trading links. They are software only: state-machine
programs on the unchanged 4.7 silicon, compiled from a spec like any other protocol. No register, pin or gate of the chip
changed for them.

| family | SMs | instructions | what the chip does |
|---|---|---|---|
| `fix_rx` | 1 | 155 of 256 | splits FIX tag=value messages into fields as the bytes arrive, checks BodyLength (9) and CheckSum (10), reports MsgType (35), MsgSeqNum (34) and the values of up to four chosen tags |
| `fix_tx` | 1 | 90 | sends the message bytes the host gives it and appends the trailer `10=ddd<SOH>` it computed |
| `soupbin_rx` | 1 | 59 | splits a SoupBinTCP stream into packets, absorbs server heartbeats, reports the chosen packet types, reports silence and drives an `alive` pin |
| `soupbin_tx` | 1 | 40 | sends the host's packets and, when the host has sent nothing for a second, a client heartbeat of its own |

Code: `jx/pwc/protocols_fix.jl`, `jx/pwc/protocols_soup.jl`. Example specs: `examples/protocols/fix.json`,
`examples/protocols/soupbin.json`. Host tools: `tools/pwfix.py`, `tools/pwsoup.py`. Tests: `jx/test_fix.jl` (94
checks), `jx/test_soup.jl` (34 checks).

## What is on the chip and what is not

This is not a FIX engine on the chip, and the split matters for reading the rest of this page.

| | where |
|---|---|
| field splitting, BodyLength check, CheckSum check, decimal conversion of MsgSeqNum, the trailer of outgoing messages | chip (`fix_rx`, `fix_tx`) |
| session layer: Logon, Heartbeat, TestRequest, ResendRequest, SequenceReset, Logout, sequence numbers | host (`PWC.FixSession`, `tools/pwfix.py`) |
| application messages (orders, executions): building them, acting on them | host |
| TCP, TLS | host. There is no network stack on the chip: the messages reach it as a byte stream on pins |
| SoupBinTCP framing, server-heartbeat absorption, silence watchdog, client heartbeat | chip (`soupbin_rx`, `soupbin_tx`) |
| SoupBinTCP login (packet `L`), what to do with sequenced data | host (`PWC.soup_login_request`) |

Not handled by `fix_rx`: length-prefixed data fields whose value may contain SOH (RawData 96, XmlData 213 and the
like), tag numbers above 65535, repeating-group structure (the fields are reported flat), and the high bits of
MsgSeqNum (the chip reports it modulo 65536; the host session rebuilds the full number as the value nearest the one
it expects). The FIX heartbeat is a host message: it carries MsgSeqNum and SendingTime, which the state machine
does not have. The SoupBinTCP client heartbeat has no fields, so the chip sends that one itself.

## The byte interfaces

Both receivers take the stream on the 4-phase byte input of the ITCH family: 8 data pins from `data` (data+0 = bit
0), `req` from the source, `ack` to it. The source puts a byte on the pins and raises REQ; the chip raises ACK when
it has taken the byte; the source drops REQ; the chip drops ACK. A full RX FIFO stalls the handshake, so the host
may be slow without losing data. `fix_rx` takes an optional `sop` pin, high with the first byte of a message: the
parser restarts there, and a message that was cut short is reported.

Both senders use the line of `ouch_soupbin_tx`: `frame` low for one message, 1, 2 or 4 data pins, `clk` idle low,
data changing with the falling edge and sampled on the rising edge, most significant bits first.

## `fix_rx`: RX FIFO words

Markers have bit 15 set.

| word | meaning |
|---|---|
| `0x8001`, T | MsgType: one or two characters, the last one in the low byte |
| `0x8002`, S | MsgSeqNum modulo 65536 |
| `0x8005`, tag, bytes... | a tag of `extract` and its value, one byte per word (an empty value gives no bytes) |
| `0x8004` | the message before this one was cut short (SOP arrived inside it) |
| `0x8010 \| 1 \| 2` | end of message: bit 0 = CheckSum correct, bit 1 = BodyLength correct |

The sum runs over every byte before `10=`, as the specification defines it, so a message with a wrong BodyLength
but a CheckSum computed over the bytes actually sent is reported as "CheckSum correct, BodyLength wrong".

`PWC.fix_rx_decode(words)` returns the messages and the words of a message that has not ended yet.

Measured at 50 MHz with a source that answers in one clock: 90.7 clocks per byte, 551 kB/s, about 4,500 messages of
121 bytes per second. A FIFO word takes one 32-bit SPI word to read, so with `extract` the host port is the limit.

## `fix_tx`: TX FIFO words

One byte per word from `8=` up to and including the SOH before the trailer (`PWC.fix_frame` builds it, BodyLength
included), then the word `0x8000`. The SM sends the bytes, adds them, and appends `10=`, three decimal digits and
SOH. One RX word per message says how many bytes went out.

## The session layer on the host

`PWC.FixSession(sender, target; heartbeat_s)` follows the session-level rules of FIX 4.4:

- a message that fails the CheckSum or BodyLength check is ignored and its sequence number is not consumed;
- MsgSeqNum higher than expected: ResendRequest (7 = the expected number, 16 = 0); a Logon is answered first;
- MsgSeqNum lower than expected without PossDupFlag: Logout with the reason;
- TestRequest: Heartbeat with its TestReqID;
- ResendRequest: SequenceReset-GapFill over the requested range with PossDupFlag and OrigSendingTime (application
  messages are not stored, so they are gap-filled, not resent);
- SequenceReset: the expected number moves forward, never back;
- Logout: Logout.

```julia
s = PWC.FixSession("PWEAVE", "BROKER"; heartbeat_s=30)
for frame in PWC.fix_logon!(s); hpush!(sim, tx, PWC.fix_tx_words(frame)); end
msgs, rest = PWC.fix_rx_decode(words)
for m in msgs, frame in PWC.fix_receive!(s, m)
    hpush!(sim, tx, PWC.fix_tx_words(frame))
end
```

What `FixSession` does not do: timers (the host decides when to send a Heartbeat or a TestRequest), storing sent
application messages for a true resend, ResetSeqNumFlag, encryption, and FIXT 1.1 / FIX 5.0 application versioning.

## `soupbin_rx`: RX FIFO words

| word | meaning |
|---|---|
| `0x8100 \| type`, length, bytes... | a packet: its type character, the payload length, and the payload one byte per word (at most `head` bytes) |
| `0x8006` | no packet started for `silence_ms` (repeated once per period); `alive` is low until the next packet |
| `0x8004` | a packet with length 0: the stream is out of step |

Parameters: `types` (the types to report; default all), `heartbeats` (report `H` too; default: absorbed on the
chip), `head` (payload bytes forwarded per packet; 0 gives headers only), `silence_ms` (default 15000, the
specification's limit; 0 switches the watchdog off).

Measured at 50 MHz: 47 clocks per byte with `head=0` (1.06 MB/s), 32 clocks per byte for packets that are skipped
(1.56 MB/s). With every payload byte forwarded the host SPI port is the limit (55 kB/s in the golden model's host
loop).

## `soupbin_tx`

One byte per word (`PWC.soup_packet(type, payload)` gives the bytes: length, type, payload), then `0x8000`. With
`heartbeat_ms` (default 1000) the SM sends `00 01 'R'` when the TX FIFO has been empty that long; the interval
starts again after every packet. At 50 MHz the compiled interval is 1000.0 ms.

## Tests

`jx/test_fix.jl` and `jx/test_soup.jl` compile each spec with `compile_spec` and load the image through the
bit-level host SPI port of the golden model. The FIX messages come from `jx/peers_fix.jl`, a builder and a checker
written from the FIX 4.4 specification that share no code with the generators or with the host helpers; the
SoupBinTCP packets are built byte by byte in the test. The byte source and the line receiver are the transports of
`jx/peers_finance.jl`.

| test | what is checked |
|---|---|
| `fix_rx`, fixed messages | type, sequence number, both checks and three extracted tags for ten messages, among them a wrong CheckSum, a wrong BodyLength, a two-character MsgType, a sequence number above 65535, an empty value and a 200-byte text field; the peer's checker must agree on every message |
| `fix_rx`, random | 60 random messages with random faults, the host not reading until the FIFO has been full for a long time: nothing lost, every verdict right |
| `fix_rx`, SOP | a message cut after 40 bytes is reported and the next two are parsed |
| `fix_tx` | eight messages; the trailers chosen to give 000, 007, 099, 100 and 255; the peer's checker accepts every frame on the line |
| session | Logon, TestRequest, an order, a garbled order, a gap answered by ResendRequest, a gap fill, a ResendRequest answered by a gap fill, Logout: counterparty messages in through `fix_rx`, answers out through `fix_tx`, every answer checked on the line |
| `soupbin_rx` | 42 packets of six types with lengths from 0 to 300 under back-pressure; type filter and `head`; heartbeats on request; a length of 0 |
| `soupbin_rx`, silence | heartbeats keep `alive` high; silence is reported between 1.8 ms and 2.3 ms for a 2 ms setting, once per period; the next packet raises `alive` |
| `soupbin_tx` | login request layout, packets byte-exact on the line, client heartbeats 2 ms apart within 2 %, the interval restarting after a host packet, none with `heartbeat_ms=0` |
| one chip | login out, login accepted and six ITCH messages as sequenced data in, heartbeats in both directions, then the server goes quiet |

The watchdog and heartbeat intervals are tested in milliseconds, not at 1 s and 15 s: the golden model runs about
a million clocks per second. The programs are the same; only two loop counts differ, and the tests compile the real
values and check the intervals the compiler reports.

What these tests are not: there is no run against a real FIX counterparty or exchange gateway, no TCP in the loop,
and no replay of these suites on the generated Verilog yet (they can be added to `jx/trace_equiv.jl` with
`PW_TESTS`, as the debug-probe suite was).

```sh
julia --project=<env with JSON> jx/test_fix.jl      # 94 checks, about 25 s
julia --project=<env with JSON> jx/test_soup.jl     # 34 checks, about 25 s
python3 tools/pwfix.py selftest; python3 tools/pwsoup.py selftest
```
