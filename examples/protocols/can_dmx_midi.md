# The single-direction halves of three families, each on its own state machine: a CAN transmitter and a listen-only
# CAN receiver on separate pins (the `can` family of can_node.json is the two together), a DMX512 receiver, and a
# MIDI input.
#   julia --project=. jx/pwc/pwc.jl examples/protocols/can_dmx_midi.md -o out/

clock_hz = 50M

| name    | protocol | sm | pins           | params            |
|---------|----------|----|----------------|-------------------|
| can_out | can_tx   |    | tx=uo4 rx=ui2  | bitrate=125000    |
| can_mon | can_rx   |    | rx=ui3         | bitrate=125000    |
| lights  | dmx_rx   |    | rx=ui0         |                   |
| keys    | midi_rx  |    | rx=ui1         | error_flag=v6     |
