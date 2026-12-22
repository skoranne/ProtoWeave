# ProtoWeave on SKY130 with the JuliaXLS + Physical flow (internal test chip; the Tiny Tapeout submission is the IHP
# build in src/, hardened by LibreLane):
#   SRAM compiler macro -> native synthesis + LSyn (CEC-proved) -> floorplan at 60 % utilisation -> PDN -> macro +
#   cell placement -> CTS -> routing -> DRC / LVS / STA, all in Julia (PhysicalImplementation).
#
#   julia -t auto --project=<JuliaXLS> sky130/run_sky130.jl [period_ns] [out_dir]
# sky130/run_flow.sh wraps this for a from-scratch, logged run (SRAM regenerated, GDS + OASIS written, summary printed).
# Env: SKY_SRAM_DIR (sky130/sram: where the SRAM macro views are written), SKY_SRAM_REGEN=1 (run the SRAM compiler even
#      if the views exist, bypassing its store), SKY_STREAM (oas,gds: layout formats of the final DEF; empty: none),
#      SKY_UTIL_BASIS (final | netlist), SKY_ROUTE_FB=N (rounds of route-driven placement: the router's global route steers legalization and detailed
#      placement, route_feedback.jl), SKY_UTIL (0.60), SKY_SYNTH (auto: native + LSyn, Yosys fallback | native | yosys), any BLOCK_* knob of
#      examples/physical/run_block_flow.jl that maps to BlockFlowConfig below.
using JuliaXLS
using JuliaXLS.PhysicalImplementation
using Printf

const HERE = @__DIR__
const JXLS = dirname(dirname(pathof(JuliaXLS)))
const SRAM = abspath(get(ENV, "SKY_SRAM_DIR", joinpath(HERE, "sram")))
const MACRO = "jx_sram_1024x32"

# 1024 x 32, single port, one write-mask bit (OpenRAM-style ports). SKY_SRAM_REGEN=1 runs the compiler itself
# (cache = false) instead of taking existing views or the compiler's store.
function sram!()
    regen = get(ENV, "SKY_SRAM_REGEN", "0") == "1"
    isfile(joinpath(SRAM, MACRO * ".lef")) && !regen && return
    include(joinpath(JXLS, "src", "sram", "Sky130SRAMCompiler.jl"))
    C = Base.invokelatest(getfield, Main, :Sky130SRAMCompiler)
    sym(name) = Base.invokelatest(getfield, C, name)        # the module was loaded after this function was compiled
    t = @elapsed a = Base.invokelatest(sym(:compile_sram), Base.invokelatest(sym(:SRAMSpec), MACRO, 32, 1024, 32, :sp),
                                       SRAM; cache = !regen)
    @printf("SRAM %s (%s, %.1f s) -> %s\n", MACRO, regen ? "generated" : "generated or from the store", t, SRAM)
    println("SRAM ", MACRO, ": ", a)
end

# SKY_PLACER=analytic (default) | eplace: electrostatic global placement + Abacus + full detailed placement, with
# SKY_ROUTABILITY=1 (congestion + pin-escape feedback -> cell inflation) and SKY_PIN_PAD=N (an extra site left of
# cells with >= N signal pins)
function placer_cfg()
    alg = Symbol(get(ENV, "SKY_PLACER", "analytic"))
    ep = alg === :eplace
    StdCellPlacerConfig(algorithm = alg, legalizer = ep ? :abacus : :legacy, detailed = ep ? :full : :legacy,
                        eplace = EPlaceConfig(routability = get(ENV, "SKY_ROUTABILITY", "0") == "1"),
                        padding = CellPaddingConfig(base_pad_right = 1, hfns_extra_sites = 2,
                                                    pin_pad_pins = parse(Int, get(ENV, "SKY_PIN_PAD", "0"))))
end

function main(args)
    period = length(args) >= 1 ? parse(Float64, args[1]) : 25.0
    out = abspath(length(args) >= 2 ? args[2] : joinpath(HERE, "out"))
    mkpath(out)
    sram!()
    tech = load_tech_spec(joinpath(JXLS, "tech", "sky130_tech.json"))
    top = "tt_um_jxls_protoweave"
    rtl = [joinpath(HERE, "project_sky130.v"), joinpath(HERE, "..", "src", "pw_core.v")]
    netlist = joinpath(out, top * "_synth.v")
    if !isfile(netlist) || get(ENV, "SKY_RESYNTH", "0") == "1"
        t = @elapsed synthesize_block(rtl, top, tech, netlist; engine = Symbol(get(ENV, "SKY_SYNTH", "auto")),
                                      clock_period_ns = period, blackbox_v = [joinpath(SRAM, MACRO * "_bb.v")],
                                      blackboxes = [MACRO])
        @printf("synthesis: %.0f s -> %s\n", t, netlist)
    end
    # route-driven placement only in a JuliaXLS that has it (route_feedback.jl)
    rfb = hasfield(BlockFlowConfig, :route_feedback_iters) ?
          (; route_feedback_iters = parse(Int, get(ENV, "SKY_ROUTE_FB", "0"))) : (;)
    # SKY_UTIL_BASIS=final (default: target_util of every cell placed before
    # routing: HFNS / CTS buffers, taps, diodes, decaps); the 60 % netlist-basis runs routed at 71-77 % real density
    hasfield(BlockFlowConfig, :util_basis) && (rfb = merge(rfb, (; util_basis = Symbol(get(ENV, "SKY_UTIL_BASIS", "final")))))
    # layout of the final DEF: std cells from the tech GDS, the SRAM from the compiler's GDS
    fmts = String[String(f) for f in split(get(ENV, "SKY_STREAM", "oas,gds"), ','; keepempty = false)]
    hasfield(BlockFlowConfig, :stream_formats) &&
        (rfb = merge(rfb, (; stream_formats = fmts, stream_cell_gds = [joinpath(SRAM, MACRO * ".gds")])))
    cfg = BlockFlowConfig(; out_dir = out, top = top, clock_period_ns = period, clock_ports = ["clk"],
                          extra_lefs = [joinpath(SRAM, MACRO * ".lef")],
                          target_util = parse(Float64, get(ENV, "SKY_UTIL", "0.60")),
                          macro_placer = Symbol(get(ENV, "BLOCK_MACRO_PLACER", "hybrid")),
                          placer = placer_cfg(),
                          lec = get(ENV, "BLOCK_LEC", "0") == "1", rfb...)
    res = run_block_flow(tech, netlist; cfg = cfg)
    println("SKY130_FLOW_DONE design=", res.design, @sprintf(" runtime=%.1fs", res.runtime_s))
    println("report: ", joinpath(out, top * "_flow_report.txt"))
    res
end

if abspath(PROGRAM_FILE) == @__FILE__
    main(ARGS)
end
