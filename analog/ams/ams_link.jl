# Mixed-signal behavioural simulation of the radio link: the RTL of two chips and Verilog-A models of the pads, the
# two loops and the noise, in one simulation. The first of three stages: this one settles the protocol, then
# analog/link_cosim.jl replaces the models by the PDK's transistors, then the on-chip path by the extracted layout.
#
#   julia --project=<env with JSON> analog/ams/ams_link.jl gen <dir>       # host streams, netlists, run.sh
#   bash <dir>/run.sh                                                      # openvaf, iverilog, ngspice (container)
#   julia --project=<env with JSON> analog/ams/ams_link.jl check <dir>     # what chip B's host read over SPI
#
# No open-source simulator in the tool image takes full Verilog-AMS; ngspice runs the Verilog half in Icarus Verilog
# (d_cosim) and the Verilog-A half as OSDI models compiled by OpenVAF, with bridges between them.
include(joinpath(@__DIR__, "..", "link_cosim.jl"))

const AMS_CASES = [("ams_k1e-03", 1e-3, 0.020), ("ams_k1e-04", 1e-4, 0.020)]      # name, coupling, bias below threshold
const TSEND, TGAP = 1.3e6, 1.4e5                                                     # ns: first byte, byte to byte
const TUNES = (77, 42)                                                              # what rf_tune! finds for these rings

"Host pins {CS_n, SCK, MOSI} of every clock while `f(sim)` runs on a fresh chip."
function host_stream(f)
    sim = PWSim(); out = UInt8[]; push!(sim.peers, s -> push!(out, s.ui >> 5)); run!(sim, 8); f(sim); return out
end
function setup!(sim, tune)
    hwrite!(sim, RF_TUNE, [tune])
    rf_link!(sim; f=13.56, p=0, n=1, key=8, rx=8, v=1, wexp=1, filt=true)
    load!(sim, uart_prog("uart_tx"), 0); load!(sim, uart_prog("uart_rx", ".define RX ui0" => ".define RX v1"), 1)
end
until!(sim, t) = (sim.t < t || error("the host is late: $(sim.t) ns"); while sim.t < t; cycle!(sim); end)

function gen_ams(dir)
    mkpath(dir); root = abspath(joinpath(@__DIR__, "..", ".."))
    ha = host_stream(sim -> (setup!(sim, TUNES[1]); for (i, b) in enumerate(MSG); until!(sim, TSEND + (i - 1) * TGAP); hpush!(sim, 0, [UInt32(b)]); end))
    hb = host_stream(sim -> (setup!(sim, TUNES[2]); for i in eachindex(MSG); until!(sim, TSEND + (i - 1) * TGAP + 115_000); hread!(sim, sm_addr(1, R_RX), 1; inc=false); end;
                             hread!(sim, G_PINOUT)))
    for (n, h) in (("a", ha), ("b", hb)); write(joinpath(dir, "host_$n.mem"), join((string(x, base=2, pad=3) for x in h), '\n') * "\n"); end
    tstop = TSEND + length(MSG) * TGAP + 40_000
    for f in ("two_chips.v", "pw_ro_var.v", "pad_out.va", "pad_in.va", "loops.va"); cp(joinpath(@__DIR__, f), joinpath(dir, f); force=true); end
    for f in ("src/project.v", "src/pw_core.v", "test/sram_model/RM_IHPSG13_1P_1024x32_c2_bm_bist.v", "test/sram_model/RM_IHPSG13_1P_core_behavioral_bm_bist.v")
        cp(joinpath(root, f), joinpath(dir, basename(f)); force=true)
    end
    for (nm, k, off) in AMS_CASES
        f = 13.56e6; sub = joinpath(dir, nm); mkpath(sub)
        write(joinpath(sub, "link.spice"), """
        * ProtoWeave radio link, mixed signal: $nm (coupling $k, input biased $(1000off) mV below its threshold)
        .model po pw_pad_out
        .model pi pw_pad_in
        .model lo pw_loops k=$k l=$L_LOOP r=$(rloss(f))
        .model todig adc_bridge(in_low=0.55 in_high=0.65)
        .model toana dac_bridge(out_low=0 out_high=$VDD t_rise=50p t_fall=50p)
        .model chips d_cosim(simulation="ivlng" sim_args=["two_chips.vvp"])
        vio vio 0 3.3
        achips [rxd] [pad nad] null chips
        abr [pad nad] [pa na] toana
        abi [q] [rxd] todig
        npa pa padp vio 0 po
        npn na padn vio 0 po
        cbp padp 0 $C_BOARD
        cbn padn 0 $C_BOARD
        rser padp t1 100
        cres t3 padn $(cres(f))
        nlp t1 t3 rxa nb lo
        crx rxa nb $(cres(f) - C_BOARD - 1e-12)
        cbr rxa 0 $C_BOARD
        vb nbq 0 $(VTH - off)
        vnoise nb nbq dc 0 trnoise($NOISE 10n 0 0)
        npi rxa q vio 0 pi
        rq q 0 1meg
        .option method=gear reltol=2e-3 abstol=1e-10 vntol=1e-5 itl4=100
        .save v(pa) v(padp) v(rxa) v(q)
        .tran 1.8n $(tstop)n $(TSEND - 10_000)n 1.8n
        .end
        """)
    end
    write(joinpath(dir, "run.sh"), """
    #!/bin/bash
    # in the IIC-OSIC-TOOLS container
    cd "\$(dirname "\$0")"; export PATH=/foss/tools/bin:/foss/tools/ngspice/bin:/foss/tools/iverilog/bin:\$PATH
    export LD_LIBRARY_PATH=/foss/tools/iverilog/lib:\$LD_LIBRARY_PATH
    for m in pad_out pad_in loops; do openvaf-r \$m.va -o \$m.osdi || exit 1; done
    iverilog -g2012 -DSIM -DFUNCTIONAL -DNA=$(length(ha)) -DNB=$(length(hb)) -s two_chips -o two_chips.vvp two_chips.v pw_ro_var.v project.v pw_core.v RM_*.v || exit 1
    for c in $(join(first.(AMS_CASES), ' ')); do (
      cd \$c; cp ../two_chips.vvp ../host_*.mem .
      printf 'set num_threads=1\\nosdi ../pad_out.osdi\\nosdi ../pad_in.osdi\\nosdi ../loops.osdi\\n' > .spiceinit
      ngspice -b -r link.raw link.spice > link.log 2>&1; echo "\$c: exit \$?"; grep -i 'abort\\|too small\\|error' link.log | head -5 ) & done; wait
    """)
    println("host streams: ", length(ha), " and ", length(hb), " clocks; ", tstop / 1e6, " ms")
end

function check_ams(dir)
    ok = true
    for (nm, k, _) in AMS_CASES
        fr = [l for l in eachline(joinpath(dir, nm, "miso_b.txt")) if length(l) >= 64]       # the reads: command, 3 bytes, data
        words = [parse(UInt32, replace(l[33:64], r"[xz]" => "0"), base=2) for l in fr]
        got = [UInt8((w & 0xffff) >> 8) for w in words[end-length(MSG):end-1] if (w >> 16) & 7 != 0]
        want = k < 5e-4 ? UInt8[] : collect(MSG); good = got == want; ok &= good
        println(nm, ": chip B's host read ", repr(String(copy(got))), good ? "  as expected" : "  NOT as expected")
    end
    return ok
end

if abspath(PROGRAM_FILE) == @__FILE__
    ARGS[1] == "gen" ? gen_ams(ARGS[2]) : ARGS[1] == "check" ? exit(check_ams(ARGS[2]) ? 0 : 1) : error("gen | check")
end
