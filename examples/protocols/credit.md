# A credit-based flit link, both ends on one chip over the virtual pins (v0-v7 never reach a pad): the sender sends a
# flit only when it holds a credit, and the receiver grants one credit per free FIFO slot.
#   julia --project=. jx/pwc/pwc.jl examples/protocols/credit.md -o out/

clock_hz = 50M

| name | protocol  | sm | pins                        | params  |
|------|-----------|----|-----------------------------|---------|
| src  | credit_tx |    | data=v4 valid=v0 credit=v1  | width=4 |
| dst  | credit_rx |    | data=v4 valid=v0 credit=v1  | width=4 |
