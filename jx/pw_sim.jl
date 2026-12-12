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
end

function PWSim()
    PWSim(top_reset(), zeros(UInt32, 1024), 0x00000000, 0x80, 0x1f, 0x00, 0x00, 0xff, 0,
          Any[], 0, nothing, get(ENV, "PW_RECORD", "") == "" ? nothing : (push!(ALL_TRACES, Tuple{TopIn,TopOut}[]); ALL_TRACES[end]))
end
const ALL_TRACES = Vector{Vector{Tuple{TopIn,TopOut}}}()

# Pad outputs (a function of the state only)
function pads(s::Top)
    p8 = UInt8(s.pout & 0xff)
    uio_out = p8 & ~s.od
    uio_oe = (s.poe & ~s.od) | (~p8 & s.od)
    uo = UInt8((s.pout >> 8) & 0x7f) | (((s.host.tsh >> 31) & 1) != 0 ? 0x80 : 0x00)
    return uo, uio_out, uio_oe
end

uo(sim::PWSim) = pads(sim.s)[1]

function resolve!(sim::PWSim)
    _, o, oe = pads(sim.s)
    # wired: a line is low if anyone drives it low; DUT push-pull high vs peer low is contention
    dut_low = oe & ~o
    dut_high = oe & o
    sim.contention += count_ones((dut_high & sim.peer_drv) | (dut_low & sim.peer_hi))
    sim.line = ~(dut_low | sim.peer_drv)
    return sim.line
end

function cycle!(sim::PWSim)
    resolve!(sim)
    for p in sim.peers
        p(sim)
    end
    line = resolve!(sim)
    ui = (sim.ui & 0xe0) | (sim.peer_ui & 0x1f)
    inp = TopIn(ui, line, sim.dout)
    ns, o = pw_step(sim.s, inp)
    sim.rec === nothing || push!(sim.rec, (inp, o))
    if o.mwe
        sim.mem[Int(o.maddr & 0x03ff) + 1] = o.mdin
    else
        sim.dout = sim.mem[Int(o.maddr & 0x03ff) + 1]
    end
    sim.s = ns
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
hpop!(sim, sm, n) = hread!(sim, sm_addr(sm, R_RX), n; inc=false)
