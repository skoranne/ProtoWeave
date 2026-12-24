# Waveform figures of the radio link (docs/radio/*.svg) from the simulations' raw files.
#   julia --project=<env with JSON> analog/plot_link.jl link <dir of link_cosim.jl> <out dir>
#   julia --project=<env with JSON> analog/plot_link.jl post <dir of post_layout.jl> <out dir>
# Every curve is simulator output. A carrier too dense for the page is drawn as the band between its lowest and
# highest value in each pixel column.
include(joinpath(@__DIR__, "link_cosim.jl"))
const INK, MUTED, GRID, BLUE = "#191919", "#666666", "#e4e4e4", "#257de0"
const W, LEFT, RIGHT, PH, GAP, TOP = 960, 190, 20, 74, 24, 72

struct Panel
    title::String; sub::String
    t::Vector{Float64}; v::Vector{Float64}
    lo::Float64; hi::Float64; unit::String
    ref::Tuple{Float64,String}                      # reference line and its label; NaN: none
end
Panel(a, b, t, v, lo, hi, u; ref=(NaN, "")) = Panel(a, b, t, v, lo, hi, u, ref)

"(time, level) change points -> a step curve up to `tend`."
function steps(ch, tend)
    t, v = Float64[], Float64[]
    for (k, (x, y)) in enumerate(ch); k > 1 && (push!(t, x); push!(v, v[end])); push!(t, x); push!(v, y); end
    push!(t, tend); push!(v, v[end]); return t, v
end

function figure(path, title, note, panels, t0, t1; tlabel="time (us)", scale=1e-3, marks=Tuple{Float64,String}[], nx=10)
    pw = W - LEFT - RIGHT; H = TOP + length(panels) * (PH + GAP) + 46; io = IOBuffer()
    X(t) = LEFT + pw * (t - t0) / (t1 - t0)
    esc(s) = replace(s, "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", '"' => "&quot;")
    txt(x, y, s; size=12, fill=MUTED, anchor="start", weight=400) =
        print(io, "<text x=\"", round(x, digits=1), "\" y=\"", round(y, digits=1), "\" font-size=\"$size\" fill=\"$fill\" text-anchor=\"$anchor\" font-weight=\"$weight\">", esc(s), "</text>\n")
    print(io, "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 $W $H\" width=\"$W\" height=\"$H\" font-family=\"system-ui, sans-serif\" role=\"img\" aria-label=\"", esc(title), "\">\n<rect width=\"$W\" height=\"$H\" fill=\"#ffffff\"/>\n")
    txt(14, 22, title; size=15, fill=INK, weight=600); txt(14, 40, note)
    bot = TOP + length(panels) * (PH + GAP) - GAP
    raw = (t1 - t0) * scale / nx; p10 = 10.0^floor(log10(raw)); st = p10 * [1, 2, 5, 10][findfirst(m -> m * p10 >= raw * 0.999, [1, 2, 5, 10])]
    for x in 0:st:(t1 - t0) * scale + 1e-9
        xp = X(t0 + x / scale)
        print(io, "<line x1=\"", round(xp, digits=1), "\" x2=\"", round(xp, digits=1), "\" y1=\"$TOP\" y2=\"$bot\" stroke=\"$GRID\"/>\n")
        txt(xp, bot + 18, string(round(x, digits=3) == round(Int, x) ? round(Int, x) : round(x, digits=3)); anchor="middle")
    end
    txt(LEFT + pw / 2, bot + 36, tlabel; anchor="middle")
    for (t, s) in marks; txt(X(t), TOP - 5, s; anchor="middle", fill=INK, weight=600); end
    at(p, x) = (i = clamp(searchsortedlast(p.t, x), 1, length(p.t) - 1); dt = p.t[i+1] - p.t[i]; dt > 0 ? p.v[i] + (p.v[i+1] - p.v[i]) * clamp((x - p.t[i]) / dt, 0, 1) : p.v[i+1])
    for (k, p) in enumerate(panels)
        y0 = TOP + (k - 1) * (PH + GAP); Y(v) = y0 + PH * (1 - (v - p.lo) / (p.hi - p.lo))
        txt(14, y0 + 26, p.title; size=13, fill=INK, weight=600)
        for (j, l) in enumerate(split(p.sub, '\n')); txt(14, y0 + 28 + 15j, l; size=11); end
        if !isempty(p.unit)
            txt(LEFT - 6, y0 + 9, @sprintf("%g %s", p.hi, p.unit); size=10, anchor="end"); txt(LEFT - 6, y0 + PH, @sprintf("%g", p.lo); size=10, anchor="end")
        end
        print(io, "<line x1=\"$LEFT\" x2=\"$(W - RIGHT)\" y1=\"$(y0 + PH)\" y2=\"$(y0 + PH)\" stroke=\"#c8c8c8\"/>\n")
        # per pixel column: first, lowest, highest, last value
        sel = searchsortedfirst(p.t, t0):searchsortedlast(p.t, t1); d = IOBuffer(); c = -1; mn = mx = la = 0.0; first_ = true
        flush() = c >= 0 && (for v in (mn, mx, la); print(d, " L", round(LEFT + c / 2, digits=1), " ", round(clamp(Y(v), y0 - 2, y0 + PH), digits=1)); end)
        if length(sel) < 3pw
            for (x, v) in vcat((t0, at(p, t0)), [(p.t[i], p.v[i]) for i in sel], (t1, at(p, t1))); print(d, first_ ? "M" : " L", round(X(x), digits=2), " ", round(clamp(Y(v), y0 - 2, y0 + PH), digits=1)); first_ = false; end
        else
            for i in sel
                q = floor(Int, 2 * (X(p.t[i]) - LEFT)); v = p.v[i]
                first_ && (print(d, "M$LEFT ", round(Y(v), digits=1)); first_ = false)
                q != c ? (flush(); c = q; mn = mx = la = v) : (mn = min(mn, v); mx = max(mx, v); la = v)
            end
            flush()
        end
        print(io, "<path d=\"", String(take!(d)), "\" fill=\"none\" stroke=\"$BLUE\" stroke-width=\"$(length(sel) < 3pw ? 1.6 : 1)\" stroke-linejoin=\"round\"/>\n")
        if !isnan(p.ref[1])
            print(io, "<line x1=\"$LEFT\" x2=\"$(W - RIGHT)\" y1=\"$(round(Y(p.ref[1]), digits=1))\" y2=\"$(round(Y(p.ref[1]), digits=1))\" stroke=\"$INK\" stroke-dasharray=\"5 4\"/>\n")
            s = p.ref[2]; print(io, "<rect x=\"$(W - RIGHT - 6.4length(s) - 6)\" y=\"$(round(Y(p.ref[1]) - 17, digits=1))\" width=\"$(6.4length(s) + 6)\" height=\"14\" fill=\"#ffffff\" fill-opacity=\"0.85\"/>\n")
            txt(W - RIGHT - 3, Y(p.ref[1]) - 6, s; size=11, fill=INK, anchor="end")
        end
    end
    print(io, "</svg>\n"); mkpath(dirname(path)); write(path, String(take!(io))); println(path, "  ", round(filesize(path) / 1024), " kB")
end

function link_figures(dir, out; cn="k1e-03", byte=4)
    a, tune, f, ev, starts = transmit(); t0 = starts[byte]
    got, _, b, _, _, det, _ = receive(dir, cn); got == MSG || error("the link did not decode")
    n, d = readraw(joinpath(dir, "$(cn)_b$byte.raw")); t = 1e9 .* column(n, d, "time") .+ t0
    line = [(e[1], (e[2] || e[3]) ? 0.0 : 1.0) for e in ev]; pushfirst!(line, (0.0, 1.0))
    line = [line[k] for k in eachindex(line) if k == 1 || line[k][2] != line[k-1][2]]
    dl = [(x[1], x[3] ? 1.0 : 0.0) for x in det]; dl = [dl[k] for k in eachindex(dl) if k == 1 || dl[k][2] != dl[k-1][2]]
    te = t0 + 92_000; bit = 1e9 / 115200
    lab = vcat("start", [string((MSG[byte] >> k) & 1) for k in 0:7], "stop")
    marks = [(t0 + LEAD + (k - 0.5) * bit, lab[k]) for k in 1:10]
    rx = 1e3 .* (column(n, d, "v(pad)") .- VTH); amp = maximum(abs, rx[(t .> t0 + 4000) .& (t .< t0 + 8000)])
    lim = 50 * ceil(amp / 50)
    figure(joinpath(out, "link_byte.svg"), "One byte over the air: '$(Char(MSG[byte]))' of \"$(String(copy(MSG)))\", chip A to chip B, no wire",
           "Transistor-level pads and coupled loops (k = 0.001, about 9 cm for 25 mm loops), 115200 baud, 13.6 MHz carrier; ngspice, IHP models.",
           [Panel("Chip A: UART line", "keys the carrier\n(low = carrier on)", steps(line, te)..., -0.05, 1.1, ""),
            Panel("Chip A: pad P", "30 mA output pad", t, column(n, d, "v(padp)"), -0.5, 4.0, "V"),
            Panel("Chip B: input pad", "loop voltage, relative\nto the pad's threshold", t, rx, -lim, lim, "mV"; ref=(0.0, "threshold")),
            Panel("Chip B: input pad out", "what the logic samples", t, column(n, d, "v(p2c)"), 0.0, 1.3, "V"),
            Panel("Chip B: detector", "the line its UART\nprogram reads", steps(dl, te)..., -0.05, 1.1, "")], t0, te; marks=marks)
    z0 = t0 + LEAD - 200; z1 = z0 + 2_400
    figure(joinpath(out, "link_start.svg"), "The carrier starts: first 2.2 us of the start bit",
           "Same simulation, enlarged. The receiving loop rings up over about 1.2 us; its input pad follows once the swing passes the 20 mV bias offset.",
           [Panel("Chip A: UART line", "", steps(line, te)..., -0.05, 1.1, ""),
            Panel("Chip A: pad P", "30 mA output pad", t, column(n, d, "v(padp)"), -0.5, 4.0, "V"),
            Panel("Chip A: loop current", "", t, 1e3 .* column(n, d, "i(vsense)"), -30.0, 30.0, "mA"),
            Panel("Chip B: input pad", "relative to threshold", t, rx, -lim, lim, "mV"; ref=(0.0, "threshold")),
            Panel("Chip B: input pad out", "what the logic samples", t, column(n, d, "v(p2c)"), 0.0, 1.3, "V"),
            Panel("Chip B: detector", "", steps(dl, te)..., -0.05, 1.1, "")], z0, z1)
end

function post_figure(dir, out)
    n, d = readraw(joinpath(dir, "post_tt.raw")); t = 1e9 .* column(n, d, "time"); c(x) = column(n, d, x)
    # TUNE from the netlist's title line, the cells from its instance lines
    sp = readlines(joinpath(dir, "post_tt.spice"))
    tune = match(r"TUNE (\d+)", sp[1])[1]; ncell = count(l -> startswith(l, "X") || startswith(l, "x"), sp)
    figure(joinpath(out, "post_layout_start.svg"), "After layout: the ring and its gates as transistors with the extracted wires",
           "Typical corner, TUNE $tune, routed RC of the $ncell cells between the ring and the two pads. The key is on for 1 us; the ring runs all the time.",
           [Panel("Key", "", t, c("v(key)"), 0.0, 1.3, "V"), Panel("Ring oscillator", "osc.obuf output", t, c("v(ro)"), 0.0, 1.3, "V"),
            Panel("uio_out[0] (P)", "to the pad", t, c("v(p_out)"), 0.0, 1.3, "V"), Panel("uio_out[1] (N)", "the complement", t, c("v(n_out)"), 0.0, 1.3, "V")],
           250.0, 1550.0; tlabel="time (ns)", scale=1.0, nx=13)
end
ARGS[1] == "link" ? link_figures(ARGS[2], ARGS[3]) : ARGS[1] == "post" ? post_figure(ARGS[2], ARGS[3]) : error("link | post")
