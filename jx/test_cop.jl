# Golden-model tests of the coprocessor (pw_cop.jl), through the bit-level host SPI port: vector multiply-accumulate
# mod 2^32, used here as the linear part of an LWE homomorphic scheme. Included at the end of
# test_protocols.jl (so jx/trace_equiv.jl replays these traces on the Verilog too); also runs on its own:
#   julia --project=<JuliaXLS> jx/test_cop.jl
if !isdefined(Main, :PWSim)
    include(joinpath(@__DIR__, "pw_sim.jl"))
    include(joinpath(@__DIR__, "peers.jl"))
end
using Test, Random

const C_HEA, C_HEW, C_HEC = 0x493, 0x494, 0x495

cw4(b) = (b = vcat(b, zeros(UInt8, (4 - length(b) % 4) % 4));
          UInt32[UInt32(b[i]) | UInt32(b[i+1]) << 8 | UInt32(b[i+2]) << 16 | UInt32(b[i+3]) << 24 for i in 1:4:length(b)])
cb4(w) = reduce(vcat, [UInt8[(x >> (8k)) & 0xff for k in 0:3] for x in w])

# ------------------------------------------------------------------------------------------- LWE (host side)
# Secret s in {-1, 0, 1}^n, a uniform mod 2^32, b = <a, s> + e + DELTA * m, e a centred binomial (|e| <= 2^10).
const LWE_DELTA = UInt32(1) << 24                        # plaintext modulus t = 2^8
lwe_keygen(rng, n) = rand(rng, Int32[-1, 0, 1], n)
function lwe_encrypt(rng, s, m::Integer)
    a = rand(rng, UInt32, length(s))
    e = sum(rand(rng, 0:1, 2048)) - 1024
    b = reduce(+, a .* reinterpret.(UInt32, s); init=0x00000000) + reinterpret(UInt32, Int32(e)) +
        LWE_DELTA * UInt32(mod(m, 256))
    return vcat(a, b)
end
function lwe_decrypt(s, c::Vector{UInt32})
    ph = c[end] - reduce(+, c[1:end-1] .* reinterpret.(UInt32, s); init=0x00000000)
    return Int((ph + (LWE_DELTA >> 1)) >> 24) & 0xff
end

cop_wait!(sim, reg, mask; maxc=400_000) = run_until!(s -> s.s.cop.hst == 0x00, sim, maxc)

@testset "coprocessor" begin
    @testset "HE: weighted sum of LWE ciphertexts (n = 255, q = 2^32), no key on chip" begin
        rng = MersenneTwister(11)
        n = 255
        s = lwe_keygen(rng, n)
        msgs = [17, 200, 3, 99]; ws = Int32[1, -2, 5, 3]
        sim = PWSim(); run!(sim, 8)
        acc = zeros(UInt32, n + 1)
        for (k, (mv, w)) in enumerate(zip(msgs, ws))
            c = lwe_encrypt(rng, s, mv)
            @test lwe_decrypt(s, c) == mv
            hwrite!(sim, 0x200, c)                               # SM2's quarter: the source
            hwrite!(sim, C_HEA, UInt32[0x300 | (UInt32(0x200) << 16), reinterpret(UInt32, w)])
            hwrite!(sim, C_HEC, UInt32[(UInt32(1) << 31) | (k == 1 ? UInt32(1) << 30 : 0) | (n + 1)])
            @test cop_wait!(sim, 0, 0)
            @test hread!(sim, C_HEC)[1] & 0x00030000 == 0x00020000   # done, not busy
            acc = k == 1 ? reinterpret(UInt32, w) .* c : acc .+ reinterpret(UInt32, w) .* c
        end
        got = hread!(sim, 0x300, n + 1)
        @test got == acc                                         # exact mod 2^32
        @test lwe_decrypt(s, got) == mod(sum(msgs .* ws), 256)
        @test hread!(sim, G_ID)[1] == 0x4A585057 && hread!(sim, 0x487)[1] == 0x00040700
    end

    @testset "HE: n = 511 over all four quarters, noise sigma = 2^19.5 (large-noise parameters), t = 16" begin
        rng = MersenneTwister(12)
        n = 511; lt = 4                                          # plaintext modulus 2^4, DELTA = 2^28
        s = lwe_keygen(rng, n)
        enc(m) = (a = rand(rng, UInt32, n); e = round(Int64, randn(rng) * 2.0^19.5);
                  vcat(a, reduce(+, a .* reinterpret.(UInt32, s); init=0x00000000) + UInt32(mod(e, 2^32)) +
                              (UInt32(mod(m, 16)) << (32 - lt))))
        dec(c) = Int(((c[end] - reduce(+, c[1:end-1] .* reinterpret.(UInt32, s); init=0x00000000)) +
                      (UInt32(1) << (31 - lt))) >> (32 - lt))
        sim = PWSim(); run!(sim, 8)
        msgs = [5, 9, 3]; ws = Int32[1, 1, -1]
        for (k, (mv, w)) in enumerate(zip(msgs, ws))
            c = enc(mv)
            hwrite!(sim, 0x000, c)                               # quarters 0-1: the source
            hwrite!(sim, C_HEA, UInt32[0x200, reinterpret(UInt32, w)])    # quarters 2-3: the accumulator
            hwrite!(sim, C_HEC, UInt32[(UInt32(1) << 31) | (k == 1 ? UInt32(1) << 30 : 0) | (n + 1)])
            @test cop_wait!(sim, 0, 0)
        end
        @test dec(hread!(sim, 0x200, n + 1)) == mod(sum(msgs .* ws), 16)
    end

    @testset "the registers of the FIX engine that was here up to 4.6 (globals 22 to 31)" begin
        sim = PWSim(); run!(sim, 8)
        hwrite!(sim, 0x496, fill(0xffffffff, 10))
        @test all(==(0), hread!(sim, 0x496, 10))                 # read 0, ignore writes
        @test hread!(sim, C_HEA, 3) == [0, 0, 0]                 # and the write did not reach the coprocessor
    end
end
