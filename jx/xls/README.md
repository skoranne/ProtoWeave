# XLS IR of `src/pw_core.v`

`pw_core.ir` is the XLS IR that JuliaXLS wrote from `pw_step` (`jx/pw_core.jl`), `pw_core.opt.ir` the same after
XLS `opt_main` (release 11114). `codegen_main` turned the second into `src/pw_core.v`; `jx/build_rtl.jl` adds the
header lines and the `default_nettype` guard, nothing else. The files are of the same build as the committed Verilog.

They are here because JuliaXLS is not public: with them a reader can at least follow the XLS half of the path
(`codegen_main` on `pw_core.opt.ir` gives the Verilog back) and read what the compiler made of each Julia expression.
