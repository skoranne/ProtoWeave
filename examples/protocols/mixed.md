# Example: four protocols on one chip (the same chip as mixed.json)

clock_hz = 50M

| name    | protocol | sm | pins                                 | params                     |
|---------|----------|----|--------------------------------------|----------------------------|
| console | uart_tx  |    | tx=uo0                               | baud=115200                |
| gps     | uart_rx  |    | rx=ui0                               | baud=9600 data_bits=7 parity=even |
| flash   | spi_ctrl |    | sck=uo1 mosi=uo2 miso=ui1 cs=uo3     | sck_hz=1M mode=0 bits=8    |
| sensor  | i2c_ctrl |    | sda=uio0 scl=uio1                    | scl_hz=100k                |
