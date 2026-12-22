# Example: a full debug probe and a PS/2 port on one chip
# JTAG with both reset pins and adaptive clocking (RTCK), SWD, the SWO trace pin, and a PS/2 host port.
# jx/test_debug.jl runs it against a TAP chain that returns RTCK, an SW-DP, an ITM trace source and a keyboard.

clock_hz = 50M

| name  | protocol  | sm | pins                                                  | params          |
|-------|-----------|----|-------------------------------------------------------|-----------------|
| jtag  | jtag_ctrl | 0  | tck=uo0 tms=uo1 tdi=uo2 tdo=ui0 trst=uo4 srst=uio7 rtck=ui1 | tck_hz=1M |
| swd   | swd_ctrl  | 1  | swclk=uo3 swdio=uio6                                  | swclk_hz=1M     |
| trace | swo_rx    | 2  | swo=ui2                                               | baud=115200     |
| kbd   | ps2_host  | 3  | clk=uio2 data=uio3                                    |                 |
