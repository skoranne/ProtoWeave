# Independent model of the FIX tag=value wire format for jx/test_fix.jl, written from the FIX 4.4 specification
# (volume 1, "FIX message format and delivery"), not from the ProtoWeave programs:
#   - a message builder: BeginString (8), BodyLength (9), the given fields, CheckSum (10);
#   - a checker: field syntax, the position of 8 / 9 / 35 / 10, BodyLength and CheckSum recomputed;
#   - a scripted counterparty for the session test.
# The byte source that drives the chip is MoldFeed and the line receiver is SoupRx (peers_finance.jl): both are
# transports, they know nothing of FIX.

const FIXP_SOH = 0x01

"""A FIX message. BodyLength counts the bytes after the SOH of field 9 up to and including the SOH before
"10="; CheckSum is the sum of every byte before "10=" modulo 256, written as exactly three digits.
`len_delta` / `ck_delta` make a wrong BodyLength / CheckSum."""
function fixp_build(fields; begin_string="FIX.4.4", len_delta=0, ck_delta=0)
    body = UInt8[]
    for (t, v) in fields
        append!(body, codeunits("$(t)=$(v)")); push!(body, FIXP_SOH)
    end
    m = vcat(collect(codeunits("8=$(begin_string)")), FIXP_SOH,
             collect(codeunits("9=$(length(body) + len_delta)")), FIXP_SOH, body)
    ck = mod(sum(Int, m) + ck_delta, 256)
    return vcat(m, collect(codeunits("10=" * lpad(string(ck), 3, '0'))), FIXP_SOH)
end

"(wellformed, bodylength_ok, checksum_ok, fields): fields are (tag, value) in order."
function fixp_check(m::AbstractVector{UInt8})
    (isempty(m) || m[end] != FIXP_SOH) && return (false, false, false, Tuple{Int,String}[])
    fields = Tuple{Int,String}[]; starts = Int[]; i = 1
    while i <= length(m)
        j = findnext(==(FIXP_SOH), m, i); e = findnext(==(UInt8('=')), m, i)
        (j === nothing || e === nothing || e > j) && return (false, false, false, fields)
        t = tryparse(Int, String(m[i:e-1])); t === nothing && return (false, false, false, fields)
        push!(fields, (t, String(m[e+1:j-1]))); push!(starts, i); i = j + 1
    end
    wf = length(fields) >= 4 && fields[1][1] == 8 && fields[2][1] == 9 && fields[3][1] == 35 && fields[end][1] == 10 &&
         length(fields[end][2]) == 3
    wf || return (false, false, false, fields)
    blen = starts[end] - starts[3]
    ck = mod(sum(Int, m[1:starts[end]-1]), 256)
    return (true, tryparse(Int, fields[2][2]) == blen, tryparse(Int, fields[end][2]) == ck, fields)
end
fixp_get(fields, tag) = (k = findfirst(f -> f[1] == tag, fields); k === nothing ? nothing : fields[k][2])
