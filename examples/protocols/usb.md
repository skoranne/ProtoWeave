# USB: a low-speed device on the state machines, or full-speed framing on the fast lane

clock_hz = 48M

| name  | protocol      | sm | pins                         | params |
|-------|---------------|----|------------------------------|--------|
| kbd   | usb_ls_device | 0  | dp=uio0 dm=uio1              |        |
