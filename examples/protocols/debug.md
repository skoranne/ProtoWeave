# Example: a debug probe and both ends of PS/2 on one chip (the same chip as debug.json)
# JTAG and SWD go to a target board. The PS/2 device (the chip as a keyboard) is wired to the PS/2 host port on the
# same chip: uio0 - uio2 (clock) and uio1 - uio3 (data), each line with a pull-up. jx/test_debug.jl runs it.

clock_hz = 50M

| name | protocol   | sm | pins                            | params          |
|------|------------|----|---------------------------------|-----------------|
| jtag | jtag_ctrl  | 0  | tck=uo0 tms=uo1 tdi=uo2 tdo=ui0 | tck_hz=1M       |
| swd  | swd_ctrl   | 1  | swclk=uo3 swdio=uio6            | swclk_hz=1M     |
| key  | ps2_device | 2  | clk=uio0 data=uio1              | clock_hz=12500  |
| kbd  | ps2_host   | 3  | clk=uio2 data=uio3              |                 |
