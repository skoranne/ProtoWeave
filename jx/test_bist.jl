# Built-in self-test and repair (docs/DFT.md): memory BIST with fault injection in the SRAM model, quarter remap and
# fencing as repair, and the logic-BIST signature against the golden model with a stuck-at fault in one state
# machine. Included at the end of test_protocols.jl; also runs on its own.
if !isdefined(Main, :PWSim)
    include(joinpath(@__DIR__, "pw_sim.jl"))
    include(joinpath(@__DIR__, "peers.jl"))
end
using Test

const B_CTL, B_BG, B_RANGE, B_MAP, B_FAIL, B_SYN, B_QMAP, B_FENCE, B_MISR, B_MMASK = (0x4b0 + k for k in 0:9)

function march!(sim; bg=0x00000000, lo=0, hi=1023)
    hwrite!(sim, B_BG, [bg, UInt32(lo) | (UInt32(hi) << 16)])
    hwrite!(sim, B_CTL, [1])
    @assert run_until!(s -> !s.s.bist.act, sim, 200_000)
    run!(sim, 4)
    st = hread!(sim, B_CTL)[1]
    m = hread!(sim, B_MAP)[1]; f = hread!(sim, B_FAIL)[1]; syn = hread!(sim, B_SYN)[1]
    return (done=(st & 2) != 0, fail=(st & 4) != 0, map=m, nf=Int(f & 0xffff), fa=Int(f >> 16), syn=syn,
            clocks=sim.cyc)
end

# the logical program of SM k at physical quarter q, words [base, base + n)
function load_at!(sim, prog, sm, q; base=0)
    hwrite!(sim, sm_addr(sm, R_CTRL), [0])
    hwrite!(sim, (q << 8) + base, UInt32.(prog["words"]))
    r = prog["regs"]
    hwrite!(sim, sm_addr(sm, R_CLKDIV), UInt32[r["clkdiv"], r["pinctrl"], r["execctrl"], r["shiftctrl"]])
    hwrite!(sim, sm_addr(sm, R_CRCPOLY), UInt32[r["crcpoly"], get(r, "crc", 0), r["crccfg"], r["crcchk"]])
    hwrite!(sim, sm_addr(sm, R_CTRL), [UInt32(base << 8 | 0x6)])
end

# Self-test signature of the state machines in `mask` after n clocks with everything else idle.
function signature!(sim, prog, mask; n=4000, qmap=0xe4)
    hwrite!(sim, G_SMEN, [0])
    hwrite!(sim, B_QMAP, [qmap])
    for k in 0:3
        ((mask >> k) & 1) == 1 && load_at!(sim, prog, k, (qmap >> 2k) & 3)
    end
    hwrite!(sim, B_MISR, [0xffffffff, mask])
    hwrite!(sim, G_SMEN, [mask | (mask << 8)])
    run!(sim, n)
    hwrite!(sim, G_SMEN, [0])
    hwrite!(sim, B_MMASK, [0])
    return hread!(sim, B_MISR)[1]
end

# stuck-at on bit b of register x in state machine k (ring stage j holds SM (slot + j - 1) mod 4)
function stuck_x(k, b, v)
    return function (t::Top)
        j = mod(k - t.slot, 4) + 1
        sm = t.sm[j]
        nx = v ? sm.x | (0x0001 << b) : sm.x & ~(0x0001 << b)
        nsm = SM((f == :x ? nx : getfield(sm, f) for f in fieldnames(SM))...)
        Top(ntuple(i -> i == j ? nsm : t.sm[i], 4), (getfield(t, f) for f in fieldnames(Top)[2:end])...)
    end
end

@testset "BIST and repair" begin
    prog = assemble(joinpath(@__DIR__, "..", "programs", "selftest.pws"))
    @testset "memory BIST: March C-, clean SRAM" begin
        sim = PWSim(); run!(sim, 8)
        @test hread!(sim, 0x487)[1] == PW_VERSION
        for bg in (0x00000000, 0x55555555, 0x33333333, 0x0f0f0f0f)
            c0 = sim.cyc
            r = march!(sim; bg)
            @test r.done && !r.fail && r.map == 0 && r.nf == 0
            bg == 0 && @test sim.cyc - c0 < 50_000                     # 10 N operations, one grant in 4 clocks
        end
    end
    @testset "memory BIST: stuck-at, coupling-free faults found and located" begin
        sim = PWSim(); run!(sim, 8)
        sim.sa1[0x123] = 0x00000100                                     # quarter 1, block 9
        sim.sa0[0x3e0] = 0x80000000                                     # quarter 3, block 31
        r = march!(sim)
        @test r.fail && r.map == (UInt32(1) << 9) | (UInt32(1) << 31)
        @test r.fa == 0x123 && r.syn == 0x00000100                       # first: r0 of element 1 at 0x123
        @test r.nf == 3 + 2                                              # stuck-at-1: the 3 r0; stuck-at-0: the 2 r1
        # a range restricted to quarter 0 is clean
        r = march!(sim; lo=0, hi=255)
        @test !r.fail && r.map == 0
    end
    @testset "repair: a bad quarter is mapped out, the program runs from another quarter" begin
        # golden signature of SM 1 running from its own quarter
        ref = signature!(PWSim(), prog, 0b0010)
        sim = PWSim(); run!(sim, 8)
        for w in 0x100:0x1ff
            sim.sa0[w] = 0xffffffff                                     # quarter 1 dead
        end
        r = march!(sim)
        bad = [q for q in 0:3 if (r.map >> (8q)) & 0xff != 0]
        @test bad == [1]
        # unrepaired: SM 1 fetches zeros and the signature differs
        @test signature!(sim, prog, 0b0010) != ref
        # repair: SM 1 -> quarter 3 (SM 3, the spare, is fenced and its quarter given to SM 1)
        hwrite!(sim, B_FENCE, [0b1000])
        qm = 0 | (3 << 2) | (2 << 4) | (3 << 6)
        @test signature!(sim, prog, 0b0010; qmap=qm) == ref
        # the fenced SM cannot be started, by SMEN or by its CTRL register
        hwrite!(sim, G_SMEN, [0b1000]); run!(sim, 20)
        hwrite!(sim, sm_addr(3, R_CTRL), [0x1]); run!(sim, 20)
        @test hread!(sim, G_SMEN)[1] & 0b1000 == 0
    end
    @testset "logic BIST: the signature locates a stuck-at fault in one state machine" begin
        refs = [signature!(PWSim(), prog, 1 << k) for k in 0:3]
        # expected signatures from the golden model, one per state machine (the barrel phase at which SMEN lands
        # differs, so they need not be equal); repeatable run to run
        @test refs == [signature!(PWSim(), prog, 1 << k) for k in 0:3]
        @test length(unique(refs)) >= 2 || refs[1] != 0xffffffff
        sim = PWSim(); sim.rec = nothing                                # injected faults are not in the RTL
        sim.post = stuck_x(2, 3, true)                                  # SM 2: x[3] stuck at 1
        got = [signature!(sim, prog, 1 << k) for k in 0:3]
        @test findall(got .!= refs) == [3]                              # only SM 2 fails
    end
end
