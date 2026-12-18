# Example: both roles of SPI and I2C on one chip (the same chip as targets.json)
# The controllers talk to the targets through board wires: uo1-uo3 -> ui0-ui2 (SCK, MOSI, CS), MISO on uio2,
# and the two I2C pin pairs uio0/uio1 and uio4/uio5 joined into one bus (pull-ups). jx/test_targets.jl runs it.

clock_hz = 50M

| name   | protocol   | sm | pins                                  | params                           |
|--------|------------|----|---------------------------------------|----------------------------------|
| flash  | spi_ctrl   | 0  | sck=uo1 mosi=uo2 miso=uio2 cs=uo3     | sck_hz=1M mode=3 bits=8          |
| periph | spi_target | 1  | sck=ui0 mosi=ui1 miso=uio2 cs=ui2     | mode=3 bits=8 sck_hz=1M          |
| bus    | i2c_ctrl   | 2  | sda=uio0 scl=uio1                     | scl_hz=400k                      |
| dev    | i2c_target | 3  | sda=uio4 scl=uio5                     | address=0x50 scl_hz=400k         |
