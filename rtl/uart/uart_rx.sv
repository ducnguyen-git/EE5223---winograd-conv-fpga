// UART receiver with majority voting over OVERSAMPLING_RATE samples per bit.
// Ported from github.com/lthnh/TangNano20k-UART. The receive algorithm (start
// edge detection, per-bit vote, carrying an early next start edge across the
// stop bit) is unchanged. Differences from the Gowin version:
//   * one clock: every flop runs on clk and advances on rx_tick (clock enable);
//   * the 2-flop synchronizer on rx runs at the full system clock rate;
//   * the four-phase rx_finish/rx_ack mailbox (needed between the old rx_clk and
//     tx_clk domains) is now a valid/ready handshake in the same clock domain;
//   * plain ports instead of the uart_if interface.
module uart_rx #(
  parameter int unsigned DATA_WIDTH = uart_pkg::DATA_WIDTH,
  parameter uart_pkg::parity_bit_e PARITY_BIT = uart_pkg::PARITY_BIT,
  parameter int unsigned STOP_WIDTH = uart_pkg::STOP_WIDTH,
  parameter int unsigned OVERSAMPLING_RATE = uart_pkg::OVERSAMPLING_RATE
) (
  input  logic clk,
  input  logic rst_n,
  input  logic rx_tick,          // from uart_baud_gen
  input  logic rx,               // serial line (asynchronous)
  output logic [7:0] rx_data,
  output logic rx_err,           // parity or stop-bit error for rx_data
  output logic rx_valid,         // rx_data/rx_err held until rx_ready
  input  logic rx_ready,
  output logic rx_overrun        // sticky: a frame arrived while rx_valid was held
);
  import uart_pkg::*;

  localparam int unsigned SAMPLE_CNT_WIDTH =
    OVERSAMPLING_RATE > 1 ? $clog2(OVERSAMPLING_RATE) : 1;

  rx_state_e curr_state;
  logic [SAMPLE_CNT_WIDTH-1:0] bit_sample_cnt;
  logic [7:0] bit_recv_cnt;
  logic rx_prev, rx_meta, rx_sync;
  logic start_edge, sampling_active;
  logic [OVERSAMPLING_RATE-1:0] oversampling_data, vote_window;
  logic inferred_bit, bit_valid, frame_end, frame_err;
  logic pending_start;
  logic [SAMPLE_CNT_WIDTH-1:0] pending_sample_cnt;
  logic [OVERSAMPLING_RATE-1:0] pending_samples;
  logic [7:0] data;
  logic parity_result;
  int unsigned ones_cnt, zeros_cnt;

  assign parity_result = calc_parity(PARITY_BIT, data);

  always_comb begin
    vote_window = {oversampling_data[OVERSAMPLING_RATE-2:0], rx_sync};
    ones_cnt = $countones(vote_window);
    zeros_cnt = OVERSAMPLING_RATE - ones_cnt;
  end

  // Synchronizer at the full clock rate; edge detection at the sample rate.
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rx_meta <= 1'b1;
      rx_sync <= 1'b1;
      rx_prev <= 1'b1;
    end else begin
      rx_meta <= rx;
      rx_sync <= rx_meta;
      if (rx_tick) rx_prev <= rx_sync;
    end
  end

  assign start_edge = rx_prev && !rx_sync;

  // A voted start is consumed in RX_IDLE. Errors do not stop the sampler.
  assign frame_end = bit_valid &&
    ((curr_state == RX_IDLE && inferred_bit != START_SIG) ||
     (curr_state == RX_STOP &&
      (inferred_bit != STOP_SIG || bit_recv_cnt == STOP_WIDTH - 1)));

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sampling_active <= 1'b0;
      inferred_bit <= 1'b1;
      bit_valid <= 1'b0;
      pending_start <= 1'b0;
      pending_sample_cnt <= '0;
      pending_samples <= '0;
      bit_sample_cnt <= '0;
      oversampling_data <= '0;
    end else if (rx_tick) begin
      bit_valid <= 1'b0;
      if (frame_end) begin
        // A following start can precede the final stop-window vote. Carry
        // every sample since that edge into the new window, including this
        // tick; restarting at zero here would accumulate alignment error.
        sampling_active <= pending_start || start_edge;
        pending_start <= 1'b0;
        if (pending_start) begin
          bit_sample_cnt <= pending_sample_cnt + 1'b1;
          oversampling_data <= {pending_samples[OVERSAMPLING_RATE-2:0], rx_sync};
        end else begin
          bit_sample_cnt <= '0;
          oversampling_data <= '0;
        end
      end else if (!sampling_active) begin
        if (start_edge) begin
          sampling_active <= 1'b1;
          pending_start <= 1'b0;
          bit_sample_cnt <= '0;
          oversampling_data <= '0;
        end
      end else begin
        // Only the latter half of the final stop window can contain a
        // following start. Data transitions must not realign reception.
        if (!pending_start && start_edge && curr_state == RX_STOP &&
            bit_recv_cnt == STOP_WIDTH - 1 &&
            bit_sample_cnt >= OVERSAMPLING_RATE / 2) begin
          pending_start <= 1'b1;
          pending_sample_cnt <= '0;
          pending_samples <= '0;
        end else if (pending_start) begin
          pending_sample_cnt <= pending_sample_cnt + 1'b1;
          pending_samples <= {pending_samples[OVERSAMPLING_RATE-2:0], rx_sync};
        end
        if (bit_sample_cnt + 1 < OVERSAMPLING_RATE) begin
          oversampling_data <= {oversampling_data[OVERSAMPLING_RATE-2:0], rx_sync};
          bit_sample_cnt <= bit_sample_cnt + 1'b1;
        end else begin
          if (ones_cnt > zeros_cnt) inferred_bit <= 1'b1;
          else if (ones_cnt < zeros_cnt) inferred_bit <= 1'b0;
          else inferred_bit <= rx_sync;
          bit_valid <= 1'b1;
          bit_sample_cnt <= '0;
          oversampling_data <= '0;
        end
      end
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      curr_state <= RX_IDLE;
      bit_recv_cnt <= '0;
      data <= '0;
      rx_data <= '0;
      rx_err <= 1'b0;
      rx_valid <= 1'b0;
      rx_overrun <= 1'b0;
      frame_err <= 1'b0;
    end else begin
      if (rx_valid && rx_ready) rx_valid <= 1'b0;
      if (rx_tick && bit_valid)
        case (curr_state)
          RX_IDLE:
            if (inferred_bit == START_SIG) begin
              bit_recv_cnt <= '0;
              data <= '0;
              frame_err <= 1'b0;
              curr_state <= RX_DATA;
            end
          RX_DATA: begin
            data <= data >> 1;
            data[DATA_WIDTH-1] <= inferred_bit;
            bit_recv_cnt <= bit_recv_cnt + 1'b1;
            if (bit_recv_cnt + 1 == DATA_WIDTH) begin
              bit_recv_cnt <= '0;
              curr_state <= (PARITY_BIT != NONE) ? RX_PARITY : RX_STOP;
            end
          end
          RX_PARITY: begin
            if (parity_result != inferred_bit) frame_err <= 1'b1;
            curr_state <= RX_STOP;
          end
          RX_STOP:
            if (frame_end) begin
              curr_state <= RX_IDLE;
              bit_recv_cnt <= '0;
              if (!rx_valid || rx_ready) begin
                rx_data <= data;
                rx_err <= frame_err || inferred_bit != STOP_SIG;
                rx_valid <= 1'b1;
              end else begin
                // Keep the unread byte and report the dropped new frame.
                rx_overrun <= 1'b1;
              end
            end else begin
              bit_recv_cnt <= bit_recv_cnt + 1'b1;
            end
          default: curr_state <= RX_IDLE;
        endcase
    end
  end
endmodule
