`default_nettype none
`timescale 1ns / 1ps
/* Test bench for the third-party protocol models (test_thirdparty.py): the chip, and one named signal per model pin. */
module tb_thirdparty ();
  reg clk, rst_n, ena, cs_n, sck, mosi;          // clock, reset and the host SPI port
  wire [7:0] uo_out, uio_out, uio_oe;
  wire miso = uo_out[7];
  reg target;                                    // 0: the chip is controller / transmitter; 1: it is the target
  // driven by the models
  reg uart_txd, spi_miso, m_sclk, m_mosi, m_cs, sda_o, scl_o;
  // driven by the chip
  wire uart_rxd = uo_out[0], spi_sclk = uo_out[1], spi_mosi = uo_out[2], spi_cs = uo_out[3], m_miso = uo_out[1];
  // open-drain buses with pull-ups: controller role on uio0 / uio1, target role on uio4 / uio5
  wire [7:0] low = uio_oe & ~uio_out;
  wire sda = sda_o & ~(target ? low[4] : low[0]);
  wire scl = scl_o & ~(target ? low[5] : low[1]);
  wire [7:0] uio_in = {2'b11, target ? scl : 1'b1, target ? sda : 1'b1, 2'b11, target ? 1'b1 : scl, target ? 1'b1 : sda};
  wire [7:0] ui_in = target ? {cs_n, sck, mosi, 2'b11, m_cs, m_mosi, m_sclk} : {cs_n, sck, mosi, 3'b111, spi_miso, uart_txd};
  tt_um_jxls_protoweave user_project (.ui_in(ui_in), .uo_out(uo_out), .uio_in(uio_in), .uio_out(uio_out),
                                      .uio_oe(uio_oe), .ena(ena), .clk(clk), .rst_n(rst_n));
endmodule
