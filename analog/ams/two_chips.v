// The digital half of the mixed-signal bench: two complete chips (src/project.v, the generated core, the SRAM
// model), each with its own clock and ring, programmed through their host SPI pins by a recorded host. ngspice runs
// this in Icarus Verilog (d_cosim) and connects pa / na to the output pads and rx to the input pad of the analog half.
`timescale 1ns / 1ps
`default_nettype none
module two_chips (input wire rx, output wire pa, output wire na);
  parameter real TA = 20.0, TB = 20.003, T0B = 7.3;      // ns; chip B: 150 ppm slow, another phase
  reg ca = 0, cb = 0, ra = 0, rb = 0;
  reg [2:0] ha[0:`NA-1], hb[0:`NB-1];                    // host SPI pins (CS_n, SCK, MOSI), one entry per clock
  integer ia = 0, ib = 0, f;
  wire [7:0] uoa, uob, oa, oea, ob, oeb;
  wire [7:0] uia = {ia < `NA ? ha[ia] : 3'b100, 5'b0}, uib = {ib < `NB ? hb[ib] : 3'b100, 4'b0, rx === 1'b1};
  tt_um_jxls_protoweave a (.ui_in(uia), .uo_out(uoa), .uio_in(oa & oea), .uio_out(oa), .uio_oe(oea), .ena(1'b1), .clk(ca), .rst_n(ra));
  tt_um_jxls_protoweave b (.ui_in(uib), .uo_out(uob), .uio_in(ob & oeb), .uio_out(ob), .uio_oe(oeb), .ena(1'b1), .clk(cb), .rst_n(rb));
  defparam a.osc.SPEED = 0.85;                           // two dies: rings 47 % apart
  defparam b.osc.SPEED = 1.25;
  initial begin $readmemb("host_a.mem", ha); $readmemb("host_b.mem", hb); f = $fopen("miso_b.txt", "w"); end
  initial forever #(TA / 2) ca = ~ca;                     // the clocks run during reset
  initial begin repeat (5) @(negedge ca); ra = 1; end
  initial begin #T0B; forever #(TB / 2) cb = ~cb; end
  initial begin repeat (5) @(negedge cb); rb = 1; end
  always @(negedge ca) if (ra) ia <= ia + 1;
  always @(negedge cb) if (rb) ib <= ib + 1;
  always @(posedge uib[6]) if (!uib[7]) $fwrite(f, "%b", uob[7]);
  always @(posedge uib[7]) begin $fwrite(f, "\n"); $fflush(f); end
  assign pa = oa[0] & oea[0], na = oa[1] & oea[1];
endmodule
