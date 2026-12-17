# SRAM enable duty (power): the fraction of clocks in which the core enables the program SRAM, for a few workloads.
# Before SRAM enable gating it was 100 % in every case (A_MEN tied high).
#   julia --project=<env with JSON> jx/men_duty.jl
include(joinpath(@__DIR__, "pw_sim.jl"))
include(joinpath(@__DIR__, "pwc", "ProtoWeaveCompiler.jl"))
using .PWC

const EX = joinpath(@__DIR__, "..", "examples", "protocols")

function duty(sim, n; feed=nothing)
    on = 0
    for c in 1:n
        feed !== nothing && c % 2000 == 1 && feed(sim)
        on += cycle!(sim).men
    end
    return on / n
end

function chip(spec)
    img = compile_spec(spec)
    sim = PWSim(); run!(sim, 8)
    apply_image((a, w) -> hwrite!(sim, a, w), img)
    return sim, img
end
ch(name, proto, pins; kw...) = merge(Dict{String,Any}("name" => name, "protocol" => proto, "pins" => pins),
                                     Dict{String,Any}(string(k) => v for (k, v) in kw))

rows = Tuple{String,Float64}[]
sim = PWSim(); run!(sim, 100)
push!(rows, ("reset, all state machines stopped", duty(sim, 100_000)))

sim, img = chip(load_spec(joinpath(EX, "mixed.json")))
push!(rows, ("mixed.json: UART TX 115200, UART RX 9600, SPI 1 MHz, I2C 100 kHz (idle, waiting for data)",
             duty(sim, 200_000)))

sim, img = chip(Dict("clock_hz" => 50_000_000, "channels" => [ch("c", "uart_tx", Dict("tx" => "uo0"); baud=115200)]))
sm = 0
push!(rows, ("one UART TX at 115200 baud, sending continuously",
             duty(sim, 200_000; feed=s -> fstat(s, sm).tx < 4 && hpush!(s, sm, [0x55]))))

sim, img = chip(Dict("clock_hz" => 50_000_000, "channels" => [ch("f", "spi_ctrl",
                Dict("sck" => "uo1", "mosi" => "uo2", "miso" => "ui1", "cs" => "uo3"); sck_hz=1_500_000)]))
sm = 0
push!(rows, ("one SPI controller at 1.5 MHz (its maximum at 50 MHz), sending continuously",
             duty(sim, 200_000; feed=s -> begin st = fstat(s, sm); st.tx < 4 && hpush!(s, sm, [0xa5]);
                                         st.rx > 0 && hpop!(s, sm, st.rx) end)))

println("| workload | SRAM enabled |\n|---|---|")
for (w, d) in rows
    println("| ", w, " | ", round(100d; digits=1), " % |")
end
