# Host side of LIN, DMX512, MIDI and 1-Wire (protocols_serial2.jl): FIFO word builders and decoders. The same
# functions in Python are in tools/pwserial2.py.

# -------------------------------------------------------------------------------------------------------- LIN
"""Protected identifier: ID[5:0], P0 = ID0^ID1^ID2^ID4 (bit 6), P1 = !(ID1^ID3^ID4^ID5) (bit 7)."""
lin_pid(id::Integer) = Int(lin_pid_byte(Int(id)))
"""LIN checksum: inverted 8-bit sum with carry (each carry added back) over the data (classic) or the PID and the
data (enhanced, LIN 2.x). Frame identifiers 60-63 always use the classic checksum."""
function lin_checksum(data; id=nothing, enhanced=true)
    s = (enhanced && id !== nothing && (Int(id) & 0x3f) < 60) ? lin_pid(id) : 0
    for b in data
        s += Int(b)
        s >= 256 && (s -= 255)
    end
    return (~s) & 0xff
end
"TX words for a commander header: break + sync 0x55, PID (`pid` overrides, e.g. to send a bad parity)."
lin_header_words(id; pid=lin_pid(id)) = UInt32[0x100 | 0x55, pid & 0xff]
"TX words for a frame the commander publishes: header, data, checksum."
lin_frame_words(id, data; enhanced=true, pid=lin_pid(id)) =
    vcat(lin_header_words(id; pid=pid), UInt32.(data), UInt32(lin_checksum(data; id=id, enhanced=enhanced)))
"TX words for a responder: the response (data, checksum) sent when the receiver sees our PID (bit 9 on the first)."
function lin_response_words(id, data; enhanced=true, checksum=lin_checksum(data; id=id, enhanced=enhanced))
    b = vcat(UInt32.(data), UInt32(checksum))
    b[1] |= 0x200
    return b
end
"Split RX words at the breaks: one vector of words (bytes, or 0x200|byte framing errors) per frame."
function lin_frames(words)
    fr = Vector{Vector{Int}}()
    for w in words
        if w == 0x100
            push!(fr, Int[])
        elseif !isempty(fr)
            push!(fr[end], Int(w))
        end
    end
    return fr
end
"""Check a frame's words [sync, PID, data (n bytes), checksum]: (id, sync_ok, parity_ok, data, checksum_ok)."""
function lin_check(f, n; enhanced=true)
    length(f) >= n + 3 || return (id=-1, sync_ok=false, parity_ok=false, data=UInt8[], checksum_ok=false)
    any(w -> w > 0xff, f[1:n+3]) && return (id=-1, sync_ok=false, parity_ok=false, data=UInt8[], checksum_ok=false)
    id = f[2] & 0x3f
    data = UInt8.(f[3:2+n])
    return (id=id, sync_ok=f[1] == 0x55, parity_ok=lin_pid(id) == f[2], data=data,
            checksum_ok=lin_checksum(data; id=id, enhanced=enhanced) == f[3+n])
end

# -------------------------------------------------------------------------------------------------------- DMX
"TX words for one DMX512 packet: n (start code + slots), then the bytes two per word, low byte first."
function dmx_tx_words(start_code, slots)
    b = vcat(UInt8(start_code), UInt8.(slots))
    1 <= length(b) <= 513 || error("DMX: at most 512 slots")
    w = UInt32[length(b)]
    for k in 1:2:length(b)
        push!(w, UInt32(b[k]) | (k < length(b) ? UInt32(b[k+1]) << 8 : 0))
    end
    return w
end
"Split dmx_rx words into packets: (start_code, slots, framing_errors) per break."
function dmx_packets(words)
    out = Any[]; cur = nothing
    for w in words
        if w == 0x100
            cur === nothing || push!(out, cur)
            cur = (start_code=-1, slots=UInt8[], framing_errors=Ref(0))
        elseif cur !== nothing
            w > 0xff && (cur.framing_errors[] += 1)
            if cur.start_code < 0 && isempty(cur.slots)
                cur = (start_code=Int(w & 0xff), slots=cur.slots, framing_errors=cur.framing_errors)
            else
                push!(cur.slots, UInt8(w & 0xff))
            end
        end
    end
    cur === nothing || push!(out, cur)
    return [(start_code=p.start_code, slots=p.slots, framing_errors=p.framing_errors[]) for p in out]
end

# -------------------------------------------------------------------------------------------------------- MIDI
"""Number of data bytes after a status byte (MIDI 1.0): channel messages 2 (Cn, Dn: 1); F1, F3: 1; F2: 2; others 0."""
midi_len(s) = s < 0xF0 ? ((s & 0xE0) == 0xC0 ? 1 : 2) : s in (0xF1, 0xF3) ? 1 : s == 0xF2 ? 2 : 0

"""MIDI byte-stream parser (MIDI 1.0 detailed specification): running status for channel messages, system common
messages cancel running status, real-time bytes (F8-FF) are delivered at once wherever they occur (also inside a
message or a SysEx) and change nothing else, SysEx F0 .. F7 (or ended by any other status byte) is delivered as
(0xF0, payload). Data bytes without a status are counted in `stray`."""
mutable struct MidiParser
    running::Int                 # running status (0: none)
    status::Int                  # status of the message being collected (0: none)
    data::Vector{UInt8}
    sysex::Bool
    stray::Int
end
MidiParser() = MidiParser(0, 0, UInt8[], false, 0)

"Feed one byte; returns the completed messages as (status, data) tuples."
function midi_feed!(p::MidiParser, b::Integer)
    b = Int(b); out = Tuple{UInt8,Vector{UInt8}}[]
    if b >= 0xF8                                            # real time: anywhere, no effect on the rest
        push!(out, (UInt8(b), UInt8[]))
        return out
    end
    if b >= 0x80
        if p.sysex                                          # any status ends a SysEx
            push!(out, (0xF0, copy(p.data))); p.sysex = false; empty!(p.data)
            b == 0xF7 && return out
        end
        empty!(p.data)
        if b == 0xF0
            p.sysex = true; p.running = 0; p.status = 0
        elseif b >= 0xF0                                    # system common: cancels running status
            p.running = 0
            if b == 0xF7
                p.status = 0                                # EOX without a SysEx: ignored
            elseif midi_len(b) == 0
                push!(out, (UInt8(b), UInt8[])); p.status = 0
            else
                p.status = b
            end
        else
            p.running = b; p.status = b
        end
        return out
    end
    if p.sysex
        push!(p.data, UInt8(b)); return out
    end
    if p.status == 0
        p.running == 0 && (p.stray += 1; return out)
        p.status = p.running                                # running status
    end
    push!(p.data, UInt8(b))
    if length(p.data) == midi_len(p.status)
        push!(out, (UInt8(p.status), copy(p.data))); empty!(p.data)
        p.status = 0                                        # the next data byte reuses `running` (if any)
    end
    return out
end
"Parse a whole byte stream (or midi_rx FIFO words) into messages."
function midi_messages(bytes)
    p = MidiParser(); out = Tuple{UInt8,Vector{UInt8}}[]
    for b in bytes
        append!(out, midi_feed!(p, b & 0xff))
    end
    return out
end
"""Encode messages (status, data) to bytes; with running_status the status of a channel message equal to the previous
one is left out (system common / SysEx cancel it; real-time messages do not)."""
function midi_bytes(msgs; running_status=true)
    out = UInt8[]; run = 0
    for (s, d) in msgs
        s = Int(s)
        if s == 0xF0
            append!(out, vcat(0xF0, UInt8.(d), 0xF7)); run = 0
        elseif s >= 0xF8
            push!(out, UInt8(s))
        else
            (running_status && s < 0xF0 && s == run) || push!(out, UInt8(s))
            run = s < 0xF0 ? s : 0
            append!(out, UInt8.(d))
        end
    end
    return out
end

# ------------------------------------------------------------------------------------------------------ 1-Wire
"Command words for the onewire generator."
ow_reset(; overdrive=false) = UInt32(0x8000 | (overdrive ? 0x1000 : 0))
ow_bits(bits, n; read=true, overdrive=false) =
    UInt32((bits & ((1 << n) - 1)) | ((n - 1) << 8) | (read ? 0x800 : 0) | (overdrive ? 0x1000 : 0))
ow_write(byte; overdrive=false) = ow_bits(byte, 8; read=false, overdrive=overdrive)
ow_read(; overdrive=false) = ow_bits(0xff, 8; read=true, overdrive=overdrive)
"The n sampled bits of a read result (first slot in bit 0)."
ow_rx_bits(w, n) = Int((w >> (16 - n)) & ((1 << n) - 1))
"""Dallas / Maxim CRC-8: polynomial x^8 + x^5 + x^4 + 1 (0x31), reflected (0x8C), init 0. The CRC of a ROM code or
scratchpad including its CRC byte is 0."""
function ow_crc8(bytes)
    c = 0
    for b0 in bytes
        b = Int(b0)
        for _ in 1:8
            mix = (c ⊻ b) & 1
            c >>= 1; b >>= 1
            mix == 1 && (c ⊻= 0x8C)
        end
    end
    return c
end
"""SEARCH ROM (0xF0) over single time slots (Maxim AN187). `touch(cmds)` sends command words and returns the RX words
of those with the read flag (in order). Returns the 8-byte ROM codes found (LSB first: family code first)."""
function ow_search(touch; overdrive=false)
    roms = Vector{Vector{UInt8}}()
    rom = zeros(Int, 64); last = 0
    while true
        touch([ow_reset(; overdrive)])[1] == 1 || return roms
        touch([ow_write(0xF0; overdrive)])
        lastzero = 0
        for b in 1:64
            r = ow_rx_bits(touch([ow_bits(0b11, 2; read=true, overdrive)])[1], 2)
            id, cmp = r & 1, r >> 1
            id == 1 && cmp == 1 && return roms                  # nobody answered
            dir = id != cmp ? id : b < last ? rom[b] : b == last ? 1 : 0
            id == cmp && dir == 0 && (lastzero = b)
            rom[b] = dir
            touch([ow_bits(dir, 1; read=false, overdrive)])
        end
        push!(roms, [UInt8(foldr((x, a) -> 2a + x, rom[8k+1:8k+8]; init=0)) for k in 0:7])
        last = lastzero
        last == 0 && return roms
    end
end
