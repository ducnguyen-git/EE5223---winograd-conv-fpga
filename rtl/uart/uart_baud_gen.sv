// Baud-rate tick generator (was uart_clk in the Tang Nano 20K version).
//
// The original produced tx_clk/rx_clk pulses and used them as clocks. On
// Artix-7 a register-driven clock is routed on fabric, misses the global
// buffers and is not timed against sys_clk, so here the same divided pulses are
// one-cycle clock enables: every flop stays on the single 100 MHz clock.
module uart_baud_gen #(
  parameter int unsigned XTAL_FREQ = uart_pkg::XTAL_FREQ,
  parameter int unsigned BAUD_RATE = uart_pkg::BAUD_RATE,
  parameter int unsigned OVERSAMPLING_RATE = uart_pkg::OVERSAMPLING_RATE
) (
  input  logic clk,
  input  logic rst_n,
  output logic tx_tick,   // one pulse per bit period
  output logic rx_tick    // OVERSAMPLING_RATE pulses per bit period
);
  localparam int unsigned BIT_PERIOD =
    XTAL_FREQ / (BAUD_RATE > 0 ? BAUD_RATE : 1);
  localparam int unsigned OVERSAMPLING_BIT_PERIOD =
    BIT_PERIOD / (OVERSAMPLING_RATE > 0 ? OVERSAMPLING_RATE : 1);
  localparam int unsigned TX_CNT_WIDTH = BIT_PERIOD > 1 ? $clog2(BIT_PERIOD) : 1;
  localparam int unsigned RX_CNT_WIDTH = OVERSAMPLING_BIT_PERIOD > 1
    ? $clog2(OVERSAMPLING_BIT_PERIOD) : 1;
  // RX bit length in system cycles vs. the exact bit length, in parts per 1000.
  localparam longint RX_BIT_CYCLES = longint'(OVERSAMPLING_BIT_PERIOD) * OVERSAMPLING_RATE;
  localparam longint RX_ERR_PERMILLE =
    (RX_BIT_CYCLES * BAUD_RATE > XTAL_FREQ ? RX_BIT_CYCLES * BAUD_RATE - XTAL_FREQ
                                           : XTAL_FREQ - RX_BIT_CYCLES * BAUD_RATE)
    * 1000 / XTAL_FREQ;

  logic [TX_CNT_WIDTH-1:0] tx_counter;
  logic [RX_CNT_WIDTH-1:0] rx_counter;

  initial begin
    if (XTAL_FREQ == 0 || BAUD_RATE == 0 || OVERSAMPLING_RATE < 2)
      $fatal(1, "UART clock parameters must be positive, with oversampling >= 2");
    if (BIT_PERIOD < 2 || OVERSAMPLING_BIT_PERIOD < 1)
      $fatal(1, "UART dividers must give at least one system cycle per sample");
    // Integer division of the sample period accumulates over a 10-bit frame;
    // keep the receiver's bit length within 2% (pick another OVERSAMPLING_RATE).
    if (RX_ERR_PERMILLE > 20)
      $fatal(1, "UART RX sample period is %0d.%0d%% off the baud rate",
             RX_ERR_PERMILLE / 10, RX_ERR_PERMILLE % 10);
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tx_counter <= '0;
      rx_counter <= '0;
      tx_tick <= 1'b0;
      rx_tick <= 1'b0;
    end else begin
      if (tx_counter < BIT_PERIOD - 1) begin
        tx_counter <= tx_counter + 1'b1;
        tx_tick <= 1'b0;
      end else begin
        tx_counter <= '0;
        tx_tick <= 1'b1;
      end
      if (rx_counter < OVERSAMPLING_BIT_PERIOD - 1) begin
        rx_counter <= rx_counter + 1'b1;
        rx_tick <= 1'b0;
      end else begin
        rx_counter <= '0;
        rx_tick <= 1'b1;
      end
    end
  end
endmodule
