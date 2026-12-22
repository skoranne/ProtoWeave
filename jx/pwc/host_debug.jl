# Host side of the debug and human-interface families (protocols_debug.jl): FIFO word formats and the protocol
# layers the host runs on top of them (TAP navigation, ADIv5 register access, PS/2 scan codes).
# tools/pwdebug.py is the same in Python.
#
# The sessions (JtagHost, SwdHost) talk to the chip through one function, `io(tx_words, nrx) -> rx_words`: push the
# TX FIFO words in order and return the next `nrx` RX FIFO words.

export jtag_tms_words, jtag_shift_words, jtag_pins_words, jtag_rx_bits, JtagHost, jtag_reset!, jtag_pins!,
       jtag_scan!, jtag_ir!, jtag_dr!, jtag_chain!, SvfPlayer, svf_run!, tap_path,
       swd_request, swd_read_words, swd_write_words, swd_raw_words, swd_line_reset_words, swd_select_words,
       swd_dormant_wake_words, swd_to_dormant_words, swd_targetsel_words, SwdHost, swd_xfer!, swd_connect!, swd_read!,
       swd_write!, swd_ap_read!, swd_ap_write!, swd_dp_read!, swd_dp_write!, swd_powerup!, swd_mem_read!,
       swd_mem_write!, SWD_OK, SWD_WAIT, SWD_FAULT, SWD_NONE, itm_decode, itm_text,
       ps2_rx, ps2_key_bytes, ps2_type_bytes, ps2_keys, Ps2KeyDecoder, ps2_key_feed!, ps2_mouse_packet,
       ps2_mouse_decode, Ps2Keyboard, ps2_kbd_command!, ps2_kbd_key!, ps2_kbd_tick!, Ps2Mouse, ps2_mouse_command!,
       ps2_mouse_move!, Ps2HostDriver, ps2_command!, ps2_read!, ps2_kbd_init!, ps2_mouse_init!

bits_word(bits) = UInt32(foldr((b, a) -> 2a + b, bits; init=0))
int_bits(v, n) = Int[(v >> k) & 1 for k in 0:n-1]
bits_int(bits) = foldr((b, a) -> 2a + b, bits; init=0)

# ------------------------------------------------------------------------------------------------------ JTAG
jtag_hdr(n; kind=0, level=0, capture=false) =
    UInt32((n - 1) | (kind << 4) | ((level & 1) << 6) | (capture ? 0x80 : 0))

"TX words that clock the TMS `bits` (a vector of 0 / 1) with TDI at `tdi`: TAP navigation."
function jtag_tms_words(bits; tdi=0)
    w = UInt32[]
    for i in 1:16:length(bits)
        c = bits[i:min(i + 15, end)]
        push!(w, jtag_hdr(length(c); kind=1, level=tdi), bits_word(c))
    end
    return w
end
"TX words that set the reset pins: `trst` / `srst` true = asserted (the pins are active low)."
jtag_pins_words(; trst=false, srst=false) = UInt32[jtag_hdr(1; kind=2), (trst ? 0 : 1) | (srst ? 0 : 2)]

"""TX words that shift the TDI `bits` through the selected register. `exit`: TMS is 1 on the last bit (leaves the
Shift state, as every complete scan does). Returns (words, lens): `lens` are the bit counts of the RX words that
come back when `capture` is set."""
function jtag_shift_words(bits; exit=true, capture=true)
    w = UInt32[]; lens = Int[]
    body = exit ? bits[1:end-1] : bits
    for i in 1:16:length(body)
        c = body[i:min(i + 15, end)]
        push!(w, jtag_hdr(length(c); capture=capture), bits_word(c)); push!(lens, length(c))
    end
    if exit
        push!(w, jtag_hdr(1; level=1, capture=capture), UInt32(bits[end])); push!(lens, 1)
    end
    return w, (capture ? lens : Int[])
end

"The n TDO bits of one RX word, first bit first."
jtag_rx_bits(w, n) = Int[(w >> (16 - n + i)) & 1 for i in 0:n-1]

"A JTAG session over `io(tx_words, nrx) -> rx_words`. The TAPs are left in Run-Test/Idle between calls."
mutable struct JtagHost
    io::Any
end
"Test-Logic-Reset (five TCKs with TMS high), then Run-Test/Idle."
jtag_reset!(h::JtagHost) = (h.io(jtag_tms_words([1, 1, 1, 1, 1, 0]), 0); h)
"Drive the reset pins (true = asserted). The host times the pulse between two calls."
jtag_pins!(h::JtagHost; trst=false, srst=false) = (h.io(jtag_pins_words(; trst, srst), 0); h)

"""One scan from Run-Test/Idle and back: Select, Capture, Shift `bits` (TDI, first bit first), Exit1, Update.
`ir`: the instruction register, else the data register. Returns the TDO bits."""
function jtag_scan!(h::JtagHost, ir::Bool, bits)
    sw, lens = jtag_shift_words(bits)
    rx = h.io(vcat(jtag_tms_words(ir ? [1, 1, 0, 0] : [1, 0, 0]), sw, jtag_tms_words([1, 0])), length(lens))
    return reduce(vcat, [jtag_rx_bits(w, n) for (w, n) in zip(rx, lens)]; init=Int[])
end
"Load `n` instruction bits (LSB first on the wire); returns what the instruction registers captured."
jtag_ir!(h::JtagHost, value::Integer, n::Integer) = bits_int(jtag_scan!(h, true, int_bits(value, n)))
"Shift `n` data bits; returns the bits shifted out."
jtag_dr!(h::JtagHost, value::Integer, n::Integer) = bits_int(jtag_scan!(h, false, int_bits(value, n)))

"""Find the devices on the chain (IEEE 1149.1, 12.1.1): after Test-Logic-Reset each TAP selects IDCODE (a 32-bit
register whose bit 0 is 1) or, without one, BYPASS (a single 0). Shifting ones in, the data registers come out
nearest-TDO first; 32 ones end the list. Returns a vector of IDCODEs, `nothing` for a TAP without one."""
function jtag_chain!(h::JtagHost; max_devices=8)
    jtag_reset!(h)
    bits = jtag_scan!(h, false, ones(Int, 32 * max_devices + max_devices))
    ids = Any[]; i = 1
    while i <= length(bits)
        if bits[i] == 0
            push!(ids, nothing); i += 1
        else
            i + 31 <= length(bits) || break
            v = UInt32(bits_int(bits[i:i+31])); i += 32
            v == 0xffffffff && break
            push!(ids, v)
        end
    end
    jtag_reset!(h)
    return ids
end

# ------------------------------------------------------------------------------------------------- SVF player
# The TAP controller graph (IEEE 1149.1 figure 6-1): state => (next with TMS 0, next with TMS 1).
const TAP_GRAPH = Dict(
    :RESET => (:IDLE, :RESET), :IDLE => (:IDLE, :DRSELECT),
    :DRSELECT => (:DRCAPTURE, :IRSELECT), :DRCAPTURE => (:DRSHIFT, :DREXIT1), :DRSHIFT => (:DRSHIFT, :DREXIT1),
    :DREXIT1 => (:DRPAUSE, :DRUPDATE), :DRPAUSE => (:DRPAUSE, :DREXIT2), :DREXIT2 => (:DRSHIFT, :DRUPDATE),
    :DRUPDATE => (:IDLE, :DRSELECT),
    :IRSELECT => (:IRCAPTURE, :RESET), :IRCAPTURE => (:IRSHIFT, :IREXIT1), :IRSHIFT => (:IRSHIFT, :IREXIT1),
    :IREXIT1 => (:IRPAUSE, :IRUPDATE), :IRPAUSE => (:IRPAUSE, :IREXIT2), :IREXIT2 => (:IRSHIFT, :IRUPDATE),
    :IRUPDATE => (:IDLE, :DRSELECT))
"The shortest TMS sequence from TAP state `a` to `b` (breadth-first over the 16 states)."
function tap_path(a::Symbol, b::Symbol)
    a == b && return Int[]
    seen = Dict{Symbol,Vector{Int}}(a => Int[]); q = [a]
    while !isempty(q)
        s = popfirst!(q)
        for tms in 0:1
            n = TAP_GRAPH[s][tms+1]
            haskey(seen, n) && continue
            seen[n] = vcat(seen[s], tms)
            n == b && return seen[n]
            push!(q, n)
        end
    end
    error("no TAP path $a -> $b")
end

"""Plays Serial Vector Format files (the ASCII test / programming format of boundary-scan tools) through a
JtagHost. Supported: ENDIR, ENDDR, STATE, TRST, HIR, HDR, TIR, TDR, SIR, SDR (TDI, TDO, MASK; SMASK is read and
ignored), RUNTEST (TCK counts, and SEC through `sleep`), FREQUENCY (recorded). `errors` lists the scans whose
TDO did not match."""
mutable struct SvfPlayer
    h::JtagHost
    state::Symbol
    endir::Symbol; enddr::Symbol
    hir::Vector{Int}; tir::Vector{Int}; hdr::Vector{Int}; tdr::Vector{Int}
    last::Dict{Tuple{String,String},Tuple{Int,Vector{Int}}}     # (command, field) => (length, bits): sticky fields
    errors::Vector{String}
    scans::Int; tck::Int
    frequency::Float64
    sleep::Any
    runstate::Symbol; runend::Symbol
end
SvfPlayer(h::JtagHost; sleep=_ -> nothing) =
    SvfPlayer(h, :RESET, :IDLE, :IDLE, Int[], Int[], Int[], Int[], Dict{Tuple{String,String},Tuple{Int,Vector{Int}}}(),
              String[], 0, 0, 0.0, sleep, :IDLE, :IDLE)

svf_hex_bits(hex::AbstractString, n::Integer) = int_bits(parse(BigInt, replace(hex, r"\s" => ""); base=16), n)
function svf_goto!(p::SvfPlayer, to::Symbol)
    path = tap_path(p.state, to)
    isempty(path) || p.h.io(jtag_tms_words(path), 0)
    p.tck += length(path); p.state = to
end
"One SIR / SDR: Shift state, header + data + trailer with the exit on the last bit, then the end state."
function svf_scan!(p::SvfPlayer, ir::Bool, tdi::Vector{Int}, tdo, mask, what)
    head, tail = ir ? (p.hir, p.tir) : (p.hdr, p.tdr)
    bits = vcat(head, tdi, tail)
    svf_goto!(p, ir ? :IRSHIFT : :DRSHIFT)
    sw, lens = jtag_shift_words(bits)
    rx = p.h.io(sw, length(lens))
    got = reduce(vcat, [jtag_rx_bits(w, n) for (w, n) in zip(rx, lens)]; init=Int[])[length(head)+1:length(head)+length(tdi)]
    p.state = ir ? :IREXIT1 : :DREXIT1; p.tck += length(bits); p.scans += 1
    svf_goto!(p, ir ? p.endir : p.enddr)
    if tdo !== nothing
        m = mask === nothing ? ones(Int, length(tdi)) : mask
        bad = findall(i -> m[i] == 1 && got[i] != tdo[i], eachindex(tdi))
        isempty(bad) || push!(p.errors, "$what: TDO 0x$(string(bits_int(big.(got)), base=16)) != expected " *
                                        "0x$(string(bits_int(big.(tdo)), base=16)) ($(length(bad)) bit(s))")
    end
    return got
end
function svf_statement!(p::SvfPlayer, st::AbstractString)
    tok = split(replace(st, "(" => " ( ", ")" => " ) "))
    isempty(tok) && return
    cmd = uppercase(tok[1])
    stable(s) = (y = Symbol(uppercase(s)); y in (:RESET, :IDLE, :DRPAUSE, :IRPAUSE) || error("SVF: $s is not a stable state"); y)
    if cmd == "ENDIR"
        p.endir = stable(tok[2])
    elseif cmd == "ENDDR"
        p.enddr = stable(tok[2])
    elseif cmd == "STATE"
        for s in tok[2:end]
            y = Symbol(uppercase(s)); haskey(TAP_GRAPH, y) || error("SVF: unknown state $s")
            y == :RESET ? (p.h.io(jtag_tms_words([1, 1, 1, 1, 1]), 0); p.tck += 5; p.state = :RESET) : svf_goto!(p, y)
        end
    elseif cmd == "TRST"
        m = uppercase(tok[2])
        m in ("ON", "OFF") ? jtag_pins!(p.h; trst=m == "ON") : nothing        # Z / ABSENT: nothing to drive
        m == "ON" && (p.state = :RESET)
    elseif cmd == "FREQUENCY"
        length(tok) >= 2 && (p.frequency = parse(Float64, tok[2]))
    elseif cmd == "RUNTEST"
        a = tok[2:end]
        !isempty(a) && isnothing(tryparse(Float64, a[1])) && (p.runstate = stable(a[1]); p.runend = p.runstate; a = a[2:end])
        i = findfirst(x -> uppercase(x) == "ENDSTATE", a)
        i === nothing || (p.runend = stable(a[i+1]); a = a[1:i-1])
        svf_goto!(p, p.runstate)
        k = 1
        while k + 1 <= length(a)
            v = parse(Float64, a[k]); u = uppercase(a[k+1])
            if u == "TCK"
                n = round(Int, v); p.runstate == :RESET && error("SVF: RUNTEST in RESET is not supported")
                n > 0 && p.h.io(jtag_tms_words(zeros(Int, n)), 0)       # the stable non-reset states hold with TMS 0
                p.tck += n
            elseif u == "SEC"
                p.sleep(v)
            end
            k += 2
        end
        svf_goto!(p, p.runend)
    elseif cmd in ("SIR", "SDR", "HIR", "HDR", "TIR", "TDR")
        n = parse(Int, tok[2]); f = Dict{String,Vector{Int}}()
        k = 3
        while k <= length(tok)
            name = uppercase(tok[k]); tok[k+1] == "(" || error("SVF: '(' expected after $name")
            j = findnext(==(")"), tok, k + 2)
            f[name] = svf_hex_bits(join(tok[k+2:j-1]), n); p.last[(cmd, name)] = (n, f[name]); k = j + 1
        end
        sticky(name) = haskey(f, name) ? f[name] :                       # TDI and MASK persist while the length does
                       (haskey(p.last, (cmd, name)) && p.last[(cmd, name)][1] == n) ? p.last[(cmd, name)][2] : nothing
        tdi = n == 0 ? Int[] : something(sticky("TDI"), zeros(Int, n))
        if cmd in ("SIR", "SDR")
            n > 0 && svf_scan!(p, cmd == "SIR", tdi, get(f, "TDO", nothing), haskey(f, "TDO") ? sticky("MASK") : nothing, st)
        else
            cmd == "HIR" ? (p.hir = tdi) : cmd == "TIR" ? (p.tir = tdi) : cmd == "HDR" ? (p.hdr = tdi) : (p.tdr = tdi)
        end
    else
        error("SVF: unsupported command $cmd")
    end
end
"Run SVF text; returns the number of TDO mismatches (details in `p.errors`)."
function svf_run!(p::SvfPlayer, text::AbstractString)
    body = join([replace(l, r"(!|//).*$" => "") for l in split(text, '\n')], " ")
    for st in split(body, ';')
        isempty(strip(st)) || svf_statement!(p, strip(st))
    end
    return length(p.errors)
end

# ------------------------------------------------------------------------------------------------------ SWD
const SWD_OK, SWD_WAIT, SWD_FAULT, SWD_NONE = 1, 2, 4, 7

"""The 8-bit SWD request (ADIv5 B4.2), bit 0 first on the wire: start (1), APnDP, RnW, A[2], A[3], parity (of the
four bits before it), stop (0), park (1). `addr` is the register address (0x0, 0x4, 0x8, 0xC)."""
function swd_request(ap::Bool, rnw::Bool, addr::Integer)
    a2, a3 = (addr >> 2) & 1, (addr >> 3) & 1
    par = (Int(ap) + Int(rnw) + a2 + a3) & 1
    return 0x01 | (Int(ap) << 1) | (Int(rnw) << 2) | (a2 << 3) | (a3 << 4) | (par << 5) | 0x80
end
const SWD_DATA_ANYWAY = 0x200                  # TX header bit: run the data phase whatever the ACK is
swd_read_words(ap::Bool, addr; anyway=false) = UInt32[1 | (swd_request(ap, true, addr) << 1) | (anyway ? SWD_DATA_ANYWAY : 0)]
swd_write_words(ap::Bool, addr, data; anyway=false) =
    UInt32[1 | (swd_request(ap, false, addr) << 1) | (anyway ? SWD_DATA_ANYWAY : 0), UInt32(data) & 0xffff, UInt32(data) >> 16]
"""SWD multi-drop (protocol version 2): a write of the target's id (TARGETID with the instance, bit 0 set) to
TARGETSEL, DP address 0xC. No target drives the ACK of this write, so the data phase runs regardless."""
swd_targetsel_words(id) = swd_write_words(false, 0xc, id; anyway=true)
"n bits (1-16) of `value`, LSB first, with SWDIO driven by the chip."
swd_raw_words(value, n) = UInt32[(n - 1) << 1, UInt32(value) & 0xffff]
"Line reset: 64 SWCLK cycles with SWDIO high (at least 50), then 8 idle cycles (SWDIO low)."
swd_line_reset_words() = vcat([swd_raw_words(0xffff, 16) for _ in 1:4]..., swd_raw_words(0, 8))
"JTAG-to-SWD select for an SWJ-DP: line reset, 0xE79E (LSB first), line reset."
swd_select_words() = vcat([swd_raw_words(0xffff, 16) for _ in 1:4]..., swd_raw_words(0xE79E, 16), swd_line_reset_words())
# ADIv5.2 B5.3: the 128-bit Selection Alert sequence, sent LSB first (as four 32-bit words, first word first)
const SWD_ALERT = UInt32[0x6209f392, 0x86852d95, 0xe3ddafe9, 0x19bc0ea2]
"""Wake a dormant SW-DP (ADIv5.2 B5.3.4): 8 cycles high, the Selection Alert sequence, 4 cycles low, the SWD
activation code 0x1A, then a line reset."""
swd_dormant_wake_words() =
    vcat(swd_raw_words(0xff, 8), [vcat(swd_raw_words(w & 0xffff, 16), swd_raw_words(w >> 16, 16)) for w in SWD_ALERT]...,
         swd_raw_words(0x0, 4), swd_raw_words(0x1a, 8), swd_line_reset_words())
"SWD to dormant state: line reset, then 0xE3BC (LSB first)."
swd_to_dormant_words() = vcat([swd_raw_words(0xffff, 16) for _ in 1:4]..., swd_raw_words(0xE3BC, 16))

"An SWD session over `io(tx_words, nrx) -> rx_words`. `retries`: how often a WAIT is tried again."
mutable struct SwdHost
    io::Any
    retries::Int
    waits::Int                  # WAIT acknowledges seen
    select::Union{Nothing,UInt32}
    anyway::Bool                # overrun-detection mode (CTRL/STAT.ORUNDETECT): every transfer has its data phase
end
SwdHost(io; retries=8) = SwdHost(io, retries, 0, nothing, false)

"""One transfer. Returns (ack, value, parity_error); value is 0 for a write or when the ACK is not OK."""
function swd_xfer!(h::SwdHost, ap::Bool, rnw::Bool, addr::Integer, data::Integer=0)
    ack = SWD_NONE; r = UInt32[0, 0, 0]
    for _ in 0:h.retries
        ack = Int(h.io(rnw ? swd_read_words(ap, addr; anyway=h.anyway) : swd_write_words(ap, addr, data; anyway=h.anyway), 1)[1])
        rnw && (h.anyway || ack == SWD_OK) && (r = h.io(UInt32[], 3))     # the data words a read returns
        ack == SWD_WAIT || break
        h.waits += 1
    end
    (rnw && ack == SWD_OK) || return (ack=ack, value=UInt32(0), parity_error=false)
    return (ack=ack, value=UInt32(r[1]) | (UInt32(r[2]) << 16), parity_error=r[3] != 0)
end
function swd_read!(h::SwdHost, ap::Bool, addr::Integer)
    r = swd_xfer!(h, ap, true, addr)
    r.ack == SWD_OK || error("SWD read $(ap ? "AP" : "DP") 0x$(string(addr, base=16)): ACK $(r.ack)")
    r.parity_error && error("SWD read $(ap ? "AP" : "DP") 0x$(string(addr, base=16)): parity error")
    return r.value
end
function swd_write!(h::SwdHost, ap::Bool, addr::Integer, data::Integer)
    r = swd_xfer!(h, ap, false, addr, data)
    r.ack == SWD_OK || error("SWD write $(ap ? "AP" : "DP") 0x$(string(addr, base=16)): ACK $(r.ack)")
    return h
end
"""Select SWD and read DPIDR. `swj`: send the JTAG-to-SWD sequence first (else a plain line reset); `dormant`: wake
a dormant DP with the Selection Alert sequence; `targetsel`: on a multi-drop bus, select that target (TARGETSEL)
after the line reset."""
function swd_connect!(h::SwdHost; swj=true, dormant=false, targetsel=nothing)
    h.io(dormant ? swd_dormant_wake_words() : swj ? swd_select_words() : swd_line_reset_words(), 0)
    h.select = nothing; h.anyway = false
    targetsel === nothing || h.io(swd_targetsel_words(targetsel), 1)      # the ACK word: nobody drives it
    return swd_read!(h, false, 0x0)
end
"Read a DP register in a DPBANKSEL bank: (0x4, 1) DLCR, (0x4, 2) TARGETID, (0x4, 3) DLPIDR."
function swd_dp_read!(h::SwdHost, addr::Integer, bank::Integer=0)
    swd_select!(h, bank & 0xf)
    return swd_read!(h, false, addr)
end
function swd_dp_write!(h::SwdHost, addr::Integer, v::Integer, bank::Integer=0)
    swd_select!(h, bank & 0xf)
    swd_write!(h, false, addr, v)
end
"Clear the sticky error flags (ABORT) and request debug and system power-up (CTRL/STAT). Returns CTRL/STAT."
function swd_powerup!(h::SwdHost)
    swd_write!(h, false, 0x0, 0x1e)
    swd_select!(h, 0)                                         # CTRL/STAT is DP register 0x4 in bank 0
    swd_write!(h, false, 0x4, 0x50000000)
    return swd_read!(h, false, 0x4)
end
function swd_select!(h::SwdHost, v::Integer)
    h.select == UInt32(v) || (swd_write!(h, false, 0x8, v); h.select = UInt32(v))
end
"Read an AP register (`reg` = bank << 4 | address): AP reads are posted, so the value is fetched from RDBUFF."
function swd_ap_read!(h::SwdHost, reg::Integer; apsel=0)
    swd_select!(h, (UInt32(apsel) << 24) | (reg & 0xf0))
    swd_read!(h, true, reg & 0xc)
    return swd_read!(h, false, 0xc)
end
function swd_ap_write!(h::SwdHost, reg::Integer, v::Integer; apsel=0)
    swd_select!(h, (UInt32(apsel) << 24) | (reg & 0xf0))
    swd_write!(h, true, reg & 0xc, v)
end
"Read `n` 32-bit words of target memory through the MEM-AP (CSW: 32-bit, auto-increment; TAR; DRW)."
function swd_mem_read!(h::SwdHost, addr::Integer, n::Integer=1)
    swd_ap_write!(h, 0x00, 0x23000012); swd_ap_write!(h, 0x04, addr)
    swd_read!(h, true, 0xc)                                   # posted: the first result arrives with the next read
    v = UInt32[swd_read!(h, true, 0xc) for _ in 2:n]
    push!(v, swd_read!(h, false, 0xc))                        # the last one from RDBUFF
    return v
end
function swd_mem_write!(h::SwdHost, addr::Integer, words)
    swd_ap_write!(h, 0x00, 0x23000012); swd_ap_write!(h, 0x04, addr)
    for w in words
        swd_write!(h, true, 0xc, w)
    end
    swd_read!(h, false, 0xc)                                  # flushes the last write; a FAULT would show here
    return h
end

# ------------------------------------------------------------------------------------------------- SWO / ITM
"""Decode ITM / DWT trace packets (ARMv7-M architecture manual, appendix D4) from the bytes of a `swo_rx` channel.
Returns (packets, rest): `rest` is an incomplete packet at the end, to be put in front of the next bytes.
Packets: (kind=:sw, port, value, size) instrumentation (ITM stimulus ports: printf), (kind=:hw, ...) DWT,
(kind=:sync,), (kind=:overflow,), (kind=:lts, tc, value) local timestamp, (kind=:gts, value), (kind=:ext, value),
(kind=:reserved, value)."""
function itm_decode(bytes)
    b = collect(Int, bytes); out = Any[]; i = 1; n = length(b)
    "continuation bytes after position i (bit 7 = more), at most `max`: (value, next index) or nothing if incomplete"
    function cont(i, max)
        v = 0; k = 0
        while true
            i + k <= n || return nothing
            x = b[i+k]; v |= (x & 0x7f) << (7k); k += 1
            (x & 0x80 == 0 || k == max) && return (v, i + k)
        end
    end
    while i <= n
        h = b[i]
        if h == 0x00                                              # synchronisation: at least 47 zero bits, then a 1
            j = i
            while j <= n && b[j] == 0x00; j += 1; end
            j > n && break
            (b[j] == 0x80 && j - i >= 5) ? push!(out, (kind=:sync,)) : push!(out, (kind=:reserved, value=b[j]))
            i = j + 1
        elseif h == 0x70
            push!(out, (kind=:overflow,)); i += 1
        elseif h & 0x03 != 0                                      # source packet: 1, 2 or 4 payload bytes
            sz = (1, 2, 4)[h&0x03]
            i + sz <= n || break
            v = sum(b[i+k] << (8 * (k - 1)) for k in 1:sz)
            push!(out, (kind=(h & 0x04 == 0 ? :sw : :hw), port=h >> 3, value=v, size=sz)); i += 1 + sz
        elseif h & 0x0f == 0x00                                   # local timestamp
            if h & 0x80 != 0
                r = cont(i + 1, 4); r === nothing && break
                push!(out, (kind=:lts, tc=(h >> 4) & 0x3, value=r[1])); i = r[2]
            else
                push!(out, (kind=:lts, tc=0, value=(h >> 4) & 0x7)); i += 1
            end
        elseif h == 0x94 || h == 0xb4                             # global timestamp 1 / 2
            r = cont(i + 1, h == 0x94 ? 4 : 6); r === nothing && break
            push!(out, (kind=:gts, value=r[1])); i = r[2]
        elseif h & 0x0b == 0x08                                   # extension
            v = (h >> 4) & 0x7
            if h & 0x80 != 0
                r = cont(i + 1, 4); r === nothing && break
                v |= r[1] << 3; i = r[2]
            else
                i += 1
            end
            push!(out, (kind=:ext, value=v))
        else
            push!(out, (kind=:reserved, value=h)); i += 1
        end
    end
    return out, b[i:end]
end
"The text written to an ITM stimulus port (ITM_SendChar writes port 0, one byte per packet)."
itm_text(packets; port=0) =
    String(UInt8[(p.value >> (8k)) & 0xff for p in packets if p.kind == :sw && p.port == port for k in 0:p.size-1])

# ------------------------------------------------------------------------------------------------------ PS/2
"""Decode one RX FIFO word of `ps2_host`: (:byte, value), (:frame_error, 0), (:timeout, 0), (:sent, acknowledged),
(:no_clock, 0)."""
function ps2_rx(w::Integer)
    w < 0x100 && return (:byte, Int(w))
    w == 0x100 && return (:frame_error, 0)
    w == 0x200 && return (:timeout, 0)
    w & 0x700 == 0x400 && return (:sent, w & 1 == 0)
    w == 0x500 && return (:no_clock, 0)
    return (:unknown, Int(w))
end

# Scan code set 2 (the keyboard default). Key names: the unshifted character, or a name for the others.
const PS2_SET2 = Dict{String,Int}(
    "a" => 0x1c, "b" => 0x32, "c" => 0x21, "d" => 0x23, "e" => 0x24, "f" => 0x2b, "g" => 0x34, "h" => 0x33, "i" => 0x43,
    "j" => 0x3b, "k" => 0x42, "l" => 0x4b, "m" => 0x3a, "n" => 0x31, "o" => 0x44, "p" => 0x4d, "q" => 0x15, "r" => 0x2d,
    "s" => 0x1b, "t" => 0x2c, "u" => 0x3c, "v" => 0x2a, "w" => 0x1d, "x" => 0x22, "y" => 0x35, "z" => 0x1a,
    "0" => 0x45, "1" => 0x16, "2" => 0x1e, "3" => 0x26, "4" => 0x25, "5" => 0x2e, "6" => 0x36, "7" => 0x3d, "8" => 0x3e,
    "9" => 0x46, "`" => 0x0e, "-" => 0x4e, "=" => 0x55, "\\" => 0x5d, "[" => 0x54, "]" => 0x5b, ";" => 0x4c,
    "'" => 0x52, "," => 0x41, "." => 0x49, "/" => 0x4a, " " => 0x29, "\n" => 0x5a, "\t" => 0x0d,
    "backspace" => 0x66, "esc" => 0x76, "capslock" => 0x58, "lshift" => 0x12, "rshift" => 0x59, "lctrl" => 0x14,
    "lalt" => 0x11, "numlock" => 0x77, "scrolllock" => 0x7e,
    "f1" => 0x05, "f2" => 0x06, "f3" => 0x04, "f4" => 0x0c, "f5" => 0x03, "f6" => 0x0b, "f7" => 0x83, "f8" => 0x0a,
    "f9" => 0x01, "f10" => 0x09, "f11" => 0x78, "f12" => 0x07)
# Keys with the 0xE0 prefix
const PS2_SET2_EXT = Dict{String,Int}(
    "rctrl" => 0x14, "ralt" => 0x11, "insert" => 0x70, "home" => 0x6c, "pageup" => 0x7d, "delete" => 0x71,
    "end" => 0x69, "pagedown" => 0x7a, "up" => 0x75, "left" => 0x6b, "down" => 0x72, "right" => 0x74,
    "kp_enter" => 0x5a, "kp_slash" => 0x4a, "lgui" => 0x1f, "rgui" => 0x27, "apps" => 0x2f)
const PS2_PAUSE = [0xe1, 0x14, 0x77, 0xe1, 0xf0, 0x14, 0xf0, 0x77]       # Pause has a make code only
# US layout: the character a key gives with Shift held
const PS2_SHIFTED = Dict{Char,Char}(
    '1' => '!', '2' => '@', '3' => '#', '4' => '$', '5' => '%', '6' => '^', '7' => '&', '8' => '*', '9' => '(',
    '0' => ')', '-' => '_', '=' => '+', '[' => '{', ']' => '}', '\\' => '|', ';' => ':', '\'' => '"', ',' => '<',
    '.' => '>', '/' => '?', '`' => '~')
const PS2_UNSHIFT = Dict(v => k for (k, v) in PS2_SHIFTED)

"The bytes for a key going down (`release=false`) or up, in scan code set 2."
function ps2_key_bytes(name::AbstractString; release=false)
    n = name == "\n" || name == "\t" || name == " " ? name : lowercase(name)
    n == "pause" && return release ? Int[] : copy(PS2_PAUSE)
    haskey(PS2_SET2, n) && return release ? [0xf0, PS2_SET2[n]] : [PS2_SET2[n]]
    haskey(PS2_SET2_EXT, n) && return release ? [0xe0, 0xf0, PS2_SET2_EXT[n]] : [0xe0, PS2_SET2_EXT[n]]
    error("PS/2: unknown key '$name'")
end
"The bytes a keyboard sends when `text` is typed on a US layout (Shift is pressed around capitals and symbols)."
function ps2_type_bytes(text)
    out = Int[]
    for c in text
        sh = isuppercase(c) || haskey(PS2_UNSHIFT, c)
        k = string(haskey(PS2_UNSHIFT, c) ? PS2_UNSHIFT[c] : lowercase(c))
        sh && append!(out, ps2_key_bytes("lshift"))
        append!(out, ps2_key_bytes(k)); append!(out, ps2_key_bytes(k; release=true))
        sh && append!(out, ps2_key_bytes("lshift"; release=true))
    end
    return out
end

"""Scan code set 2 decoder: `ps2_key_feed!(d, byte)` returns nothing or (key name, pressed). `text` collects the
characters typed (Shift and Caps Lock applied); `events` every key event."""
mutable struct Ps2KeyDecoder
    brk::Bool; ext::Bool; e1::Int
    shift::Int; caps::Bool
    text::Vector{Char}
    events::Vector{Tuple{String,Bool}}
end
Ps2KeyDecoder() = Ps2KeyDecoder(false, false, 0, 0, false, Char[], Tuple{String,Bool}[])
const PS2_REV = Dict(v => k for (k, v) in PS2_SET2)
const PS2_REV_EXT = Dict(v => k for (k, v) in PS2_SET2_EXT)
function ps2_key_feed!(d::Ps2KeyDecoder, b::Integer)
    if d.e1 > 0                                               # inside the 8-byte Pause sequence
        d.e1 -= 1
        d.e1 == 0 && (push!(d.events, ("pause", true)); return ("pause", true))
        return nothing
    end
    b == 0xe1 && (d.e1 = 7; return nothing)
    b == 0xe0 && (d.ext = true; return nothing)
    b == 0xf0 && (d.brk = true; return nothing)
    name = get(d.ext ? PS2_REV_EXT : PS2_REV, Int(b), nothing)
    pressed = !d.brk; d.brk = false; d.ext = false
    name === nothing && return nothing
    if name in ("lshift", "rshift")
        d.shift = max(0, d.shift + (pressed ? 1 : -1))
    elseif name == "capslock"
        pressed && (d.caps = !d.caps)
    elseif pressed && (length(name) == 1 || name == "kp_enter" || name == "kp_slash")
        c = name == "kp_enter" ? '\n' : name == "kp_slash" ? '/' : name[1]
        if isletter(c)
            (d.shift > 0) ⊻ d.caps && (c = uppercase(c))
        elseif d.shift > 0 && haskey(PS2_SHIFTED, c)
            c = PS2_SHIFTED[c]
        end
        push!(d.text, c)
    end
    push!(d.events, (name, pressed))
    return (name, pressed)
end
"The text typed in a scan code set 2 byte stream."
function ps2_keys(bytes)
    d = Ps2KeyDecoder()
    foreach(b -> ps2_key_feed!(d, b), bytes)
    return String(d.text)
end

# ---- mouse
"""A PS/2 mouse movement packet: 3 bytes, or 4 with the wheel (`dz`, IntelliMouse). dx / dy are 9-bit two's
complement; beyond -256..255 the overflow bits are set."""
function ps2_mouse_packet(dx::Integer, dy::Integer; left=false, right=false, middle=false, dz=nothing)
    xo = !(-256 <= dx <= 255); yo = !(-256 <= dy <= 255)
    x = clamp(dx, -256, 255); y = clamp(dy, -256, 255)
    b0 = Int(left) | (Int(right) << 1) | (Int(middle) << 2) | 0x08 | (Int(x < 0) << 4) | (Int(y < 0) << 5) |
         (Int(xo) << 6) | (Int(yo) << 7)
    p = [b0, x & 0xff, y & 0xff]
    dz === nothing || push!(p, clamp(dz, -8, 7) & 0xff)
    return p
end
"Decode mouse packets (3 bytes, or 4 with `wheel`). A first byte without bit 3 is skipped (resynchronisation)."
function ps2_mouse_decode(bytes; wheel=false)
    out = Any[]; b = collect(Int, bytes); n = wheel ? 4 : 3; i = 1
    while i + n - 1 <= length(b)
        if b[i] & 0x08 == 0
            i += 1; continue
        end
        dx = b[i+1] - ((b[i] & 0x10) != 0 ? 256 : 0); dy = b[i+2] - ((b[i] & 0x20) != 0 ? 256 : 0)
        dz = wheel ? (b[i+3] >= 0x80 ? b[i+3] - 256 : b[i+3]) : 0
        push!(out, (dx=dx, dy=dy, dz=dz, left=b[i] & 1 != 0, right=b[i] & 2 != 0, middle=b[i] & 4 != 0,
                    overflow=b[i] & 0xc0 != 0))
        i += n
    end
    return out
end

# ---- the firmware behind a ps2_device channel: what a keyboard / mouse controller answers
"""Keyboard firmware for a `ps2_device` channel. `ps2_kbd_command!(k, word)` takes an RX FIFO word (a command byte
from the host, or 0x100) and returns the bytes to push; `ps2_kbd_key!(k, name, pressed; now)` the scan codes of a key
event; `ps2_kbd_tick!(k, now)` the typematic repeats that are due (`now` in seconds)."""
mutable struct Ps2Keyboard
    leds::Int; enabled::Bool; typematic::Int
    pending::Symbol                      # the command whose argument byte comes next
    last::Vector{Int}                    # what was sent last (for 0xFE, resend)
    held::Union{Nothing,String}; t_next::Float64
    commands::Vector{Int}
end
Ps2Keyboard() = Ps2Keyboard(0, true, 0x2b, :none, Int[], nothing, 0.0, Int[])
ps2_typematic_delay(code) = 0.25 * (((code >> 5) & 3) + 1)                              # seconds before the first repeat
ps2_typematic_period(code) = (8 + (code & 7)) * (1 << ((code >> 3) & 3)) * 0.00417      # seconds between repeats
function ps2_kbd_command!(k::Ps2Keyboard, w::Integer)
    w == 0x100 && return (k.last = [0xfe])                    # a command with a parity error: ask for it again
    b = Int(w) & 0xff; push!(k.commands, b)
    if k.pending != :none
        k.pending == :leds ? (k.leds = b & 7) : k.pending == :rate ? (k.typematic = b & 0x7f) : nothing
        k.pending = :none
        return (k.last = [0xfa])
    end
    r = if b == 0xff
        k.leds = 0; k.enabled = true; k.typematic = 0x2b; k.held = nothing; [0xfa, 0xaa]    # reset: ACK, self-test passed
    elseif b == 0xf2
        [0xfa, 0xab, 0x83]                                    # the id of an MF2 keyboard
    elseif b == 0xed
        k.pending = :leds; [0xfa]
    elseif b == 0xf3
        k.pending = :rate; [0xfa]
    elseif b == 0xf0
        k.pending = :set; [0xfa]
    elseif b == 0xf4
        k.enabled = true; [0xfa]
    elseif b == 0xf5
        k.enabled = false; [0xfa]
    elseif b == 0xf6
        k.typematic = 0x2b; k.enabled = true; [0xfa]
    elseif b == 0xee
        [0xee]                                                # echo
    elseif b == 0xfe
        return copy(k.last)                                   # resend
    else
        [0xfe]
    end
    return (k.last = r)
end
function ps2_kbd_key!(k::Ps2Keyboard, name::AbstractString, pressed::Bool; now=0.0)
    k.enabled || return Int[]
    if pressed
        k.held = String(name); k.t_next = now + ps2_typematic_delay(k.typematic)
    elseif k.held == name
        k.held = nothing
    end
    return (k.last = ps2_key_bytes(name; release=!pressed))
end
function ps2_kbd_tick!(k::Ps2Keyboard, now)
    out = Int[]
    while k.enabled && k.held !== nothing && now >= k.t_next
        append!(out, ps2_key_bytes(k.held)); k.t_next += ps2_typematic_period(k.typematic)
    end
    return out
end

"""Mouse firmware for a `ps2_device` channel: reset, id, enable, sample rate, resolution, status, and the
IntelliMouse wheel (sample rates 200, 100, 80 in a row turn the id to 3 and the packets to 4 bytes)."""
mutable struct Ps2Mouse
    id::Int; enabled::Bool; rate::Int; resolution::Int; scaling::Bool
    pending::Symbol; last::Vector{Int}; rates::Vector{Int}
    buttons::Int
end
Ps2Mouse() = Ps2Mouse(0, false, 100, 2, false, :none, Int[], Int[], 0)
function ps2_mouse_command!(m::Ps2Mouse, w::Integer)
    w == 0x100 && return (m.last = [0xfe])
    b = Int(w) & 0xff
    if m.pending != :none
        if m.pending == :rate
            m.rate = b; push!(m.rates, b)
            length(m.rates) >= 3 && m.rates[end-2:end] == [200, 100, 80] && (m.id = 3)
        else
            m.resolution = b & 3
        end
        m.pending = :none
        return (m.last = [0xfa])
    end
    r = if b == 0xff
        m.id = 0; m.enabled = false; m.rate = 100; m.resolution = 2; m.scaling = false; empty!(m.rates); [0xfa, 0xaa, 0x00]
    elseif b == 0xf2
        [0xfa, m.id]
    elseif b == 0xf3
        m.pending = :rate; [0xfa]
    elseif b == 0xe8
        m.pending = :resolution; [0xfa]
    elseif b == 0xe6
        m.scaling = false; [0xfa]
    elseif b == 0xe7
        m.scaling = true; [0xfa]
    elseif b == 0xf4
        m.enabled = true; [0xfa]
    elseif b == 0xf5
        m.enabled = false; [0xfa]
    elseif b == 0xf6
        m.rate = 100; m.resolution = 2; m.scaling = false; m.enabled = false; [0xfa]
    elseif b == 0xe9
        [0xfa, (Int(m.enabled) << 5) | (Int(m.scaling) << 4) | m.buttons, m.resolution, m.rate]
    elseif b == 0xeb
        vcat(0xfa, ps2_mouse_packet(0, 0; dz=m.id == 3 ? 0 : nothing))
    elseif b == 0xfe
        return copy(m.last)
    else
        [0xfe]
    end
    return (m.last = r)
end
"The packet for a movement (empty while data reporting is disabled)."
function ps2_mouse_move!(m::Ps2Mouse, dx, dy; left=false, right=false, middle=false, dz=0)
    m.enabled || return Int[]
    m.buttons = Int(left) | (Int(right) << 1) | (Int(middle) << 2)
    return (m.last = ps2_mouse_packet(dx, dy; left, right, middle, dz=m.id == 3 ? dz : nothing))
end

# ---- the driver on top of a ps2_host channel: what a PC's keyboard controller does
"""PC-side driver for a `ps2_host` channel. `push(byte)` writes the TX FIFO; `pop()` returns the next RX FIFO
word, or nothing when there is none yet (it may let time pass). Data bytes that arrive while a command is
running are kept in `rxq`."""
mutable struct Ps2HostDriver
    push::Any
    pop::Any
    rxq::Vector{Int}
    resends::Int
    polls::Int
end
Ps2HostDriver(push, pop; polls=4000) = Ps2HostDriver(push, pop, Int[], 0, polls)
function ps2_next_word!(d::Ps2HostDriver)
    for _ in 1:d.polls
        w = d.pop()
        w === nothing || return Int(w)
    end
    error("PS/2: no answer from the device")
end
"Send one byte and wait for the chip's report (0x400: clocked out and acknowledged on the wire)."
function ps2_send_byte!(d::Ps2HostDriver, b::Integer)
    d.push(b)
    while true
        kind, v = ps2_rx(ps2_next_word!(d))
        kind == :sent && return v
        kind == :no_clock && error("PS/2: the device does not clock (no device?)")
        kind == :byte && push!(d.rxq, v)                      # a scan code that was already on its way
    end
end
"The next byte from the device. A frame with a parity / stop error is asked for again (0xFE)."
function ps2_response!(d::Ps2HostDriver)
    while true
        kind, v = ps2_rx(ps2_next_word!(d))
        kind == :byte && return v
        kind == :frame_error && (d.resends += 1; ps2_send_byte!(d, 0xfe))
    end
end
"""Send a command (and its argument bytes): each byte must be answered with 0xFA; 0xFE (resend) is honoured up to
`tries` times. Returns the `reply` bytes that follow the last acknowledge."""
function ps2_command!(d::Ps2HostDriver, bytes...; reply=0, tries=3)
    for b in bytes
        ok = false
        for _ in 1:tries
            ps2_send_byte!(d, b) || error("PS/2: command 0x$(string(b, base=16)) was not acknowledged on the wire")
            r = ps2_response!(d)
            while !(r in (0xfa, 0xfe, 0xee))                  # a scan code in between: keep it
                push!(d.rxq, r); r = ps2_response!(d)
            end
            r == 0xfe && (d.resends += 1; continue)
            ok = true; break
        end
        ok || error("PS/2: command 0x$(string(b, base=16)) refused")
    end
    return Int[ps2_response!(d) for _ in 1:reply]
end
"The next `n` data bytes (scan codes, mouse packets)."
ps2_read!(d::Ps2HostDriver, n::Integer) = Int[isempty(d.rxq) ? ps2_response!(d) : popfirst!(d.rxq) for _ in 1:n]
"Reset a keyboard and bring it up: returns (self-test result, id bytes). 0xAA and [0xAB, 0x83] for an MF2 keyboard."
function ps2_kbd_init!(d::Ps2HostDriver; leds=0)
    bat = ps2_command!(d, 0xff; reply=1)[1]
    id = ps2_command!(d, 0xf2; reply=2)
    ps2_command!(d, 0xed, leds); ps2_command!(d, 0xf4)
    return (bat=bat, id=id)
end
"Reset a mouse, try the IntelliMouse wheel, enable reporting: returns (self-test result, id): id 3 = 4-byte packets."
function ps2_mouse_init!(d::Ps2HostDriver; wheel=true)
    r = ps2_command!(d, 0xff; reply=2)
    wheel && ps2_command!(d, 0xf3, 200, 0xf3, 100, 0xf3, 80)
    id = ps2_command!(d, 0xf2; reply=1)[1]
    ps2_command!(d, 0xf4)
    return (bat=r[1], id=id)
end
