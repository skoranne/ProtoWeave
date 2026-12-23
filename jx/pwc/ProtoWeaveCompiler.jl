# ProtoWeave protocol compiler (PWC).
#
#   spec (JSON file, Markdown / CSV table, or a Julia Dict)  ->  per-channel state-machine programs (.pws), fast-lane
#   register values, pin / SM allocation, and one chip image: the complete list of host register writes that programs
#   the chip, plus the FIFO formats the host software needs.
#
# A channel is one protocol instance: {"name", "protocol", "sm" (optional), "pins": {role => pin}, params...}.
# Protocols are generator functions registered with `@protocol`; adding one is a few lines (docs/PROTOCOL_COMPILER.md).
module PWC

using JSON

export compile_spec, load_spec, write_outputs, protocols, register_protocol!, Channel, ChipImage, pin_number,
       assemble_text, image_writes, apply_image, sm_of, @protocol, Ctx, Gen,
       # for writing protocol generators:
       param, pin, divider, fmtdiv, Pws, hd!, op!, label!, raw!, text, dly, template, uio_dirs, pinmask

const ROOT = normpath(joinpath(@__DIR__, "..", ".."))
const ASM = joinpath(ROOT, "tools", "pwasm.py")
const PROGRAMS = joinpath(ROOT, "programs")

# ------------------------------------------------------------------------------------------------------------ pins
const PIN_NAMES = merge(Dict("uio$k" => k for k in 0:7), Dict("uo$k" => 8 + k for k in 0:7),
                        Dict("ui$k" => 16 + k for k in 0:7), Dict("v$k" => 24 + k for k in 0:7))
pin_name(p::Integer) = p < 8 ? "uio$p" : p < 16 ? "uo$(p - 8)" : p < 24 ? "ui$(p - 16)" : "v$(p - 24)"
function pin_number(p)
    p isa Integer && return Int(p)
    s = lowercase(strip(string(p)))
    haskey(PIN_NAMES, s) && return PIN_NAMES[s]
    v = tryparse(Int, s)
    v === nothing && error("unknown pin '$p' (use uio0-7, uo0-6, ui0-4, v0-7)")
    return v
end
can_drive(p) = p <= 14 || p >= 24              # uio, uo0-6, virtual (uo7 is the host MISO)
can_read(p) = p <= 20 || p >= 24               # uio, uo (read back), ui0-4, virtual (ui5-7 are the host port)

# --------------------------------------------------------------------------------------------------- spec / channel
"Channel parameters that remember which of them a generator looked at, so that a misspelled one is an error."
struct Params <: AbstractDict{String,Any}
    d::Dict{String,Any}
    seen::Set{String}
end
Params(d::AbstractDict) = Params(Dict{String,Any}(string(k) => v for (k, v) in d), Set{String}())
Base.convert(::Type{Params}, d::AbstractDict) = Params(d)
Base.convert(::Type{Params}, p::Params) = p
Base.getindex(p::Params, k) = (push!(p.seen, string(k)); p.d[k])
Base.haskey(p::Params, k) = (push!(p.seen, string(k)); haskey(p.d, k))
Base.get(p::Params, k, default) = (push!(p.seen, string(k)); get(p.d, k, default))
Base.iterate(p::Params, st...) = iterate(p.d, st...)
Base.length(p::Params) = length(p.d)
Base.copy(p::Params) = Params(copy(p.d), p.seen)                          # a derived channel reports to the same set
Base.merge(p::Params, d::AbstractDict) = Params(merge(p.d, d), p.seen)
Base.merge(d::Dict{String,Any}, p::Params) = Params(merge(d, p.d), p.seen)

struct Channel
    name::String
    protocol::String
    sm::Vector{Int}                # requested SMs for the channel's programs, in order (may be empty)
    pins::Dict{String,Int}
    params::Params
end

"""What a protocol generator returns: SM programs, lane registers, buffers, host-side formats, notes."""
Base.@kwdef mutable struct Gen
    programs::Vector{Any} = Any[]          # (role, pws_text, sm_or_nothing)
    lane::Dict{String,UInt32} = Dict{String,UInt32}()
    reserve_quarters::Vector{Int} = Int[]  # SM quarters used as lane buffers (those SMs stay stopped)
    fifo::Dict{String,Any} = Dict{String,Any}()   # host-side formats, per role
    rates::Vector{Any} = Any[]             # (what, requested, achieved, error %)
    notes::Vector{String} = String[]
    host_writes::Vector{Any} = Any[]       # extra (addr, words) after loading
end

struct Ctx
    clock_hz::Float64
    ch::Channel
end
param(c::Ctx, k, default) = get(c.ch.params, k, default)
function param(c::Ctx, k)
    haskey(c.ch.params, k) || error("channel '$(c.ch.name)' ($(c.ch.protocol)): missing parameter '$k'")
    return c.ch.params[k]
end
function pin(c::Ctx, role; out=false)
    haskey(c.ch.pins, role) || error("channel '$(c.ch.name)': missing pin '$role'")
    p = c.ch.pins[role]
    out && !can_drive(p) && error("channel '$(c.ch.name)': pin $role = $(pin_name(p)) cannot be driven")
    !out && !can_read(p) && error("channel '$(c.ch.name)': pin $role = $(pin_name(p)) cannot be read")
    return p
end

"""Clock divider for `ticks` state-machine ticks per unit at `rate` units/s: SM tick = 4 * clkdiv clocks (barrel)."""
function divider(c::Ctx, what, rate, ticks; tol=2.0, min=1.0)
    d = c.clock_hz / (4 * ticks * rate)
    d < min && error("channel '$(c.ch.name)': $what $(rate) needs clkdiv $(round(d, digits=3)) < $min " *
                     "(at most $(round(c.clock_hz / (4 * ticks * min), sigdigits=4)) at $(c.clock_hz / 1e6) MHz)")
    d >= 65536 && error("channel '$(c.ch.name)': $what $(rate) is too slow for the divider")
    q = round(d * 256) / 256
    actual = c.clock_hz / (4 * ticks * q)
    err = 100 * (actual - rate) / rate
    abs(err) > tol && error("channel '$(c.ch.name)': $what $rate -> $(round(actual, sigdigits=6)) ($(round(err, digits=2)) %)")
    return q, actual, err
end
fmtdiv(q) = string(round(q, digits=6))

# ------------------------------------------------------------------------------------------------ protocol registry
const REGISTRY = Dict{String,Any}()
const DOCS = Dict{String,String}()
"""register_protocol!(name, doc, f): f(ctx::Ctx) -> Gen."""
register_protocol!(name::AbstractString, doc::AbstractString, f) = (REGISTRY[name] = f; DOCS[name] = doc; f)
"""@protocol "name" "doc" function (c::Ctx) ... end"""
macro protocol(name, doc, fdef)
    quote
        register_protocol!($(esc(name)), $(esc(doc)), $(esc(fdef)))
    end
end
protocols() = sort(collect(keys(REGISTRY)))


# --------------------------------------------------------------------------------------------------- assembler
"""Assemble .pws text with tools/pwasm.py; returns the parsed JSON (words, regs, globals, listing)."""
function assemble_text(text::AbstractString; name="prog")
    src = tempname() * ".pws"; out = tempname() * ".json"
    write(src, text)
    err = Pipe()
    proc = run(pipeline(ignorestatus(`python3 $ASM $src -o $out`); stderr=err); wait=false)
    close(err.in)
    msg = read(err, String); wait(proc)
    success(proc) || error("assembler: $msg\n--- $name ---\n$text")
    p = JSON.parsefile(out)
    rm(src); rm(out)
    return p
end

# ---------------------------------------------------------------------------------------------------- spec input
"""load_spec(path): a .json file, or a Markdown / CSV table (see docs/PROTOCOL_COMPILER.md)."""
function load_spec(path::AbstractString)
    endswith(lowercase(path), ".json") && return JSON.parsefile(path)
    return parse_table(read(path, String))
end

function parse_value(s::AbstractString)
    s = strip(s)
    lowercase(s) in ("true", "yes") && return true
    lowercase(s) in ("false", "no") && return false
    startswith(s, "0x") && (v = tryparse(Int, s); v !== nothing) && return v
    v = tryparse(Int, s); v !== nothing && return v
    m = match(r"^([0-9.]+)\s*([kKmM]?)(hz|Hz|baud|bps|b/s)?$", s)
    if m !== nothing && tryparse(Float64, m.captures[1]) !== nothing
        f = parse(Float64, m.captures[1]) * (m.captures[2] in ("k", "K") ? 1e3 : m.captures[2] in ("m", "M") ? 1e6 : 1.0)
        return isinteger(f) ? Int(f) : f
    end
    v = tryparse(Float64, s); v !== nothing && return v
    return String(s)
end

"""
Table format (Markdown `| a | b |` rows or CSV), one channel per row, columns:
    name | protocol | sm | pins | params
`pins` and `params` are `key=value` lists separated by spaces or `;`. Chip-wide settings go on lines
`clock_hz = 50M` before the table. Lines starting with `#` (outside the table) are comments.
"""
function parse_table(text::AbstractString)
    spec = Dict{String,Any}("channels" => Any[])
    header = nothing
    for raw in split(text, '\n')
        line = strip(raw)
        (isempty(line) || startswith(line, "#") || startswith(line, ">")) && continue
        if !occursin('|', line) && !occursin(',', line)
            m = match(r"^`?([A-Za-z_]+)\s*[=:]\s*([^`]+)`?$", line)
            m !== nothing && (spec[m.captures[1]] = parse_value(m.captures[2]))
            continue
        end
        cells = occursin('|', line) ? [strip(c) for c in split(strip(line, '|'), '|')] : [strip(c) for c in split(line, ',')]
        all(c -> occursin(r"^:?-+:?$", c) || isempty(c), cells) && continue      # Markdown separator
        if header === nothing
            header = lowercase.(cells); continue
        end
        row = Dict(zip(header, cells))
        kv = Dict{String,Any}()
        for part in split(get(row, "params", ""), r"[;\s]+"; keepempty=false)
            k, v = split(part, '='; limit=2)
            kv[strip(k)] = parse_value(v)
        end
        ch = Dict{String,Any}("name" => row["name"], "protocol" => get(row, "protocol", ""))
        sm = get(row, "sm", ""); isempty(sm) || sm == "-" || (ch["sm"] = sm)
        pins = Dict{String,Any}()
        for part in split(get(row, "pins", ""), r"[;\s]+"; keepempty=false)
            k, v = split(part, '='; limit=2); pins[strip(k)] = strip(v)
        end
        ch["pins"] = pins
        merge!(ch, kv)
        push!(spec["channels"], ch)
    end
    return spec
end

function to_channel(d::AbstractDict)
    reserved = ("name", "protocol", "sm", "pins")
    pins = Dict{String,Int}(string(k) => pin_number(v) for (k, v) in get(d, "pins", Dict()))
    params = Dict{String,Any}(string(k) => v for (k, v) in d if !(string(k) in reserved))
    sm = get(d, "sm", Int[])
    sm = sm isa AbstractVector ? Int.(sm) : sm isa AbstractString ? parse.(Int, split(sm, r"[ ;/]+"; keepempty=false)) : [Int(sm)]
    return Channel(string(d["name"]), string(d["protocol"]), sm, pins, params)
end

# ------------------------------------------------------------------------------------------------------- image
Base.@kwdef mutable struct ChipImage
    clock_hz::Float64
    programs::Vector{Any} = Any[]      # Dict: channel, role, sm, name, words, regs, globals, pws, listing
    lane::Dict{String,UInt32} = Dict{String,UInt32}()
    globals::Dict{String,UInt32} = Dict{String,UInt32}()   # pinout, pinoe, od
    writes::Vector{Any} = Any[]        # (addr, [words]) in order
    channels::Vector{Any} = Any[]      # per channel: protocol, sms, pins, fifo formats, rates, notes
    warnings::Vector{String} = String[]
end

const LANE_REGS = ("mode" => 0x488, "pins" => 0x489, "sync" => 0x48c, "smask" => 0x48d, "eop" => 0x48e,
                   "crcpoly" => 0x490, "crcinit" => 0x491, "crcchk" => 0x492)

"""compile_spec(spec) -> ChipImage. `spec` is a Dict (JSON), with "clock_hz" and "channels"."""
function compile_spec(spec::AbstractDict)
    clk = Float64(get(spec, "clock_hz", 50e6))
    img = ChipImage(clock_hz=clk)
    chans = [to_channel(c) for c in spec["channels"]]
    length(unique(c.name for c in chans)) == length(chans) || error("channel names must be unique")
    gens = Any[]
    for ch in chans
        haskey(REGISTRY, ch.protocol) || error("channel '$(ch.name)': unknown protocol '$(ch.protocol)'; known: " *
                                               join(protocols(), ", "))
        push!(gens, (ch, REGISTRY[ch.protocol](Ctx(clk, ch))))
        unknown = sort([k for k in keys(ch.params.d) if !(k in ch.params.seen)])
        isempty(unknown) || error("channel '$(ch.name)' ($(ch.protocol)): unknown parameter(s) " * join(unknown, ", "))
        all(s -> 0 <= s <= 3, ch.sm) || error("channel '$(ch.name)': sm must be 0..3")
    end
    # ---- state machine allocation: lane buffers first, then explicit requests, then the free SMs in order
    used = Dict{Int,String}()
    for (ch, g) in gens, q in g.reserve_quarters
        haskey(used, q) && error("SM$q: lane buffer for '$(ch.name)' and '$(used[q])'")
        used[q] = "$(ch.name) (lane buffer)"
    end
    want = Any[]
    for (ch, g) in gens, (k, (role, txt, sm)) in enumerate(g.programs)
        sm === nothing && k <= length(ch.sm) && (sm = ch.sm[k])
        push!(want, (ch, g, role, txt, sm))
    end
    alloc = Dict{Int,Any}()
    for w in want
        w[5] === nothing && continue
        haskey(used, w[5]) && error("SM$(w[5]) requested by '$(w[1].name)' is used by '$(used[w[5]])'")
        used[w[5]] = w[1].name; alloc[w[5]] = w
    end
    for w in want
        w[5] !== nothing && continue
        free = [s for s in 0:3 if !haskey(used, s)]
        isempty(free) && error("out of state machines at channel '$(w[1].name)' ($(w[3])): " *
                               join(["SM$s: $n" for (s, n) in sort(collect(used))], ", "))
        s = first(free); used[s] = w[1].name; alloc[s] = (w[1], w[2], w[3], w[4], s)
    end
    # ---- assemble, combine the pin settings
    pinout = UInt32(0); pinoe = UInt32(0); od = UInt32(0)
    for s in sort(collect(keys(alloc)))
        ch, g, role, txt, _ = alloc[s]
        p = assemble_text(txt; name="$(ch.name)/$role")
        length(p["words"]) <= 256 || error("'$(ch.name)/$role': $(length(p["words"])) instructions > 256")
        gl = p["globals"]
        haskey(gl, "od") && (od |= UInt32(gl["od"]))
        haskey(gl, "pin_mask") && (pinout = (pinout & ~UInt32(gl["pin_mask"])) | UInt32(gl["pin_val"]))
        haskey(gl, "dir_mask") && (pinoe = (pinoe & ~UInt32(gl["dir_mask"])) | UInt32(gl["dir_val"]))
        push!(img.programs, Dict("channel" => ch.name, "role" => role, "sm" => s, "name" => p["program"],
                                 "words" => p["words"], "regs" => p["regs"], "globals" => gl, "pws" => txt,
                                 "listing" => p["listing"]))
    end
    # ---- pin ownership (virtual pins may be shared on purpose: a loopback between two channels)
    owner = Dict{Int,String}()
    for (ch, g) in gens
        for p in unique(values(ch.pins))
            roles = sort([r for (r, q) in ch.pins if q == p])
            p < 24 && length(roles) > 1 && push!(img.warnings, "pin $(pin_name(p)) used twice by '$(ch.name)': " * join(roles, ", "))
        end
        for (role, p) in ch.pins
            if haskey(owner, p) && owner[p] != ch.name && p < 24
                push!(img.warnings, "pin $(pin_name(p)) used by '$(owner[p])' and '$(ch.name)'")
            end
            owner[p] = ch.name
        end
        if !isempty(g.lane)
            isempty(img.lane) || error("only one channel can use the fast serial lane ('$(ch.name)')")
            img.lane = copy(g.lane)
        end
        sms = Dict{String,Int}()
        for (s, a) in alloc
            a[1].name == ch.name && (sms[string(a[3])] = s)
        end
        push!(img.channels, Dict("name" => ch.name, "protocol" => ch.protocol, "sms" => sms,
                                 "pins" => Dict(k => pin_name(v) for (k, v) in ch.pins),
                                 "fifo" => g.fifo, "rates" => g.rates, "notes" => g.notes,
                                 "lane_buffers" => g.reserve_quarters, "params" => ch.params))
    end
    img.globals = Dict("pinout" => pinout, "pinoe" => pinoe, "od" => od)
    img.writes = image_writes(img, gens)
    return img
end

"""The host register writes that program the chip (stop all, load, configure, start together)."""
function image_writes(img::ChipImage, gens)
    w = Any[]
    sm_addr(sm, r) = 0x400 + 16sm + r
    push!(w, (0x486, UInt32[0]))                                   # SMEN = 0: stop everything, also what an
    push!(w, (0x48f, UInt32[0xc0000000]))                          # earlier image left running: the lane (abort),
    push!(w, (0x4a0, UInt32[0]))                                   # the learned engine
    push!(w, (0x4c0, UInt32[0]))                                   # and the radio
    for p in img.programs
        s = p["sm"]; r = p["regs"]
        push!(w, (sm_addr(s, 0), UInt32[0]))
        push!(w, (s << 8, UInt32.(p["words"])))
        push!(w, (sm_addr(s, 1), UInt32[r["clkdiv"], r["pinctrl"], r["execctrl"], r["shiftctrl"]]))
        push!(w, (sm_addr(s, 8), UInt32[r["crcpoly"], get(r, "crc", 0), r["crccfg"], r["crcchk"]]))
        push!(w, (sm_addr(s, 0), UInt32[0x6]))                     # restart at pc 0, clear the FIFOs
    end
    push!(w, (0x483, UInt32[img.globals["od"]]))
    push!(w, (0x480, UInt32[img.globals["pinout"], img.globals["pinoe"]]))
    for (k, a) in LANE_REGS
        haskey(img.lane, k) && push!(w, (a, UInt32[img.lane[k]]))
    end
    for (_, g) in gens, hw in g.host_writes
        push!(w, hw)
    end
    mask = UInt32(0)
    for p in img.programs
        mask |= UInt32(1) << p["sm"]
    end
    push!(w, (0x486, UInt32[mask | (mask << 8)]))                  # start together, dividers in phase
    return w
end

function image_json(img::ChipImage)
    Dict("clock_hz" => img.clock_hz,
         "writes" => [Dict("addr" => a, "words" => collect(ws)) for (a, ws) in img.writes],
         "programs" => [Dict(k => v for (k, v) in p if k != "listing") for p in img.programs],
         "lane" => img.lane, "globals" => img.globals, "channels" => img.channels, "warnings" => img.warnings)
end

"""Write <out>/<channel>_<role>.pws, image.json and report.md."""
function write_outputs(img::ChipImage, out::AbstractString)
    mkpath(out)
    for p in img.programs
        write(joinpath(out, "$(p["channel"])_$(p["role"]).pws"), p["pws"])
    end
    open(joinpath(out, "image.json"), "w") do io
        JSON.print(io, image_json(img), 1)
    end
    open(joinpath(out, "report.md"), "w") do io
        println(io, "# ProtoWeave image\n\nClock: $(img.clock_hz / 1e6) MHz\n")
        println(io, "| SM | channel | role | program | instructions | clkdiv |\n|---|---|---|---|---|---|")
        for p in sort(img.programs; by=p -> p["sm"])
            d = p["regs"]["clkdiv"]
            println(io, "| $(p["sm"]) | $(p["channel"]) | $(p["role"]) | $(p["name"]) | $(length(p["words"])) / 256 | ",
                    "$(round((d >> 8) / 256, digits=4)) |")
        end
        for c in img.channels, q in c["lane_buffers"]
            println(io, "| $q | $(c["name"]) | lane buffer | (stopped) | | |")
        end
        println(io, "\n| channel | protocol | pins | rates (requested -> achieved, error) |\n|---|---|---|---|")
        for c in img.channels
            r = join(["$(x[1]): $(x[2]) -> $(round(x[3], sigdigits=6)) ($(round(x[4], digits=3)) %)" for x in c["rates"]], "; ")
            println(io, "| $(c["name"]) | $(c["protocol"]) | ", join(["$k=$v" for (k, v) in sort(collect(c["pins"]))], " "),
                    " | $r |")
        end
        isempty(img.lane) || println(io, "\nFast lane: ", join(["$k=0x$(string(v, base=16, pad=8))" for (k, v) in sort(collect(img.lane))], ", "))
        for c in img.channels
            isempty(c["fifo"]) && isempty(c["notes"]) && continue
            println(io, "\n## $(c["name"]) ($(c["protocol"]))\n")
            for (r, f) in sort(collect(c["fifo"])); println(io, "- **$r**: $f"); end
            for n in c["notes"]; println(io, "- $n"); end
        end
        isempty(img.warnings) || println(io, "\n## Warnings\n\n", join(["- " * w for w in img.warnings], "\n"))
    end
    return out
end

include("emit.jl")
include("protocols_serial.jl")
include("protocols_noc.jl")
include("protocols_can.jl")
include("protocols_lane.jl")
include("host.jl")
include("protocols_finance.jl")
include("protocols_fix.jl")
include("protocols_soup.jl")
include("protocols_time.jl")
include("protocols_serial2.jl")
include("host_serial2.jl")
include("protocols_targets.jl")
include("protocols_debug.jl")
include("host_debug.jl")
include("protocols_radio.jl")

end # module
