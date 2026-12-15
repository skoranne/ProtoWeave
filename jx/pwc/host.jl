# Host side of the compiled protocols: apply an image, and the FIFO codecs that need host work (CAN framing,
# UART parity check).

"""apply_image(write, img): `write(addr, words)` for each register write of the image (e.g. hwrite! on a PWSim, or
the SPI host port)."""
function apply_image(write, img::ChipImage)
    for (a, ws) in img.writes
        write(a, ws)
    end
end
"Which SM runs `role` of channel `name`."
sm_of(img::ChipImage, name, role) = only(p["sm"] for p in img.programs if p["channel"] == name && p["role"] == role)

# ------------------------------------------------------------------------------------------------------- UART
"""uart_check(word, data_bits, parity; bit_order=:lsb) -> (data, parity_ok) for a uart_rx FIFO word."""
function uart_check(w::Integer, n::Integer, parity; bit_order=:lsb)
    par = Symbol(lowercase(string(parity)))
    par == :none && return (Int(w & ((1 << n) - 1)), true)
    d, p = bit_order == :lsb ? (w & ((1 << n) - 1), (w >> n) & 1) : ((w >> 1) & ((1 << n) - 1), w & 1)
    want = par == :even ? count_ones(d) & 1 : par == :odd ? 1 - count_ones(d) & 1 : par == :mark ? 1 : 0
    return (Int(d), p == want)
end

# -------------------------------------------------------------------------------------------------------- CAN
"""CRC-15/CAN over a bit vector."""
function can_crc15(bits)
    crc = 0
    for b in bits
        nxt = b ⊻ ((crc >> 14) & 1)
        crc = (crc << 1) & 0x7fff
        nxt == 1 && (crc ⊻= 0x4599)
    end
    return crc
end
tobits(v, n) = [(v >> (n - 1 - k)) & 1 for k in 0:n-1]

"""Unstuffed bits of a CAN 2.0A frame from SOF to the end of the CRC; `arb` = bits up to and including RTR."""
function can_frame(id::Integer, data::AbstractVector; rtr=false)
    0 <= id < 2048 || error("standard 11-bit identifier")
    length(data) <= 8 || error("at most 8 data bytes")
    b = vcat([0], tobits(id, 11), [rtr ? 1 : 0, 0, 0], tobits(length(data), 4))
    rtr || for x in data; append!(b, tobits(x, 8)); end
    return vcat(b, tobits(can_crc15(b), 15)), 13
end

"""Bit stuffing: after five equal bits insert the complement. Returns (stuffed, stuffed index of unstuffed bit k)."""
function can_stuff(bits)
    out = Int[]; pos = Int[]; run = 0; last = -1
    for b in bits
        push!(out, b); push!(pos, length(out))
        run = b == last ? run + 1 : 1; last = b
        if run == 5
            push!(out, 1 - b); last = 1 - b; run = 1
        end
    end
    return out, pos
end

"""TX FIFO words for can_tx: [N-1, N-A, stuffed bits MSB first in 16-bit words]."""
function can_tx_words(id, data; rtr=false)
    f, arb = can_frame(id, data; rtr=rtr)
    s, pos = can_stuff(f)
    n = length(s); a = pos[arb]
    w = UInt32[n - 1, n - a]
    for k in 1:16:n
        v = 0
        for j in 0:15
            v = (v << 1) | (k + j <= n ? s[k+j] : 1)
        end
        push!(w, UInt32(v))
    end
    return w
end

"""Fields of an unstuffed CAN 2.0A frame (SOF .. CRC): (id, rtr, data, crc_ok)."""
function can_fields(bits)
    val(r) = foldl((a, x) -> 2a + x, bits[r]; init=0)
    id = val(2:12); rtr = bits[13] == 1; dlc = min(val(16:19), 8)
    data = rtr ? UInt8[] : UInt8[val(20+8i:27+8i) for i in 0:dlc-1]
    n = 19 + 8length(data) + 15
    return (id=id, rtr=rtr, data=data, crc_ok=can_crc15(bits[1:n-15]) == val(n-14:n))
end

"""Unstuff and parse raw CAN bits (from SOF). Returns (id, rtr, data, crc_ok) or nothing on a stuff error / short frame."""
function can_parse(raw)
    bits = Int[]; run = 0; last = -1; k = 1
    need = 19
    while k <= length(raw) && length(bits) < need
        b = raw[k]; k += 1
        if run == 5
            b == last && return nothing             # stuff error
            run = 1; last = b; continue
        end
        push!(bits, b); run = b == last ? run + 1 : 1; last = b
        if length(bits) == 19
            dlc = min(foldl((a, x) -> 2a + x, bits[16:19]), 8)
            need = 19 + (bits[13] == 1 ? 0 : 8dlc) + 15
        end
    end
    length(bits) < need && return nothing
    return can_fields(bits)
end

"""Split can_rx FIFO words into frames: each is the raw bits up to its end word (0x8000)."""
function can_rx_frames(words)
    frames = Vector{Vector{Int}}(); cur = Int[]
    for w in words
        if w & 0x8000 != 0
            push!(frames, cur); cur = Int[]
        else
            append!(cur, tobits(w & 0x7fff, 15))
        end
    end
    return frames
end
can_rx_decode(words) = [can_parse(f) for f in can_rx_frames(words)]
