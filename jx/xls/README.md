# XLS IR of `src/pw_core.v`

`pw_core.ir` is the XLS IR that JuliaXLS wrote from `pw_step` (`jx/pw_core.jl`), `pw_core.opt.ir` the same after
XLS `opt_main` (release 11114). `codegen_main` turned the second into `src/pw_core.v`; `jx/build_rtl.jl` adds the
header lines and the `default_nettype` guard, nothing else. The files are of the same build as the committed Verilog.

They are here because JuliaXLS is not public. `regen.sh <xls directory>` repeats both XLS steps with Google's public
release and compares the results with `pw_core.opt.ir` and `src/pw_core.v`: they are identical, byte for byte. So the
Verilog can be rebuilt without JuliaXLS, and the IR shows what the compiler made of each Julia expression.
