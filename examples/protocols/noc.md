# On-chip interconnect links brought out to pins: an AXI4-Stream source and sink, and a 4-phase asynchronous
# (bundled-data) receiver. Data buses are `width` consecutive pins from `data`.

clock_hz = 50M

| name     | protocol  | sm | pins                                    | params              |
|----------|-----------|----|-----------------------------------------|---------------------|
| s_out    | axis_tx   |    | clk=uio0 valid=uio1 ready=ui0 data=uo0  | clk_hz=250k width=4 |
| s_in     | axis_rx   |    | clk=ui1 valid=ui2 ready=uo4 data=uio4   | clk_hz=250k width=4 |
| async_in | hs4_rx    |    | req=ui3 ack=uo5 data=uio2               | width=2             |
