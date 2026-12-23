# ProtoWeave timing constraints for LibreLane (PNR_SDC_FILE and SIGNOFF_SDC_FILE).
#
# - Every protocol input (ui_in, uio_in) and the host SPI port (ui_in[7:5]) goes through a 2-flop synchroniser
#   inside pw_core: they are asynchronous to clk by design. A set_max_delay keeps their routes short and
#   deterministic, so the synchroniser sees them within one period.
# - The outputs (uo_out, uio_out, uio_oe) come from registers through the pin-merge logic. The output delay models
#   the Tiny Tapeout output mux and pad path (about 10 ns round trip; outputs up to about 66 MHz).
# - rst_n goes through a two-flop synchroniser in project.v (asserted asynchronously, released on clk); it keeps a
#   normal input delay, which is the stricter constraint.

set clk_port [get_ports $::env(CLOCK_PORT)]
create_clock $clk_port -name clk -period $::env(CLOCK_PERIOD)
set period $::env(CLOCK_PERIOD)

# Jitter and unmodelled skew matter for setup (launch and capture are different edges); a hold check compares the
# same edge, and post-CTS STA propagates the real clock tree, so hold gets a small uncertainty. 0.25 ns on hold made
# the resizer insert thousands of delay cells, which crowded detailed placement (DPL-0033 in CI).
set_clock_uncertainty -setup 0.25 [get_clocks clk]
set_clock_uncertainty -hold 0.05 [get_clocks clk]
set_clock_transition 0.15 [get_clocks clk]
set_timing_derate -early 0.95
set_timing_derate -late 1.05

# asynchronous inputs: no input delay (no clock relationship), only a bounded pad-to-flop delay
set async_in [get_ports {ui_in[*] uio_in[*]}]
set_max_delay [expr {0.5 * $period}] -from $async_in -ignore_clock_latency

# synchronous control inputs
set_input_delay [expr {0.25 * $period}] -clock clk [get_ports {rst_n ena}]

# outputs: 30 % of the period is left to the chip-level output path
set_output_delay [expr {0.30 * $period}] -clock clk [get_ports {uo_out[*] uio_out[*] uio_oe[*]}]

# Radio mode: the ring oscillator (instance osc, src/pw_ro.v) is a loop of cells on purpose and is not synchronous to
# clk. Nothing is timed through its output: not the path from its enable round the ring, not the carrier's way to the
# pads, not its sampling flip-flops (the first stages of synchronisers).
set ro_out [get_pins -quiet {osc.obuf/X}]
if {[llength $ro_out] > 0} {
    set_false_path -through $ro_out
} else {
    puts "protoweave.sdc: ring oscillator output pin osc.obuf/X not found"
}

set_driving_cell -lib_cell sg13cmos5l_buf_4 -pin X [all_inputs]
set_load 0.006 [all_outputs]
set_max_fanout $::env(MAX_FANOUT_CONSTRAINT) [current_design]
