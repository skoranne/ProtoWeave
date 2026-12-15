# Post-route reference for the predictor: the routed netlist with its extracted SPEF at the slow corner, propagated
# clock, the project SDC. Same report formats as predict.tcl, so pareto.py and the comparison read both.
#   env: NETLIST (final/pnl or nl), SPEF, OUT, SDC, PDK_DIR, CLOCK_PERIOD
set P $::env(PDK_DIR)
read_lef $P/libs.ref/sg13cmos5l_stdcell/lef/sg13cmos5l_tech.lef
read_lef $P/libs.ref/sg13cmos5l_stdcell/lef/sg13cmos5l_stdcell.lef
read_lef $P/libs.ref/sg13cmos5l_sram/lef/RM_IHPSG13_1P_1024x32_c2_bm_bist.lef
read_liberty $P/libs.ref/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_slow_1p08V_125C.lib
read_liberty $P/libs.ref/sg13cmos5l_sram/lib/RM_IHPSG13_1P_1024x32_c2_bm_bist_slow_1p08V_125C.lib
read_verilog $::env(NETLIST)
link_design tt_um_jxls_protoweave
set ::env(CLOCK_PORT) clk
set ::env(MAX_FANOUT_CONSTRAINT) 10
read_sdc $::env(SDC)
set_propagated_clock [all_clocks]
read_spef $::env(SPEF)
set out $::env(OUT)
set f [open $out/summary.txt w]
puts $f "mode actual"
puts $f "buffers [llength [get_cells -filter "ref_name =~ sg13cmos5l_buf_*"]]"
puts $f "wns [sta::worst_slack -max]"
set pe [find_timing_paths -path_group clk -path_delay max]
puts $f "clk_wns [expr {[get_property [lindex $pe 0] slack] * 1.0}]"
puts $f "tns [sta::total_negative_slack -max]"
puts $f "hold_wns [sta::worst_slack -min]"
close $f
report_checks -path_delay max -group_path_count 1 -fields {fanout cap slew} -digits 3 > $out/worst_path.rpt
report_checks -path_delay max -group_path_count 5000 -endpoint_path_count 1 -format json > $out/paths.json
report_clock_skew > $out/skew.rpt
