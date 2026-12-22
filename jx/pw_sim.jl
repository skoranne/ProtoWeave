# Cycle-accurate simulation of the ProtoWeave barrel core: pw_step (the JuliaXLS source) + one synchronous SRAM model +
# pin-level bus resolution + a bit-banged host SPI master. Used by the golden-model protocol tests.

include(joinpath(@__DIR__, "pw_core.jl"))
using JSON

mutable struct PWSim
    s::Top
    mem::Vector{UInt32}             # 1024 x 32 program SRAM (sm << 8 | index)
    dout::UInt32
    ui::UInt8                       # host-driven ui pins (ui[7:5] belong to the host SPI)
    peer_ui::UInt8                  # peer-driven ui pins
    peer_drv::UInt8                 # peers pulling uio lines low (open-drain / push-pull 0)
    peer_hi::UInt8                  # peers driving uio lines high (push-pull 1)
    line::UInt8                     # resolved uio line levels
    cyc::Int
    peers::Vector{Any}              # f(sim) called every cycle before the clock edge
    contention::Int
    vcd::Union{Nothing,IO}
    rec::Union{Nothing,Vector{Tuple{TopIn,TopOut}}}     # per-cycle (inputs, outputs) for RTL / GL replay
    pull::UInt8                     # level of an undriven uio line (pull-ups; a 0 bit is a pull-down)
    emask::UInt16                   # pins ({ui, uio} bits) whose level half a clock before this edge a peer set ...
    eval::UInt16                    # ... to this (else that level is the one at the edge)
    sa0::Dict{Int,UInt32}           # SRAM fault model (BIST tests): word -> bits stuck at 0 / at 1
    sa1::Dict{Int,UInt32}
    post::Any                       # nothing, or f(::Top) -> Top applied after every clock (logic fault injection)
end

function PWSim()
    PWSim(top_reset(), zeros(UInt32, 1024), 0x00000000, 0x80, 0x1f, 0x00, 0x00, 0xff, 0,
          Any[], 0, nothing, get(ENV, "PW_RECORD", "") == "" ? nothing : (push!(ALL_TRACES, Tuple{TopIn,TopOut}[]); ALL_TRACES[end]),
          0xff, 0x0000, 0x0000, Dict{Int,UInt32}(), Dict{Int,UInt32}(), nothing)
end
const MEN_X = Ref(get(ENV, "PW_MEN_X", "") == "1")
const ALL_TRACES = Vector{Vector{Tuple{TopIn,TopOut}}}()
const REC_MAX = Ref(parse(Int, get(ENV, "PW_RECORD_MAX", "1500000")))
const DROPPED = Ref(0)

# Pad outputs (a function of the state only)
pads(s::Top) = pad_out(s)

uo(sim::PWSim) = pads(sim.s)[1]

function resolve!(sim::PWSim)
    _, o, oe = pads(sim.s)
    # wired: a line is low if anyone drives it low; DUT push-pull high vs peer low is contention
    dut_low = oe & ~o
    dut_high = oe & o
    sim.contention += count_ones((dut_high & sim.peer_drv) | (dut_low & sim.peer_hi))
    sim.line = (sim.pull | dut_high | sim.peer_hi) & ~(dut_low | sim.peer_drv)
    return sim.line
end

function cycle!(sim::PWSim)
    resolve!(sim)
    sim.emask = 0x0000
    for p in sim.peers
        p(sim)
    end
    line = resolve!(sim)
    ui = (sim.ui & 0xe0) | (sim.peer_ui & 0x1f)
    now = (UInt16(ui) << 8) | UInt16(line)
    inp = TopIn(ui, line, sim.dout, (now & ~sim.emask) | (sim.eval & sim.emask))
    ns, o = pw_step(sim.s, inp)
    if sim.rec !== nothing                          # traces longer than PW_RECORD_MAX clocks are dropped (too long
        push!(sim.rec, (inp, o))                    # for the Verilog replay; the nominal-timing link-pulse tests)
        if length(sim.rec) > REC_MAX[]
            empty!(sim.rec); sizehint!(sim.rec, 0); sim.rec = nothing; DROPPED[] += 1
        end
    end
    if !o.men                                   # SRAM disabled: the macro holds its output (PW_MEN_X=1: garbage
        MEN_X[] && (sim.dout = 0xa5a5a5a5 ⊻ UInt32(sim.cyc & 0xffffffff))   # instead, to show nothing reads it)
    elseif o.mwe
        sim.mem[Int(o.maddr & 0x03ff) + 1] = o.mdin
    else
        w = Int(o.maddr & 0x03ff)
        sim.dout = (sim.mem[w + 1] & ~get(sim.sa0, w, 0x00000000)) | get(sim.sa1, w, 0x00000000)
    end
    sim.s = sim.post === nothing ? ns : sim.post(ns)
    sim.cyc += 1
    return o
end

run!(sim::PWSim, n::Integer) = (for _ in 1:n; cycle!(sim); end; sim)
function run_until!(f, sim::PWSim, maxc::Integer)
    for _ in 1:maxc
        f(sim) && return true
        cycle!(sim)
    end
    return false
end

# ---------------------------------------------------------------- host SPI (mode 0, MSB first), SCK = clk / (2 half)
const HALF = Ref(8)

function spi_xfer!(sim::PWSim, tx::Vector{UInt8})
    rx = UInt8[]
    sim.ui = (sim.ui & 0x1f) | 0x80            # CS_n high, SCK low
    run!(sim, HALF[])
    sim.ui &= 0x7f                              # CS_n low
    run!(sim, HALF[])
    for b in tx
        r = 0x00
        for k in 7:-1:0
            mosi = (b >> k) & 1
            sim.ui = (sim.ui & ~0x60) | (UInt8(mosi) << 5)          # SCK low, MOSI set
            run!(sim, HALF[])
            r = (r << 1) | ((uo(sim) >> 7) & 0x01)                   # sample MISO at the rising edge
            sim.ui |= 0x40                                           # SCK high
            run!(sim, HALF[])
        end
        push!(rx, r)
    end
    sim.ui &= ~0x40
    run!(sim, HALF[])
    sim.ui |= 0x80
    run!(sim, 2 * HALF[])
    return rx
end

be32(w) = UInt8[(w >> 24) & 0xff, (w >> 16) & 0xff, (w >> 8) & 0xff, w & 0xff]
sm_addr(sm, r) = 0x400 + 16 * sm + r
const G_PINOUT, G_PINOE, G_PINS, G_OD, G_TIME, G_ID, G_SMEN = 0x480, 0x481, 0x482, 0x483, 0x484, 0x485, 0x486
# fast serial lane (globals 0x488-0x492)
const L_MODE, L_PINS, L_TX, L_RX, L_SYNC, L_SMASK, L_EOP, L_STAT = 0x488, 0x489, 0x48a, 0x48b, 0x48c, 0x48d, 0x48e, 0x48f
const L_CRCPOLY, L_CRCINIT, L_CRCCHK = 0x490, 0x491, 0x492
const R_CTRL, R_CLKDIV, R_PINCTRL, R_EXECCTRL, R_SHIFTCTRL, R_TX, R_RX, R_FSTAT = 0, 1, 2, 3, 4, 5, 6, 7
const R_CRCPOLY, R_CRC, R_CRCCFG, R_CRCCHK, R_X, R_Y, R_Z, R_W = 8, 9, 10, 11, 12, 13, 14, 15

hwrite!(sim, addr, words; inc=true) =
    spi_xfer!(sim, vcat(UInt8[inc ? 0x02 : 0x12, (addr >> 8) & 0xff, addr & 0xff], (be32(w) for w in words)...))
function hread!(sim, addr, n=1; inc=true)
    rx = spi_xfer!(sim, vcat(UInt8[inc ? 0x0b : 0x1b, (addr >> 8) & 0xff, addr & 0xff, 0x00], zeros(UInt8, 4n)))
    return [UInt32(rx[4+4k+1]) << 24 | UInt32(rx[4+4k+2]) << 16 | UInt32(rx[4+4k+3]) << 8 | UInt32(rx[4+4k+4])
            for k in 0:n-1]
end

const ASM = joinpath(@__DIR__, "..", "tools", "pwasm.py")
function assemble(path::AbstractString; defs=Dict{String,Int}())
    args = String[]
    for (k, v) in defs
        push!(args, "-D", "$k=$v")
    end
    out = tempname() * ".json"
    run(`python3 $ASM $path -o $out $args`)
    p = JSON.parsefile(out)
    rm(out)
    return p
end

function load!(sim::PWSim, prog, sm::Integer; start=true, pc=0)
    hwrite!(sim, sm_addr(sm, R_CTRL), [0])
    hwrite!(sim, sm << 8, UInt32.(prog["words"]))
    r = prog["regs"]
    hwrite!(sim, sm_addr(sm, R_CLKDIV), UInt32[r["clkdiv"], r["pinctrl"], r["execctrl"], r["shiftctrl"]])
    hwrite!(sim, sm_addr(sm, R_CRCPOLY), UInt32[r["crcpoly"], get(r, "crc", 0), r["crccfg"], r["crcchk"]])
    hwrite!(sim, sm_addr(sm, R_CTRL), [UInt32(pc << 8 | 0x6)])
    g = prog["globals"]
    haskey(g, "od") && hwrite!(sim, G_OD, [hread!(sim, G_OD)[1] | UInt32(g["od"])])
    haskey(g, "pin_mask") && hwrite!(sim, G_PINOUT, [(hread!(sim, G_PINOUT)[1] & ~UInt32(g["pin_mask"])) | UInt32(g["pin_val"])])
    haskey(g, "dir_mask") && hwrite!(sim, G_PINOE, [(hread!(sim, G_PINOE)[1] & ~UInt32(g["dir_mask"])) | UInt32(g["dir_val"])])
    start && hwrite!(sim, sm_addr(sm, R_CTRL), [UInt32(pc << 8 | 0x1)])
    return sim
end

hpush!(sim, sm, words) = hwrite!(sim, sm_addr(sm, R_TX), UInt32.(words); inc=false)
fstat(sim, sm) = (v = hread!(sim, sm_addr(sm, R_FSTAT))[1]; (tx=Int(v & 0xff), rx=Int((v >> 8) & 0xff)))
# RX read word: [15:0] the FIFO head, [18:16] the level before the pop (silicon 4.7; 0 on 4.6)
hpop!(sim, sm, n) = hread!(sim, sm_addr(sm, R_RX), n; inc=false) .& 0x0000ffff
"""Read the RX FIFO in one streaming transfer of `n` words, without asking for the level first: returns the words
whose level field was not 0 (silicon 4.7)."""
hdrain!(sim, sm, n=5) = [w & 0x0000ffff for w in hread!(sim, sm_addr(sm, R_RX), n; inc=false) if (w >> 16) & 0x7 != 0]
