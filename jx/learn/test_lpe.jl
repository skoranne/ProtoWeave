# Feasibility study of the learned protocol engine: learn an I2C target, a CAN node's ACK and a USB low-speed
# function's handshakes from teacher traffic, then answer unseen traffic.   julia jx/learn/test_lpe.jl
using Test, Random, Printf
include(joinpath(@__DIR__, "lpe_sim.jl"))

function study(name, gen, base, idle; od, twopin, ntrain, nval, ntest, seed=1)
    rng = MersenneTwister(seed)
    train = gen(rng, ntrain); val = gen(rng, nval); test = gen(MersenneTwister(seed + 100), ntest)
    println("== $name: $(train.ntr) training / $(val.ntr) validation / $(test.ntr) test transactions, ",
            @sprintf("%.1f M clocks of training", length(train) / 1e6))
    t0 = time()
    h, t = search(base, idle, train, val; od=od, twopin=twopin)
    ch = train_chip(base, idle, train, h; od=od, timing=t)
    e, c, mi = Int(ch.s.entries), Int(ch.s.conflicts), Int(ch.s.misses)
    bad = evaluate(ch, test; od=od)
    ch0 = train_chip(base, idle, train, Hyper(0, false, false, 0, -1); od=od, timing=t)
    bad0 = evaluate(ch0, test; od=od)
    syncs = t[3] == 0xffff && t[4] >= 2 ? @sprintf("0x%04x", t[2]) : "none"
    @printf("  learned: slot %d clocks, sync %s; table %d entries, %d conflicts, %d late slots\n", t[1], syncs, e, c, mi)
    @printf("  test: %d / %d transactions correct (untuned defaults: %d / %d); %.0f s\n",
            test.ntr - length(bad), test.ntr, test.ntr - length(bad0), test.ntr, time() - t0)
    return (; name, h, per=t[1], sync=syncs, entries=e, conflicts=c, ok=test.ntr - length(bad), n=test.ntr,
            ok0=test.ntr - length(bad0))
end

const RES = []
@testset "learned protocol engine" begin
    r = study("I2C target 0x50 (100 kHz)", i2c_stream, UInt16(0x0380), 0x08; od=true, twopin=true,
              ntrain=60, nval=30, ntest=100)
    push!(RES, r); @test r.ok == r.n
    r = study("CAN ACK (500 kb/s)", can_stream, UInt16(0x0200), 0x0a; od=true, twopin=false,
              ntrain=45, nval=27, ntest=100)
    push!(RES, r); @test r.ok == r.n
    r = study("USB LS function (1.5 Mb/s)", usb_stream, UInt16(0x0080), 0x0c; od=false, twopin=true,
              ntrain=40, nval=20, ntest=100)
    push!(RES, r); @test r.ok == r.n
end
