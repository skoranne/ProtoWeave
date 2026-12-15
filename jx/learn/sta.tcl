# Pre-layout slow-corner (1.08 V, 125 C) STA of the netlist written by area.ys, 22 ns clock, no wires:
#   sta -exit -no_init jx/learn/sta.tcl
read_liberty /pdk/ciel/ihp-sg13/versions/e73adb4045731ddec21634146d536380057f6a26/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_slow_1p08V_125C.lib
read_verilog jx/learn/rtl/lpe_core.nl.v
link_design lpe_core
create_clock -period 22 [get_ports clk]
set_input_delay 0 -clock clk [delete_from_list [all_inputs] [get_ports clk]]
set_output_delay 0 -clock clk [all_outputs]
report_checks -path_delay max -fields {fanout} -digits 2
report_checks -path_delay max -to [all_registers -data_pins] -digits 2
report_wns
