# Shared set-up of the property files: JuliaXLS.Formal (stand-alone, no package environment needed), the golden
# model, and small helpers to compare a property model with the golden model.
#
# JULIAXLS: a checkout of JuliaXLS (default ~/GITHUB/bsc_julia). PW_LEAN=0: engine verdicts only.
const JULIAXLS_DIR = get(ENV, "JULIAXLS", joinpath(homedir(), "GITHUB", "bsc_julia"))
isdefined(Main, :Formal) || include(joinpath(JULIAXLS_DIR, "src", "formal", "Formal.jl"))
using .Formal
isdefined(Main, :pw_step) || include(joinpath(@__DIR__, "..", "..", "jx", "pw_core.jl"))

const PW_LEAN = get(ENV, "PW_LEAN", "1") == "1"
const PW_LEAN_DIR = joinpath(@__DIR__, "build")

"Pack named register values into the model's state word."
packs(sys::System, vals::Pair...) = reduce(|, (UInt64(v) << f.off for (n, v) in vals for f in sys.states if f.name === n); init=UInt64(0))
"Pack named input values into the model's input word."
packi(sys::System, vals::Pair...) = reduce(|, (UInt64(v) << f.off for (n, v) in vals for f in sys.inputs if f.name === n); init=UInt64(0))
"Value of register `name` in a state word."
function field(sys::System, word::UInt64, name::Symbol)
    for f in sys.states
        f.name === name && return Int((word >> f.off) & Formal.wmask(f.w))
    end
    error("no register $name")
end
"Number of an enumeration value."
ev(sys::System, name::Symbol) = Int(sys.consts[name].val)
"The model's next-state function and one of its defines, as plain functions of (state word, input word)."
model_next(sys::System) = (c = Formal.compiled(sys); (s, i) -> Base.invokelatest(c.next, s, i)::UInt64)
model_def(sys::System, name::Symbol) = (f = Formal._fn2(Formal.jl(sys.defs[name])); (s, i) -> Base.invokelatest(f, s, i)::UInt64)
model_ok(sys::System) = (c = Formal.compiled(sys); (s, i) -> Base.invokelatest(c.asm, s, i)::Bool)

"""
Check `sys` and compare with the expectation: every property is proved except those in `refuted`.
Returns true when the verdicts match and (with Lean) every verdict was certified.
"""
function run_props(title::AbstractString, sys::System; refuted=String[], lean::Bool=PW_LEAN, traces::Bool=false, kw...)
    r = check(sys; lean=lean, lean_dir=joinpath(PW_LEAN_DIR, replace(title, r"[^A-Za-z0-9]+" => "_")), kw...)
    println("==== ", title, " ====")
    report(r; traces=traces)
    bad = String[]
    for v in r
        want = v.name in refuted ? :refuted : :proved
        v.status === want || push!(bad, "$(v.name): $(v.status), expected $want")
        lean && !(v.lean in (:proved, :skipped)) && push!(bad, "$(v.name): Lean $(v.lean)")
    end
    foreach(b -> println("  MISMATCH ", b), bad)
    isempty(bad)
end
