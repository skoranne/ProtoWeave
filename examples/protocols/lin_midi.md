# LIN commander through a transceiver (TXD / RXD) + MIDI in and out.
#   julia --project=<env with JSON> jx/pwc/pwc.jl examples/protocols/lin_midi.md -o out/

clock_hz = 50M

| name | protocol | sm | pins          | params                          |
|------|----------|----|---------------|---------------------------------|
| body | lin      |    | tx=uo3 rx=ui2 | baud=19200 break_bits=13        |
| midi | midi     |    | tx=uo0 rx=ui0 | drop=248,254 error_flag=v6      |
