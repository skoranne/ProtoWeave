# The learned protocol engine inside the core (pw_step): learn a USB low-speed function from a teacher on the chip's
# pins, then answer unseen traffic in its place. Timing, sync pattern and tables are all learned on chip through the
# shared SRAM port (quarters 2 and 3); the host only writes the hyper-parameters found by jx/learn/test_lpe.jl.
# Included at the end of test_protocols.jl (replayed on the Verilog by trace_equiv.jl); also runs on its own.
if !isdefined(Main, :PWSim)
    include(joinpath(@__DIR__, "pw_sim.jl"))
    include(joinpath(@__DIR__, "peers.jl"))
end
using Test, Random

module LS                                                 # the stand-alone model's traffic generators and checks
include(joinpath(@__DIR__, "learn", "lpe_sim.jl"))
end

const LPE_BASE = 0x4a0
lpe_w!(sim, r, v) = hwrite!(sim, LPE_BASE + r, UInt32.(v))
lpe_r(sim, r) = hread!(sim, LPE_BASE + r)[1]

# Play a stream on uio0 (D+) / uio1 (D-) with the teacher-drives flag on ui0. :teach, the teacher answers;
# :run, the host side releases the bus where the device answers. Returns the line levels per clock.
function lpe_play!(sim, w, mode)
    n = length(w)
    A = falses(n); B = falses(n)
    for t in 1:n
        if mode == :teach && w.tact[t]
            drive_uio!(sim, 0, (w.tval[t] & 0x01) != 0); drive_uio!(sim, 1, (w.tval[t] & 0x02) != 0)
        elseif mode == :run && w.tact[t]
            drive_uio!(sim, 0, nothing); drive_uio!(sim, 1, nothing)
        else
            drive_uio!(sim, 0, w.a[t]); drive_uio!(sim, 1, w.b[t])
        end
        drive_ui!(sim, 16, mode == :teach && w.tact[t])
        cycle!(sim)
        A[t] = sim.line & 0x01 != 0; B[t] = sim.line & 0x02 != 0
    end
    drive_uio!(sim, 0, false); drive_uio!(sim, 1, true); drive_ui!(sim, 16, false)   # idle J
    return A, B
end

@testset "learned protocol engine in the core" begin
    @testset "USB low-speed function: learned on the chip's pins, then answers in the teacher's place" begin
        rng = MersenneTwister(21)
        train = LS.usb_stream(rng, 30); test = LS.usb_stream(rng, 12)
        sim = PWSim(); run!(sim, 8)
        drive_uio!(sim, 0, false); drive_uio!(sim, 1, true)
        @test hread!(sim, 0x487)[1] == PW_VERSION
        lpe_w!(sim, 0x0b, [0 | (1 << 5) | (16 << 10)])                       # A = uio0, B = uio1, teacher = ui0
        # K = 6, pin B used, field on at destuffed 3, stuff after 7, tables in quarters 2 and 3, idle 12
        lpe_w!(sim, 0x01, [6 | 0x0080 | 0x0400 | (2 << 11), 7 | (3 << 8), 12])
        lpe_w!(sim, 0x00, [1]); lpe_play!(sim, train, :teach)               # the slot period
        lpe_w!(sim, 0x00, [2]); lpe_play!(sim, train, :teach)               # the sync pattern
        per = lpe_r(sim, 0x04); sw = lpe_r(sim, 0x05); sm = lpe_r(sim, 0x06)
        @test abs(per / 16 - LS.USB_TB) < 0.3
        @test sw == 0x6665 && sm == 0xffff
        lpe_w!(sim, 0x00, [5])                                               # clear the tables
        @test run_until!(s -> s.s.lpe.mode == 0x00, sim, 20_000)
        lpe_w!(sim, 0x07, [0])
        for _ in 1:3
            lpe_w!(sim, 0x00, [3]); lpe_play!(sim, train, :teach)
        end
        ent = lpe_r(sim, 0x07); late = lpe_r(sim, 0x09)
        @test 100 < ent < 400 && late == 0
        lpe_w!(sim, 0x00, [4])
        c0 = sim.contention
        A, B = lpe_play!(sim, test, :run)
        @test isempty(LS.failures(test, A, B))                               # every handshake right, no extras
        @test sim.contention == c0
        @test lpe_r(sim, 0x09) == 0
    end
end
