`timescale 1ns/1ps
// jx_sram_1024x32 for simulation: the behavioural model (sky130/sram/jx_sram_1024x32_beh.v) with zero-initialised
// contents and the macro's clk0 -> dout0 delay from its TT liberty (0.96 ns), so the gate-level netlist sees the
// output change after the clock edge as in silicon.
module jx_sram_1024x32 (input wire clk0, input wire csb0, input wire web0, input wire [0:0] wmask0,
                        input wire [9:0] addr0, input wire [31:0] din0, output reg [31:0] dout0);
  reg [31:0] mem [0:1023];
  integer i;
  initial for (i = 0; i < 1024; i = i + 1) mem[i] = 32'd0;
  always @(posedge clk0)
    if (!csb0) begin
      if (!web0) begin if (wmask0[0]) mem[addr0] <= din0; end
      dout0 <= #0.96 mem[addr0];
    end
endmodule
