# Where the pin-mask shifters come from, and what a shifter-free rotated mask costs.
#   julia --project=<JuliaXLS> jx/why_shifter.jl [outdir]
#
# For each kernel this prints:
#   1. the shift intrinsics in Julia's own typed IR (what the source asked for);
#   2. the shll / shrl nodes in the XLS IR that JuliaCompiler emits, and after XLS opt_main;
#   3. the cell count and area of the Verilog from codegen_main, synthesised by Yosys + ABC (generic gates).
# If the shifters are already in (1), the source wrote them and XLS only kept them; if (1) has none and (2) has
# some, the compiler inferred them.
using JuliaXLS, InteractiveUtils
const JC = JuliaXLS.JuliaCompiler
include(joinpath(@__DIR__, "pw_core.jl"))

const OUT = abspath(length(ARGS) > 0 ? ARGS[1] : mktempdir())
mkpath(OUT)

# the pin-write mask as written in pw_step (count <= 16 there; up to 7 for side-set)
k_mask_rot(n::UInt8, b::UInt8) = rotl32(mask32(n), b)
# the thermometer mask alone, and a rotate of arbitrary data, for reference
k_mask(n::UInt8) = mask32(n)
k_rot(x::UInt32, b::UInt8) = rotl32(x, b)
# shifter-free: the same function from comparators (rotmask32 in pw_core.jl)
k_mask_free(n::UInt8, b::UInt8) = rotmask32(n, b)

const KERNELS = [("rotl32(mask32(n), b)  [pw_step today]", k_mask_rot, (UInt8, UInt8)),
                 ("mask32(n)", k_mask, (UInt8,)),
                 ("rotl32(x, b)", k_rot, (UInt32, UInt8)),
                 ("rotmask32(n, b)  [shifter-free]", k_mask_free, (UInt8, UInt8))]

# 1. shift intrinsics in Julia's optimised typed IR, after inlining (what JuliaCompiler lowers)
function julia_shifts(f, at)
    ci, _ = only(code_typed(f, at; optimize=true))
    c = Dict{Symbol,Int}()
    for st in ci.code
        st isa Expr && st.head == :call || continue
        g = st.args[1]
        g isa GlobalRef && (g = getfield(g.mod, g.name))
        g === Core.Intrinsics.shl_int && (c[:shl_int] = get(c, :shl_int, 0) + 1)
        g === Core.Intrinsics.lshr_int && (c[:lshr_int] = get(c, :lshr_int, 0) + 1)
    end
    c
end

# 2. shifts in XLS IR: variable amount (a real shifter) vs literal amount (wiring)
function ir_shifts(ir::String)
    lits = Set{String}()
    for l in split(ir, '\n')
        m = match(r"^\s*(\S+): \S+ = literal\(", l); m === nothing || push!(lits, m[1])
    end
    v = 0; c = 0
    for l in split(ir, '\n')
        m = match(r"= (shll|shrl|shra)\(([^,]+), ([^,)]+)", l)
        m === nothing && continue
        strip(m[3]) in lits ? (c += 1) : (v += 1)
    end
    (variable=v, constant=c)
end

# 3. Yosys + ABC area on generic gates (NAND2 = 1)
function yosys_area(v::String, top::String)
    ys = joinpath(dirname(v), top * ".ys")
    write(ys, """read_verilog $v
                 synth -flatten -top $top
                 abc -g NAND,NOR,XOR,XNOR,ANDNOT,ORNOT,MUX
                 opt_clean
                 tee -o $(joinpath(dirname(v), top * ".stat")) stat
                 """)
    ok, log = JC._run(`yosys -q -s $ys`, dirname(v))
    ok || return (cells=-1, area=-1.0)
    s = read(joinpath(dirname(v), top * ".stat"), String)
    # area: 2-input gates 1, MUX 2, NOT 0.5 (a rough NAND2-equivalent count)
    w = Dict("NAND" => 1.0, "NOR" => 1.0, "ANDNOT" => 1.0, "ORNOT" => 1.0, "XOR" => 2.0, "XNOR" => 2.0,
             "MUX" => 2.0, "NOT" => 0.5, "AND" => 1.5, "OR" => 1.5)
    cells = 0; area = 0.0
    for m in eachmatch(r"\$_(\w+)_\s+(\d+)", s)
        n = parse(Int, m[2]); cells += n; area += get(w, m[1], 1.0) * n
    end
    (cells=cells, area=area)
end

# exhaustive check: rotmask32 == rotl32(mask32) on every count 0..63 and base 0..31
for n in 0x00:0x3f, b in 0x00:0x1f
    rotmask32(n, b) == rotl32(mask32(n), b) || error("rotmask32 mismatch at n=$n b=$b")
    rotmask32(min(n, 0x10), b) == rotl32(mask32(n) & 0x0000ffff, b) || error("write-port mask mismatch at n=$n b=$b")
end
println("rotmask32 == rotl32(mask32(n), b) and the write-port form, for all n in 0:63, b in 0:31\n")

optm = JC._xls_tool("opt_main"); cg = JC._xls_tool("codegen_main")
println("| kernel | Julia shl_int / lshr_int sites (a loop body counts once) | XLS IR variable shifts (emitted -> opt) | cells | area (NAND2) |")
println("|---|---|---|---|---|")
for (i, (label, f, at)) in enumerate(KERNELS)
    js = julia_shifts(f, at)
    name = "k$i"
    d = JC.synthesize(f, at; name=name)
    ir = JC.emit_xls(d); write(joinpath(OUT, name * ".ir"), ir)
    ok, l = JC._run(`$optm $name.ir --output_path=$name.opt.ir`, OUT); ok || error(l)
    opt = read(joinpath(OUT, name * ".opt.ir"), String)
    ok, l = JC._run(`$cg $name.opt.ir --generator=combinational --module_name=$name --use_system_verilog=false
                     --output_verilog_path=$name.v`, OUT); ok || error(l)
    a = yosys_area(joinpath(OUT, name * ".v"), name)
    s0 = ir_shifts(ir); s1 = ir_shifts(opt)
    println("| `", label, "` | ", get(js, :shl_int, 0), " / ", get(js, :lshr_int, 0), " | ",
            s0.variable, " -> ", s1.variable, " | ", a.cells, " | ", round(Int, a.area), " |")
end
println("\nIR and Verilog in ", OUT)
