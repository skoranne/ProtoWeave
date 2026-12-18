`timescale 1ns/1ps
// Lockstep check of the SKY130 post-route netlist (SDF-annotated with +define+SDF) against the RTL top
// (sky130/project_sky130.v + src/pw_core.v), both driven by a golden-model trace (vec/: ui uio | uo uio_out uio_oe | ein).
// Every clock: gate outputs vs RTL outputs, and RTL outputs vs the golden model's expected outputs.
// Clock 25 ns. Inputs change 5 ns after the rising edge to the level the golden model sampled half a clock earlier
// (ein, both-edge input sampling), then 14.5 ns after the edge to the level at the next edge (ui, uio); for the many
// clocks where the two are equal that is one change at 5 ns. Outputs are sampled 1 ns before the next rising edge.
module tbgl;
  reg clk = 0, rst_n = 0; reg [7:0] ui = 0, uio = 0;
  wire [7:0] ruo, ruio, roe, guo, guio, goe;
  rtl_top r(.ui_in(ui), .uo_out(ruo), .uio_in(uio), .uio_out(ruio), .uio_oe(roe), .ena(1'b1), .clk(clk), .rst_n(rst_n));
  tt_um_jxls_protoweave g(.ui_in(ui), .uo_out(guo), .uio_in(uio), .uio_out(guio), .uio_oe(goe), .ena(1'b1), .clk(clk), .rst_n(rst_n));
  always #12.5 clk = ~clk;
  reg [55:0] v;                                      // vectors are streamed from the file, one line per clock
  reg [1023:0] f; integer n, k, fd, rc, gmis = 0, rmis = 0, rx = 0;
  wire [23:0] rv = {ruo, ruio, roe}, gv = {guo, guio, goe};
  initial begin
    if (!$value$plusargs("vec=%s", f)) $finish;
    if (!$value$plusargs("n=%d", n)) $finish;
    fd = $fopen(f, "r"); if (fd == 0) begin $display("cannot open %0s", f); $finish; end
    rc = $fscanf(fd, "%h\n", v);
`ifdef SDF
    $sdf_annotate("gate60t.sdf", tbgl.g);
`endif
    {ui, uio} = v[55:40];
    repeat (4) @(posedge clk);
    #5 rst_n = 1;                                    // the next rising edge is the golden model's first clock
    for (k = 0; k < n; k = k + 1) begin
      if (k > 0) begin @(posedge clk); #5; rc = $fscanf(fd, "%h\n", v); end
      {ui, uio} = v[15:0];
      #9.5 {ui, uio} = v[55:40];
      #9.5;
      if (^rv === 1'bx) rx = rx + 1;
      else if (gv !== rv) begin gmis = gmis + 1;
        if (gmis <= 5) $display("GATE_MISMATCH clk=%0d rtl=%h gate=%h", k, rv, gv); end
      if (rv !== v[39:16]) begin rmis = rmis + 1;
        if (rmis <= 3) $display("RTL_VS_GOLDEN clk=%0d rtl=%h golden=%h", k, rv, v[39:16]); end
    end
    $display("RESULT clocks=%0d gate_vs_rtl=%0d rtl_x=%0d rtl_vs_golden=%0d", n, gmis, rx, rmis);
    $finish;
  end
endmodule
