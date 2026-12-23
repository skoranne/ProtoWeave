# Temperature and supply coefficient of the ring's delay cell: a 5-stage ring of sg13cmos5l_dlygate4sd3_1 closed by
# the NAND gate, each net loaded with the average wire capacitance of the routed ring (2840 fF over 288 nets).
#   julia analog/ro_tempco.jl <dir>; analog/run_spice.sh <dir>; julia analog/self_heating.jl <ring dir> coef=<dir>
# Seconds of ngspice, against hours for the temperature sweep of the whole ring; the coefficients are those of the
# delay cell with its wire load, which is what the ring is made of.
using Printf
function net(dir, name, corner, vdd, temp; cw=9.9)
    io = IOBuffer()
    println(io, "* small ring, $corner, $vdd V, $temp C\n.lib cornerMOSlv.lib mos_$corner\n.include sg13cmos5l_stdcell.spice\n.option temp=$temp\n.option reltol=1e-4")
    println(io, "vdd vdd 0 $vdd\nven en 0 pulse(0 $vdd 1n 100p 100p 1 2)")
    println(io, "xgate b0 en b5 vdd 0 sg13cmos5l_nand2_1")
    for i in 0:4
        println(io, "xd$i b$(i+1) b$i vdd 0 sg13cmos5l_dlygate4sd3_1")
    end
    for i in 0:5
        println(io, "c$i b$i 0 ", cw, "f")
    end
    h = vdd / 2
    println(io, ".tran 5p 40n\n.meas tran tf3 when v(b5)=$h fall=3\n.meas tran tf5 when v(b5)=$h fall=5\n.meas tran period param='(tf5-tf3)/2'\n.meas tran idd avg i(vdd) from=20n to=40n\n.end")
    write(joinpath(dir, name * ".spice"), String(take!(io)))
end
dir = ARGS[1]
for t in (-40, 0, 25, 50, 85, 125); net(dir, @sprintf("t%+04d", t), "tt", 1.20, t); end
for v in (1.08, 1.14, 1.17, 1.23, 1.26, 1.32); net(dir, @sprintf("v%03d", round(Int, 100v)), "tt", v, 25); end
for (c, v, t) in (("ff", 1.32, -40), ("ss", 1.08, 125)); net(dir, "c_" * c, c, v, t); end
