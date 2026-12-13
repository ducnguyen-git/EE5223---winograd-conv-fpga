// UART transmitter. Ported from github.com/lthnh/TangNano20k-UART: same frame
// (start, LSB-first data, optional parity, STOP_WIDTH stop bits), but clocked
// by clk with tx_tick as a bit-rate enable, and a valid/ready byte handshake
// instead of the tx_start pulse / tx_finish flag.
module uart_tx #(
  parameter int unsigned DATA_WIDTH = uart_pkg::DATA_WIDTH,
  parameter uart_pkg::parity_bit_e PARITY_BIT = uart_pkg::PARITY_BIT,
  parameter int unsigned STOP_WIDTH = uart_pkg::STOP_WIDTH
) (
  input  logic clk,
  input  logic rst_n,
  input  logic tx_tick,          // from uart_baud_gen
  input  logic [7:0] tx_data,
  input  logic tx_valid,
  output logic tx_ready,         // high while idle; a byte is taken on valid && ready
  output logic tx                // serial line
);
  import uart_pkg::*;

  localparam int unsigned FRAME_LEN =
    1 + DATA_WIDTH + (PARITY_BIT != NONE ? 1 : 0) + STOP_WIDTH;

  logic [FRAME_LEN-1:0] data_frame, send_frame;
  logic [$clog2(FRAME_LEN+1)-1:0] bits_left;
  logic busy, parity_result;

  // Only transmitted payload bits participate in parity.
  assign parity_result = (PARITY_BIT == ODD) ? ~^tx_data[DATA_WIDTH-1:0]
                                             : ^tx_data[DATA_WIDTH-1:0];
  always_comb begin
    if (PARITY_BIT != NONE)
      data_frame = {{STOP_WIDTH{STOP_SIG}}, parity_result, tx_data[DATA_WIDTH-1:0], START_SIG};
    else
      data_frame = {{STOP_WIDTH{STOP_SIG}}, tx_data[DATA_WIDTH-1:0], START_SIG};
  end

  assign tx_ready = !busy;

  // The line only changes on tx_tick, so every bit (the start bit included)
  // lasts exactly one bit period; the wait for the first tick is idle time.
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      busy <= 1'b0;
      send_frame <= '1;
      bits_left <= '0;
      tx <= IDLE_SIG;
    end else if (!busy) begin
      if (tx_valid) begin
        send_frame <= data_frame;
        bits_left <= FRAME_LEN;
        busy <= 1'b1;
      end
    end else if (tx_tick) begin
      if (bits_left == 0) begin
        busy <= 1'b0;          // the last stop bit has had its full period
      end else begin
        tx <= send_frame[0];
        send_frame <= send_frame >> 1;
        bits_left <= bits_left - 1'b1;
      end
    end
  end
endmodule
