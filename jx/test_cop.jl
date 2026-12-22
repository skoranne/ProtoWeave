# Golden-model tests of the coprocessors (pw_cop.jl), through the bit-level host SPI port and, for FIX, the fast
# lane: linear homomorphic MAC over LWE ciphertexts, FIX parse / finalize / auto-reply. Included at the end of
# test_protocols.jl (so jx/trace_equiv.jl replays these traces on the Verilog too); also runs on its own:
#   julia --project=<JuliaXLS> jx/test_cop.jl
if !isdefined(Main, :PWSim)
    include(joinpath(@__DIR__, "pw_sim.jl"))
    include(joinpath(@__DIR__, "peers.jl"))
end
using Test, Random

const C_HEA, C_HEW, C_HEC = 0x493, 0x494, 0x495
const F_BUF, F_CTL, F_TPL, F_AUTO, F_STAT, F_SEQ, F_EXP, F_TXSEQ, F_TAGV, F_TAGN =
    0x496, 0x497, 0x498, 0x499, 0x49a, 0x49b, 0x49c, 0x49d, 0x49e, 0x49f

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

# ------------------------------------------------------------------------------------------- FIX (host side)
const SOH = 0x01
"""A FIX message: BeginString, BodyLength and CheckSum computed here (independently of the chip)."""
function fix_build(fields::Vector{Pair{Int,String}}; begin_string="FIX.4.4", blen_override=nothing, ck_delta=0)
    body = reduce(vcat, [Vector{UInt8}("$(t)=$(v)") for (t, v) in fields] .|> x -> vcat(x, SOH))
    bl = blen_override === nothing ? length(body) : blen_override
    head = vcat(Vector{UInt8}("8=$(begin_string)"), SOH, Vector{UInt8}("9=$(bl)"), SOH)
    msg = vcat(head, body)
    ck = (sum(Int.(msg)) + ck_delta) % 256
    return vcat(msg, Vector{UInt8}("10=" * lpad(string(ck), 3, '0')), SOH)
end
"""Parse and check a FIX message: (ok, fields) with ok = body length and checksum correct."""
function fix_check(m::Vector{UInt8})
    fs = Pair{Int,String}[]; pos = Int[]
    i = 1
    while i <= length(m)
        j = findnext(==(SOH), m, i); j === nothing && break
        k = findfirst(==(UInt8('=')), m[i:j])
        push!(fs, parse(Int, String(m[i:i+k-2])) => String(m[i+k:j-1])); push!(pos, i)
        i = j + 1
    end
    length(fs) >= 3 && fs[1][1] == 8 && fs[2][1] == 9 && fs[end][1] == 10 || return false, fs
    blen = pos[end] - pos[3]
    ck = sum(Int.(m[1:pos[end]-1])) % 256
    return parse(Int, fs[2][2]) == blen && parse(Int, fs[end][2]) == ck && fs[end][2] == lpad(string(ck), 3, '0'), fs
end

cop_wait!(sim, reg, mask; maxc=400_000) = run_until!(s -> (s.s.cop.fst == 0x00 && s.s.cop.hst == 0x00), sim, maxc)

@testset "coprocessors" begin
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

    @testset "HE: n = 511 over all four quarters, noise sigma = 2^19.5 (the 128-bit regime), t = 16" begin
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

    tpl_hb(echo) = vcat(Vector{UInt8}("8=FIX.4.4"), SOH, Vector{UInt8}("9=00000"), SOH, Vector{UInt8}("35=0"), SOH,
                        Vector{UInt8}("49=PWEAVE"), SOH, Vector{UInt8}("56=BROKER"), SOH,
                        Vector{UInt8}("34=00000000"), SOH, Vector{UInt8}("52=20261215-12:00:00.000"), SOH,
                        echo ? Vector{UInt8}("112=") : UInt8[])
    parse_buf!(sim, msg; tag=38) = begin
        hwrite!(sim, 0x300, cw4(msg))
        hwrite!(sim, F_BUF, UInt32[0x300 | (UInt32(length(msg)) << 16)])
        hwrite!(sim, F_CTL, UInt32[(UInt32(1) << 31) | tag])
        @test cop_wait!(sim, 0, 0)
        st = hread!(sim, F_STAT)[1]
        (st=st, seq=hread!(sim, F_SEQ)[1], exp=hread!(sim, F_EXP)[1], tagv=hread!(sim, F_TAGV)[1],
         tagn=hread!(sim, F_TAGN)[1])
    end

    @testset "FIX parse: NewOrderSingle, checks, sequence numbers, a numeric tag" begin
        sim = PWSim(); run!(sim, 8)
        hwrite!(sim, F_EXP, UInt32[7])
        nos(seq; kw...) = fix_build([35 => "D", 49 => "BUYSIDE", 56 => "PWEAVE", 34 => string(seq),
                                     52 => "20261215-12:00:01.250", 11 => "ORD-0001", 55 => "ACME", 54 => "1",
                                     38 => "1500", 40 => "2", 44 => "101.25", 60 => "20261215-12:00:01"]; kw...)
        m = nos(7)
        @test fix_check(m)[1]
        r = parse_buf!(sim, m)
        @test r.st & 0x3f == 0x3e                                # done, complete, body length, checksum, seq ok
        @test (r.st >> 16) == UInt32('D') && r.seq == 7 && r.exp == 8
        @test r.tagn == 1500 && (r.tagv >> 16) & 0xff == 4
        @test m[(r.tagv & 0xfff)+1:(r.tagv & 0xfff)+4] == Vector{UInt8}("1500")
        r = parse_buf!(sim, nos(10))                             # a gap: flagged, expected number kept
        @test r.st & 0xfe == 0x5e && r.exp == 8
        r = parse_buf!(sim, nos(3))                              # too low (a possible duplicate)
        @test r.st & 0xfe == 0x9e && r.exp == 8
        r = parse_buf!(sim, nos(8; ck_delta=1))                  # bad checksum
        @test r.st & 0x1c == 0x0c && r.exp == 8
        r = parse_buf!(sim, nos(8; blen_override=150))           # bad body length
        @test r.st & 0x1c == 0x14 && r.exp == 8
        r = parse_buf!(sim, fix_build([35 => "AE", 34 => "8", 571 => "TR1"]); tag=571)  # two-character MsgType
        @test (r.st >> 16) == 0x4145 && r.st & 0x20 != 0 && r.exp == 9 && (r.tagv >> 16) & 0xff == 3
    end

    @testset "FIX finalize: BodyLength, MsgSeqNum and CheckSum filled in" begin
        sim = PWSim(); run!(sim, 8)
        t = tpl_hb(false)
        hwrite!(sim, 0x200, cw4(t))
        hwrite!(sim, F_TXSEQ, UInt32[0x00001299])                # BCD
        hwrite!(sim, F_TPL, UInt32[0x200 | (UInt32(length(t)) << 16)])
        for k in 1:2
            hwrite!(sim, F_CTL, UInt32[UInt32(1) << 30])
            @test cop_wait!(sim, 0, 0)
            out = cb4(hread!(sim, 0x200, cld(length(t) + 7, 4)))[1:length(t)+7]
            ok, fs = fix_check(out)
            @test ok
            @test Dict(fs)[34] == (k == 1 ? "00001299" : "00001300") && Dict(fs)[35] == "0"
            @test length(Dict(fs)[9]) == 5
        end
        @test hread!(sim, F_TXSEQ)[1] == 0x00001301
    end

    @testset "FIX auto-reply on the lane: TestRequest in, Heartbeat with the TestReqID out" begin
        sim = PWSim(); run!(sim, 8)
        P = 8                                                    # clocks per bit, NRZ
        mode = 0x0 | (UInt32(P - 1) << 16) | (UInt32(P) << 24)   # NRZ, sample P half-clocks after an edge
        hwrite!(sim, L_MODE, UInt32[mode, 10 | (11 << 5) | (17 << 16)])  # TX on uo2, RX on ui1
        hwrite!(sim, L_SYNC, UInt32[0xd5000000, 0xff000000, UInt32(200) << 16])
        t = tpl_hb(true)
        hwrite!(sim, 0x200, cw4(t))
        hwrite!(sim, F_TPL, UInt32[0x200 | (UInt32(length(t)) << 16), 0x31])   # FAUTO = "1" (TestRequest)
        hwrite!(sim, F_EXP, UInt32[1])
        hwrite!(sim, F_BUF, UInt32[0x300])
        hwrite!(sim, F_CTL, UInt32[112 | (1 << 16) | (1 << 17) | (1 << 18)])
        hwrite!(sim, L_RX, UInt32[(UInt32(1) << 31) | (UInt32(0x400) << 16) | 0x300])
        tr = fix_build([35 => "1", 49 => "BROKER", 56 => "PWEAVE", 34 => "1", 52 => "20261215-12:00:05.000",
                        112 => "TEST-42"])
        bits = Bool[]
        for b in vcat(UInt8[0x55, 0x55, 0xd5], tr), k in 0:7
            push!(bits, (b >> k) & 1 == 1)
        end
        # the peer: NRZ bits on ui1, then idle low; the line watcher records the lane's TX pin
        k0 = sim.cyc + 50
        tx = Bool[]; txon = Ref(false)
        push!(sim.peers, s -> begin
            k = (s.cyc - k0) ÷ P + 1
            drive_ui!(s, 17, 1 <= k <= length(bits) ? bits[k] : false)
            act = s.s.loom.tst == 0x02
            if act || txon[]
                txon[] = act; act && push!(tx, pin_level(s, 10))
            end
        end)
        run!(sim, 50 + P * length(bits) + 2000 + P * 8 * (length(t) + 30))
        st = hread!(sim, F_STAT)[1]
        @test st & 0x23e == 0x23e                                # parsed, all good, reply sent
        @test hread!(sim, F_EXP)[1] == 2
        rb = UInt8[]                                             # decode the reply (bit k in clocks [kP, (k+1)P))
        for j in 0:(length(tx) ÷ (8P))-1
            push!(rb, sum(UInt8(tx[(8j + k) * P + P ÷ 2 + 1]) << k for k in 0:7))
        end
        ok, fs = fix_check(rb)
        @test ok
        d = Dict(fs)
        @test d[35] == "0" && d[112] == "TEST-42" && d[34] == "00000001" && fs[end-1][1] == 112
    end
end
