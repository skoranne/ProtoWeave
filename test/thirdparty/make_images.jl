# Compiles the chip images of the third-party tests with the protocol compiler (test/thirdparty/images/*.json).
#   julia --project=. test/thirdparty/make_images.jl
include(joinpath(@__DIR__, "..", "..", "jx", "pwc", "ProtoWeaveCompiler.jl"))
using .PWC, JSON
ch(n, p, pins; kw...) = merge(Dict{String,Any}("name" => n, "protocol" => p, "pins" => pins), Dict{String,Any}(String(k) => v for (k, v) in kw))
out = joinpath(@__DIR__, "images"); mkpath(out)
for mode in 0:3
    ctrl = [ch("tx", "uart_tx", Dict("tx" => "uo0"); baud=115200), ch("rx", "uart_rx", Dict("rx" => "ui0"); baud=115200),
            ch("spi", "spi_ctrl", Dict("sck" => "uo1", "mosi" => "uo2", "cs" => "uo3", "miso" => "ui1"); sck_hz=1_000_000, mode=mode, bits=8),
            ch("i2c", "i2c_ctrl", Dict("sda" => "uio0", "scl" => "uio1"); scl_hz=400_000)]
    targ = [ch("spi", "spi_target", Dict("sck" => "ui0", "mosi" => "ui1", "cs" => "ui2", "miso" => "uo1"); sck_hz=1_000_000, mode=mode, bits=8),
            ch("i2c", "i2c_target", Dict("sda" => "uio4", "scl" => "uio5"); address=0x50, scl_hz=400_000)]
    for (n, c) in (("ctrl", ctrl), ("target", targ))
        foreach(((k, x),) -> x["sm"] = k - 1, enumerate(c))             # SM = position in the list
        img = compile_spec(Dict("clock_hz" => 50e6, "channels" => c))
        isempty(img.warnings) || error(img.warnings)
        open(joinpath(out, "$n$mode.json"), "w") do io
            JSON.print(io, Dict("writes" => [[Int(w[1]), [Int(x) for x in w[2]]] for w in img.writes]))
        end
    end
end
