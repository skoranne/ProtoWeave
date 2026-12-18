# LIN responder + DMX512 transmitter + 1-Wire master on one chip (the same image as serial2.json).
#   julia --project=<env with JSON> jx/pwc/pwc.jl examples/protocols/serial2.md -o out/

clock_hz = 50M

| name    | protocol | sm | pins     | params                              |
|---------|----------|----|----------|-------------------------------------|
| bus     | lin      |    | bus=uio0 | baud=19200 respond_id=33 trigger=v7 |
| dmx     | dmx_tx   |    | tx=uo1   | break_us=176 mab_us=12              |
| sensors | onewire  |    | bus=uio3 |                                     |
