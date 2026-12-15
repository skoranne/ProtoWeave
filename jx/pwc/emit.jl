# Small helpers for writing .pws text.

"""A program under construction: header directives + body lines."""
mutable struct Pws
    name::String
    head::Vector{String}
    body::Vector{String}
end
Pws(name, comment="") = Pws(name, isempty(comment) ? String[] : ["; " * l for l in split(comment, '\n')], String[])
hd!(p::Pws, s...) = (push!(p.head, join(s)); p)
op!(p::Pws, s...) = (push!(p.body, "    " * join(s)); p)
label!(p::Pws, l) = (push!(p.body, "$l:"); p)
raw!(p::Pws, s) = (push!(p.body, s); p)
text(p::Pws) = join(vcat(p.head, [".program $(p.name)"], p.body), "\n") * "\n"

"`[d]` delay suffix; d must be 0..31."
function dly(d::Integer)
    0 <= d <= 31 || error("internal: delay $d out of range")
    return d == 0 ? "" : " [$d]"
end

"Read a program from programs/, replacing `.define NAME ...` values and the `.clkdiv` line."
function template(file::AbstractString; defines=Dict{String,Any}(), clkdiv=nothing, name=nothing)
    t = read(joinpath(PROGRAMS, file), String)
    lines = split(t, '\n')
    seen = Set{String}()
    for (i, l) in enumerate(lines)
        m = match(r"^\.define\s+(\w+)\s+", l)
        if m !== nothing && haskey(defines, m.captures[1])
            lines[i] = ".define $(m.captures[1]) $(defines[m.captures[1]])"; push!(seen, m.captures[1])
        end
        clkdiv !== nothing && startswith(l, ".clkdiv") && (lines[i] = ".clkdiv $(fmtdiv(clkdiv))")
        name !== nothing && startswith(l, ".program") && (lines[i] = ".program $name")
    end
    for (k, v) in defines
        k in seen || error("template $file has no .define $k")
    end
    return join(lines, "\n")
end
pinmask(ps...) = "0x" * string(reduce(|, (UInt32(1) << p for p in ps); init=UInt32(0)), base=16)
