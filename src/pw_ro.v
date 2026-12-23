/*
 * ProtoWeave radio mode: the ring oscillator (docs/RADIO.md).
 * SPDX-License-Identifier: Apache-2.0
 *
 * One NAND gate (the enable) and a chain of IHP delay cells in a loop. The chain has a fixed part of 24 cells and
 * eight segments of 1, 2, 4, ... 128 cells, each taken or bypassed by one bit of `tune`, so the loop holds
 * 24 + tune delay cells and the half period is about (12.9 + 0.394 * tune) ns at the typical corner of the routed
 * layout: 38.8 MHz at tune = 0, 4.4 MHz at tune = 255 (0.68 times these delays at the fast corner, 1.60 times at the
 * slow one; tools/timing/ro_freq.jl reads them from a post-layout SDF).
 * The loop inverts once (the NAND), so one edge travels round it; with en low every node is high.
 * `tune` must only change while `en` is low, and `en` must stay low longer than the loop delay (the core holds it
 * low for 31 clocks after every write that touches either), or a second edge could be left travelling.
 *
 * The cells are instantiated by name so that synthesis keeps the loop as it is; this is the only part of
 * ProtoWeave that is not generated from the Julia source, because it is not a function of a clock.
 */

`default_nettype none

`ifdef SIM

`timescale 1ns / 1ps
// Behavioural model for RTL simulation (the model of jx/pw_sim.jl: RO_BASE, RO_UNIT).
module pw_ro (
    input  wire       en,
    input  wire [7:0] tune,
    output wire       ro
);
  reg r;
  initial r = 1'b1;
  always begin
    wait (en === 1'b1);
    while (en === 1'b1) begin
      #(12.9 + 0.394 * tune);
      if (en === 1'b1) r = ~r;
    end
    r = 1'b1;
  end
  assign ro = r;
endmodule

`else

/* verilator lint_off UNOPTFLAT */
/* verilator lint_off PINMISSING */
module pw_ro (
    input  wire       en,
    input  wire [7:0] tune,
    output wire       ro
);
  localparam BASE = 24;
  wire [BASE:0] b;          // the fixed part
  wire [8:0]    n;          // n[k]: input of segment k; n[8] closes the loop

  genvar i, k;
  // The controls come from flip-flops anywhere on the die. These buffers are ordinary cells to the resizer, so it can
  // repair the long wires up to them; the ring's cells and nets, `len` and `ltune` among them, are off limits to it
  // (RSZ_DONT_TOUCH_RX in src/config.json). Without them it fails when a long wire ends on a ring cell.
  wire       len;
  wire [7:0] ltune;
  (* keep *) sg13cmos5l_buf_4 iso_en (.A(en), .X(len));
  generate
    for (k = 0; k < 8; k = k + 1) begin : iso
      (* keep *) sg13cmos5l_buf_4 b (.A(tune[k]), .X(ltune[k]));
    end
  endgenerate

  (* keep *) sg13cmos5l_nand2_1 gate (.A(len), .B(n[8]), .Y(b[0]));

  generate
    for (i = 0; i < BASE; i = i + 1) begin : fix
      (* keep *) sg13cmos5l_dlygate4sd3_1 d (.A(b[i]), .X(b[i+1]));
    end
    for (k = 0; k < 8; k = k + 1) begin : seg
      wire [(1<<k):0] c;
      assign c[0] = n[k];
      for (i = 0; i < (1 << k); i = i + 1) begin : u
        (* keep *) sg13cmos5l_dlygate4sd3_1 d (.A(c[i]), .X(c[i+1]));
      end
      (* keep *) sg13cmos5l_mux2_1 m (.A0(n[k]), .A1(c[1<<k]), .S(ltune[k]), .X(n[k+1]));
    end
  endgenerate
  assign n[0] = b[BASE];

  (* keep *) sg13cmos5l_buf_4 obuf (.A(n[8]), .X(ro));
endmodule
/* verilator lint_on PINMISSING */
/* verilator lint_on UNOPTFLAT */

`endif
