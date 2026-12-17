`timescale 1ns/1ps
// The SKY130 wrapper's memory path (OpenRAM-style macro + read-hold logic) against the IHP macro model: the core's
// SRAM request wires are forced to the same random values in both tops, and the word the core sees (m) is compared
// every clock.
module tbm;
  reg clk = 0, rst_n = 0;
  wire [7:0] x0, x1, x2, x3, x4, x5;
  top_ihp a(.ui_in(8'h80), .uo_out(x0), .uio_in(8'h0), .uio_out(x1), .uio_oe(x2), .ena(1'b1), .clk(clk), .rst_n(rst_n));
  top_sky b(.ui_in(8'h80), .uo_out(x3), .uio_in(8'h0), .uio_out(x4), .uio_oe(x5), .ena(1'b1), .clk(clk), .rst_n(rst_n));
  always #10 clk = ~clk;
  reg men, mwe; reg [15:0] addr; reg [31:0] din;
  integer i, mism = 0, cmp = 0, reads = 0, writes = 0; reg [31:0] seed;
  initial begin
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    force a.men = men; force a.mwe = mwe; force a.maddr = addr; force a.mdin = din;
    force b.men = men; force b.mwe = mwe; force b.maddr = addr; force b.mdin = din;
    men = 0; mwe = 0; addr = 0; din = 0;
    repeat (3) @(posedge clk); rst_n = 1;
    // fill the 16 words used so that reads are defined
    for (i = 0; i < 16; i = i + 1) begin @(negedge clk); men = 1; mwe = 1; addr = i; din = $random(seed); end
    for (i = 0; i < 200000; i = i + 1) begin
      @(negedge clk);
      if (a.m !== 32'bx) begin cmp = cmp + 1; if (a.m !== b.m) begin mism = mism + 1;
        if (mism < 5) $display("MISMATCH %0d ihp=%h sky=%h", i, a.m, b.m); end end
      men = ($random(seed) & 3) != 0; mwe = ($random(seed) & 3) == 0; addr = $random(seed) & 15; din = $random(seed);
      reads = reads + (men & ~mwe); writes = writes + (men & mwe);
    end
    $display("RESULT clocks=%0d compared=%0d reads=%0d writes=%0d mismatches=%0d", i, cmp, reads, writes, mism);
    $finish;
  end
endmodule
