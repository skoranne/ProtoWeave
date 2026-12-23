// src/pw_ro.v's behavioural model with a speed factor, so that two chips can have different rings. The half period
// is the typical transistor-level result's model constant (jx/pw_sim.jl: RO_BASE, RO_UNIT) times SPEED.
`timescale 1ns / 1ps
`default_nettype none
module pw_ro (input wire en, input wire [7:0] tune, output wire ro);
  parameter real SPEED = 1.0;
  reg r;
  initial r = 1'b1;
  always begin
    wait (en === 1'b1);
    while (en === 1'b1) begin
      #((12.9 + 0.394 * tune) * SPEED);
      if (en === 1'b1) r = ~r;
    end
    r = 1'b1;
  end
  assign ro = r;
endmodule
