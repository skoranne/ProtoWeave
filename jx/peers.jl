# Independent protocol models ("peers") that sit on the pins of the simulated chip. They implement the protocols
# from their specifications, not from the ProtoWeave programs, and record what they see.

function pin_level(sim, p::Integer)
    p < 8 && return (sim.line >> p) & 1 == 1
    p < 16 && return (uo(sim) >> (p - 8)) & 1 == 1
    p < 24 && return (((sim.ui & 0xe0) | (sim.peer_ui & 0x1f)) >> (p - 16)) & 1 == 1
    return (sim.s.pout >> p) & 1 == 1
end
function drive_ui!(sim, p::Integer, v::Bool)            # p = 16..20
    b = UInt8(1) << (p - 16)
    sim.peer_ui = v ? sim.peer_ui | b : sim.peer_ui & ~b
end
function drive_uio!(sim, p::Integer, v::Union{Bool,Nothing}; od=false)   # nothing = release
    b = UInt8(1) << p
    sim.peer_drv &= ~b; sim.peer_hi &= ~b
    v === nothing && return
    if !v
        sim.peer_drv |= b
    elseif !od
        sim.peer_hi |= b
    end
end
drive!(sim, p, v) = p < 8 ? drive_uio!(sim, p, v) : drive_ui!(sim, p, v)

# ----------------------------------------------------------------------------------------- UART receiver (8N1/8E1)
mutable struct UartRx
    pin::Int
    period::Float64          # clock cycles per bit
    parity::Symbol           # :none, :even, :odd
    bytes::Vector{UInt8}
    errors::Vector{String}
    state::Int               # 0 idle, 1 receiving
    t0::Float64
    prev::Bool
    bits::Vector{Bool}
end
UartRx(pin, period; parity=:none) = UartRx(pin, period, parity, UInt8[], String[], 0, 0.0, true, Bool[])
function (u::UartRx)(sim)
    l = pin_level(sim, u.pin)
    if u.state == 0
        if u.prev && !l
            u.state = 1; u.t0 = sim.cyc
        end
    else
        nb = u.parity == :none ? 10 : 11
        # sample each bit at its centre
        t = sim.cyc - u.t0
        k = floor(Int, t / u.period)
        if abs(t - (k + 0.5) * u.period) < 0.5
            push!(u.bits, l)
            bits = u.bits
            if length(bits) == nb
                bits[1] && push!(u.errors, "start bit not low at cycle $(sim.cyc)")
                bits[end] || push!(u.errors, "framing error (stop bit low) at cycle $(sim.cyc)")
                v = 0x00
                for j in 0:7
                    v |= UInt8(bits[2+j]) << j
                end
                if u.parity != :none
                    p = isodd(count_ones(v)) ⊻ bits[10]
                    ok = u.parity == :even ? !p : p
                    ok || push!(u.errors, "parity error on $(string(v, base=16))")
                end
                push!(u.bytes, v)
                empty!(bits)
                u.state = 0
            end
        end
    end
    u.prev = l
end

# ----------------------------------------------------------------------------------------- UART transmitter
mutable struct UartTx
    pin::Int
    period::Float64
    queue::Vector{UInt8}
    t0::Float64
    cur::Int                 # -1 idle
    gap::Int
end
UartTx(pin, period, data; gap=0) = UartTx(pin, period, collect(UInt8, data), 0.0, -1, gap)
function (u::UartTx)(sim)
    if u.cur < 0
        drive!(sim, u.pin, true)
        if !isempty(u.queue)
            u.cur = popfirst!(u.queue); u.t0 = sim.cyc
        end
        return
    end
    k = floor(Int, (sim.cyc - u.t0) / u.period)
    if k == 0
        drive!(sim, u.pin, false)
    elseif k <= 8
        drive!(sim, u.pin, (u.cur >> (k - 1)) & 1 == 1)
    elseif k < 10 + u.gap
        drive!(sim, u.pin, true)
    else
        u.cur = -1
    end
end

# ----------------------------------------------------------------------------------------- SPI target (all modes)
mutable struct SpiTarget
    sck::Int; mosi::Int; miso::Int; cs::Int
    cpol::Bool; cpha::Bool
    reply::Vector{UInt8}     # bytes shifted out on MISO
    got::Vector{UInt8}
    bit::Int; cur::UInt8; out::UInt8; oi::Int
    prev_sck::Bool; prev_cs::Bool
    frames::Int
end
SpiTarget(sck, mosi, miso, cs; mode=0, reply=UInt8[]) =
    SpiTarget(sck, mosi, miso, cs, mode >= 2, isodd(mode), collect(UInt8, reply), UInt8[], 0, 0x00, 0x00, 1,
              mode >= 2, true, 0)
function (t::SpiTarget)(sim)
    sck = pin_level(sim, t.sck); cs = pin_level(sim, t.cs)
    if cs
        t.prev_cs && (t.prev_sck = sck; return)
        t.frames += 1
        t.prev_cs = true; t.prev_sck = sck
        drive!(sim, t.miso, false)
        return
    end
    if t.prev_cs                                    # CS fell: load first byte
        t.bit = 0; t.out = t.oi <= length(t.reply) ? t.reply[t.oi] : 0xff
        t.prev_cs = false
        t.cpha || drive!(sim, t.miso, (t.out >> 7) & 1 == 1)
    end
    lead = sck != t.prev_sck && sck != t.cpol       # leading edge (idle -> active)
    trail = sck != t.prev_sck && sck == t.cpol
    sample = t.cpha ? trail : lead
    shift = t.cpha ? lead : trail
    if shift                                        # CPHA=0: trailing edge, CPHA=1: leading edge
        drive!(sim, t.miso, (t.out >> (7 - t.bit)) & 1 == 1)
    end
    if sample
        t.cur = (t.cur << 1) | UInt8(pin_level(sim, t.mosi))
        t.bit += 1
        if t.bit == 8
            push!(t.got, t.cur); t.bit = 0; t.oi += 1
            t.out = t.oi <= length(t.reply) ? t.reply[t.oi] : 0xff
            # CPHA=0: next byte's MSB goes out on the trailing edge that follows
        end
    end
    t.prev_sck = sck
end

# ----------------------------------------------------------------------------------------- I2C target (EEPROM-like)
# 7-bit address, register pointer write then data write / repeated-start read. Open-drain on SCL / SDA (uio pins).
mutable struct I2cTarget
    scl::Int; sda::Int
    addr::UInt8
    mem::Vector{UInt8}
    ptr::Int
    state::Symbol            # :idle :addr :ack :wdata :rdata :rack
    bit::Int; cur::UInt8
    rw::Bool
    first::Bool
    prev_scl::Bool; prev_sda::Bool
    log::Vector{String}
    stretch::Int             # cycles to hold SCL low after each ACK (clock stretching test)
    hold::Int
    drive_sda::Union{Bool,Nothing}
end
I2cTarget(scl, sda, addr; stretch=0) = I2cTarget(scl, sda, UInt8(addr), zeros(UInt8, 256), 0, :idle, 0, 0x00,
                                                  false, true, true, true, String[], stretch, 0, nothing)
function (t::I2cTarget)(sim)
    if t.hold > 0
        t.hold -= 1
        drive_uio!(sim, t.scl, t.hold > 0 ? false : nothing; od=true)
    end
    scl = pin_level(sim, t.scl); sda = pin_level(sim, t.sda)
    if scl && t.prev_scl && t.prev_sda && !sda                       # START / repeated START
        t.state = :addr; t.bit = 0; t.cur = 0x00; push!(t.log, "S")
        t.drive_sda = nothing
    elseif scl && t.prev_scl && !t.prev_sda && sda                   # STOP
        t.state = :idle; push!(t.log, "P"); t.drive_sda = nothing
    elseif scl && !t.prev_scl                                        # rising SCL: sample
        if t.state in (:addr, :wdata)
            t.cur = (t.cur << 1) | UInt8(sda); t.bit += 1
        elseif t.state == :rack
            t.rw = !sda                                             # ACK (low) -> continue reading
        end
    elseif !scl && t.prev_scl                                        # falling SCL: drive
        if t.state == :addr && t.bit == 8
            if (t.cur >> 1) == t.addr
                t.rw = (t.cur & 1) == 1
                t.drive_sda = false; t.state = :ack_addr
                push!(t.log, "A$(string(t.cur, base=16))")
                t.stretch > 0 && (t.hold = t.stretch; drive_uio!(sim, t.scl, false; od=true))
            else
                t.state = :idle; push!(t.log, "NA$(string(t.cur, base=16))")
            end
        elseif t.state == :ack_addr
            t.bit = 0; t.cur = 0x00
            if t.rw
                t.state = :rdata; t.cur = t.mem[t.ptr+1]
                t.drive_sda = (t.cur >> 7) & 1 == 1 ? nothing : false; t.bit = 1
            else
                t.state = :wdata; t.drive_sda = nothing; t.first = true
            end
        elseif t.state == :wdata && t.bit == 8
            if t.first
                t.ptr = Int(t.cur); t.first = false; push!(t.log, "R$(string(t.cur, base=16))")
            else
                t.mem[t.ptr+1] = t.cur; push!(t.log, "W$(string(t.cur, base=16))"); t.ptr = (t.ptr + 1) & 0xff
            end
            t.drive_sda = false; t.state = :ack_w
        elseif t.state == :ack_w
            t.state = :wdata; t.bit = 0; t.cur = 0x00; t.drive_sda = nothing
        elseif t.state == :rdata
            if t.bit == 8
                t.drive_sda = nothing; t.state = :rack
                push!(t.log, "D$(string(t.mem[t.ptr+1], base=16))"); t.ptr = (t.ptr + 1) & 0xff
            else
                t.drive_sda = (t.cur >> (7 - t.bit)) & 1 == 1 ? nothing : false; t.bit += 1
            end
        elseif t.state == :rack
            if t.rw
                t.state = :rdata; t.cur = t.mem[t.ptr+1]
                t.drive_sda = (t.cur >> 7) & 1 == 1 ? nothing : false; t.bit = 1
            else
                t.state = :idle; t.drive_sda = nothing
            end
        end
    end
    drive_uio!(sim, t.sda, t.drive_sda; od=true)
    t.prev_scl = scl; t.prev_sda = sda
end
