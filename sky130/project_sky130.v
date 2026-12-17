/*
 * ProtoWeave on SKY130 (internal test chip for the JuliaXLS + Physical flow; not the Tiny Tapeout submission).
 * SPDX-License-Identifier: Apache-2.0
 *
 * Same top level and core as src/project.v; the IHP SRAM macro is replaced by a JuliaXLS SRAM compiler macro
 * (jx_sram_1024x32, OpenRAM-style ports: clk0, active-low csb0 / web0, registered dout0).
 * The IHP macro updates its output only on a read (A_REN = ~mwe) and holds it otherwise (disabled, or a write).
 * The OpenRAM-style macro's output is not defined after a write or a disabled clock, so the last read word is
 * kept here: m is the macro output in the clock after a read and the held word otherwise. That is the IHP
 * behaviour, so pw_core sees the same m on every clock.
 */

`default_nettype none

module tt_um_jxls_protoweave (
    input  wire [7:0] ui_in,
    output wire [7:0] uo_out,
    input  wire [7:0] uio_in,
    output wire [7:0] uio_out,
    output wire [7:0] uio_oe,
    input  wire       ena,
    input  wire       clk,
    input  wire       rst_n
);

  wire [31:0] m, mdin, dout;
  wire        mwe, men;
  wire [15:0] maddr;

  reg [15:0] ein;
  always @(negedge clk or negedge rst_n)
    if (!rst_n) ein <= 16'd0;
    else        ein <= {ui_in, uio_in};

  pw_core core (
      .clk(clk), .rst_n(rst_n),
      .ui(ui_in), .uio(uio_in), .m(m), .ein(ein),
      .uo(uo_out), .uio_out(uio_out), .uio_oe(uio_oe),
      .mwe(mwe), .maddr(maddr), .mdin(mdin), .men(men)
  );

  jx_sram_1024x32 sram0 (
      .clk0(clk), .csb0(~men), .web0(~mwe), .wmask0(1'b1), .addr0(maddr[9:0]), .din0(mdin), .dout0(dout));

  // IHP read semantics: the output changes only in the clock after a read
  reg        rd_q;
  reg [31:0] hold;
  always @(posedge clk or negedge rst_n)
    if (!rst_n) rd_q <= 1'b0;
    else        rd_q <= men & ~mwe;
  always @(posedge clk)
    if (rd_q) hold <= dout;
  assign m = rd_q ? dout : hold;

  wire _unused = &{ena, maddr[15:10], 1'b0};

endmodule
