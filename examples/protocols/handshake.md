# Asynchronous bundled-data links brought out to pins: a 4-phase sender, and a 2-phase sender and receiver.
# Data buses are `width` consecutive pins from `data`.
#   julia --project=. jx/pwc/pwc.jl examples/protocols/handshake.md -o out/

clock_hz = 50M

| name  | protocol | sm | pins                         | params  |
|-------|----------|----|------------------------------|---------|
| out4  | hs4_tx   |    | data=uo0 req=uo4 ack=ui0     | width=4 |
| out2  | hs2_tx   |    | data=uio0 req=uo5 ack=ui1    | width=4 |
| in2   | hs2_rx   |    | data=uio4 req=ui2 ack=uo6    | width=4 |
