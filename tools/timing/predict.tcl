# Pre-layout timing prediction for the ProtoWeave tile (OpenROAD / OpenSTA, inside the LibreLane image).
#   openroad -exit -no_init predict.tcl     with env: NETLIST, OUT, MODE (asis | rebuffer, optionally +repair), WLM_TABLE (wire pF at
#   fan-out 1..32, from wlm_fit.py; larger fan-outs extrapolate the last step),
#   SKEW (ns, clock skew + CTS insertion mismatch from the calibration run), CLOCK_PERIOD, PDK_DIR, SDC
# Steps: the synthesised netlist at the slow corner (1.08 V, 125 C); MODE rebuffer removes the synthesis buffers and
# rebuilds the fan-out trees with repair_design (as DESIGN_REPAIR_REMOVE_BUFFERS does after placement); then every
# net gets the fan-out wire-load model C_wire(fo); then STA against the project SDC with an extra skew term.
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
set_clock_uncertainty [expr {0.25 + $::env(SKEW)}] [get_clocks clk]

set out $::env(OUT)
set nbuf_before [llength [get_cells -filter "ref_name =~ sg13cmos5l_buf_*"]]
# both modes buffer the nets synthesis left above the fan-out limit (rst_n, ...); `rebuffer` first removes the
# synthesis buffer chains, so the fan-out trees are rebuilt balanced
if {[string match "*rebuffer*" $::env(MODE)]} {
  remove_buffers
}
repair_design -pre_placement
set nbuf [llength [get_cells -filter "ref_name =~ sg13cmos5l_buf_*"]]

# fan-out wire-load model
set tab $::env(WLM_TABLE)
set step [expr {[lindex $tab 31] - [lindex $tab 30]}]
proc wlm {fo} {
  global tab step
  if {$fo <= 32} { return [lindex $tab [expr {$fo - 1}]] }
  return [expr {[lindex $tab 31] + $step * ($fo - 32)}]
}
set nn 0; set maxfo 0
foreach net [get_nets *] {
  set fo [llength [get_pins -quiet -of_objects $net -filter "direction == input"]]
  incr fo [llength [get_ports -quiet -of_objects $net -filter "direction == output"]]
  if {$fo == 0} continue
  if {[string match "*clk*" [get_full_name $net]]} continue
  set_load [wlm $fo] $net   ;# on a net, set_load is its wire capacitance
  incr nn
  if {$fo > $maxfo} {set maxfo $fo}
}

# MODE *repair*: the resizer's setup repair (sizing, buffering, cloning), as the flow runs it after placement and
# again after global routing; the wire loads stay those of the model
if {[string match "*repair*" $::env(MODE)]} {
  set_wire_rc -signal -layers {Metal2 Metal3}      ;# required by the resizer; unplaced wires have no length
  set_wire_rc -clock -layers {Metal3 Metal4}
  repair_timing -setup -setup_margin 0.05 -max_buffer_percent 50
}
set f [open $out/summary.txt w]
puts $f "mode $::env(MODE)"
puts $f "buffers_before $nbuf_before"
puts $f "buffers_after $nbuf"
puts $f "nets_loaded $nn"
puts $f "max_fanout $maxfo"
puts $f "wns [sta::worst_slack -max]"
set pe [find_timing_paths -path_group clk -path_delay max]
puts $f "clk_wns [expr {[get_property [lindex $pe 0] slack] * 1.0}]"
puts $f "tns [sta::total_negative_slack -max]"
puts $f "hold_wns [sta::worst_slack -min]"
close $f
report_checks -path_delay max -group_path_count 1 -fields {fanout cap slew} -digits 3 > $out/worst_path.rpt
report_checks -path_delay max -group_path_count 5000 -endpoint_path_count 1 -format json > $out/paths.json
