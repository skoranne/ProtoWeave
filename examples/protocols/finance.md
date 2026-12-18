# A market-data feed handler and an order-entry gate on one chip (docs/FINANCE.md).
#  feed:   ITCH 5.0 over MoldUDP64 in on uio0-7 (4-phase byte handshake REQ ui0 / ACK uo0, SOP ui1): only Add Order,
#          Order Executed and Trade messages for Stock Locates 1, 300 and 9000 reach the host; a sequence gap raises v0.
#  orders: OUCH 4.2 Enter Order over SoupBinTCP out on uo1 (clock), uo2-uo5 (4 data), uo6 (frame, active low), with
#          max 10000 shares per order, at most 100 orders per 1000 us, and a kill input on v0: a gap on the feed stops
#          order entry. A risk reject raises v1. The throttle window runs on its own state machine (tok v2, take v3).

clock_hz = 50M

| name   | protocol          | sm | pins                                                          | params                                                        |
|--------|-------------------|----|---------------------------------------------------------------|---------------------------------------------------------------|
| feed   | itch_moldudp64_rx |    | data=uio0 req=ui0 ack=uo0 sop=ui1 gap=v0                      | types=AEP locates=1,300,9000                                  |
| orders | ouch_soupbin_tx   |    | clk=uo1 data=uo2 frame=uo6 kill=v0 flag=v1 tok=v2 take=v3     | width=4 max_shares=10000 throttle_orders=100 throttle_window_us=1000 |
