`timescale 1ns / 1ps
// Nexys A7 board top: USB-UART <-> uart_winograd_bridge <-> winograd_stream_top.
// See uart_winograd_bridge.sv for the byte protocol and python/uart_test.py
// for the host side.
//
// LEDs: 0 frame in progress, 1 all weights loaded (ready to start),
//       2 output FIFO overflow, 3 UART RX overrun, 4 UART framing error seen,
//       5 RX activity, 6 TX activity, 7 heartbeat (~1.5 Hz).
module nexys_a7_top #(
    parameter int CLK_FREQ = 100_000_000,
    parameter int BAUD_RATE = 115_200,
    parameter int OVERSAMPLING_RATE = 16,
    parameter int IMAGE_WIDTH = 32,
    parameter int IMAGE_HEIGHT = 32,
    parameter int CHANNELS = 3,
    parameter int FILTERS = 8,
    parameter int SHIFT_BITS = 6,
    parameter int TIMEOUT_CYCLES = CLK_FREQ / 2
)(
    input  logic CLK100MHZ,
    input  logic CPU_RESETN,      // active-low push button
    input  logic UART_TXD_IN,     // from the FTDI bridge (host TX)
    output logic UART_RXD_OUT,    // to the FTDI bridge (host RX)
    output logic [7:0] LED
);
    logic clk;
    assign clk = CLK100MHZ;

    // Asynchronous assert, synchronous release.
    logic [2:0] rst_sync;
    logic rst_n;
    always_ff @(posedge clk or negedge CPU_RESETN)
        if (!CPU_RESETN) rst_sync <= '0;
        else rst_sync <= {rst_sync[1:0], 1'b1};
    assign rst_n = rst_sync[2];

    // ------------------------------------------------------------------ UART
    logic tx_tick, rx_tick;
    logic [7:0] rx_data, tx_data;
    logic rx_valid, rx_ready, rx_err, rx_overrun, tx_valid, tx_ready;

    uart_baud_gen #(.XTAL_FREQ(CLK_FREQ), .BAUD_RATE(BAUD_RATE),
                    .OVERSAMPLING_RATE(OVERSAMPLING_RATE)) u_baud (
        .clk(clk), .rst_n(rst_n), .tx_tick(tx_tick), .rx_tick(rx_tick));
    uart_rx #(.OVERSAMPLING_RATE(OVERSAMPLING_RATE)) u_rx (
        .clk(clk), .rst_n(rst_n), .rx_tick(rx_tick), .rx(UART_TXD_IN),
        .rx_data(rx_data), .rx_err(rx_err), .rx_valid(rx_valid),
        .rx_ready(rx_ready), .rx_overrun(rx_overrun));
    uart_tx u_tx (
        .clk(clk), .rst_n(rst_n), .tx_tick(tx_tick), .tx_data(tx_data),
        .tx_valid(tx_valid), .tx_ready(tx_ready), .tx(UART_RXD_OUT));

    // ----------------------------------------------------- bridge and core
    logic core_rst_n, weight_valid, weight_ready, start, start_ready;
    logic pixel_valid, pixel_ready, out_valid, frame_done, frame_active;
    int unsigned weight_filter, weight_channel, out_filter, out_row, out_col;
    logic signed [15:0] weight_tile [0:3][0:3];
    logic signed [15:0] pixel_data;
    logic signed [15:0] y_tile [0:1][0:1];
    logic out_mask [0:1][0:1];
    logic [2:0] status;

    uart_winograd_bridge #(.IMAGE_WIDTH(IMAGE_WIDTH), .IMAGE_HEIGHT(IMAGE_HEIGHT),
                           .CHANNELS(CHANNELS), .FILTERS(FILTERS),
                           .SHIFT_BITS(SHIFT_BITS), .TIMEOUT_CYCLES(TIMEOUT_CYCLES)) u_bridge (
        .clk(clk), .rst_n(rst_n),
        .rx_data(rx_data), .rx_valid(rx_valid), .rx_err(rx_err),
        .rx_overrun(rx_overrun), .rx_ready(rx_ready),
        .tx_data(tx_data), .tx_valid(tx_valid), .tx_ready(tx_ready),
        .core_rst_n(core_rst_n), .weight_valid(weight_valid), .weight_ready(weight_ready),
        .weight_filter(weight_filter), .weight_channel(weight_channel),
        .weight_tile(weight_tile), .start(start), .start_ready(start_ready),
        .pixel_valid(pixel_valid), .pixel_ready(pixel_ready), .pixel_data(pixel_data),
        .out_valid(out_valid), .y_tile(y_tile), .frame_done(frame_done),
        .frame_active(frame_active), .status(status));

    winograd_stream_top #(.IMAGE_WIDTH(IMAGE_WIDTH), .IMAGE_HEIGHT(IMAGE_HEIGHT),
                          .CHANNELS(CHANNELS), .FILTERS(FILTERS),
                          .DATA_IN_WIDTH(16), .U_WIDTH(16), .DATA_OUT_WIDTH(16),
                          .SHIFT_BITS(SHIFT_BITS)) u_core (
        .clk(clk), .rst_n(core_rst_n),
        .weight_valid(weight_valid), .weight_ready(weight_ready),
        .weight_filter(weight_filter), .weight_channel(weight_channel),
        .weight_tile(weight_tile), .start(start), .start_ready(start_ready),
        .pixel_valid(pixel_valid), .pixel_ready(pixel_ready), .pixel_data(pixel_data),
        .out_valid(out_valid), .y_tile(y_tile), .out_filter(out_filter),
        .out_row(out_row), .out_col(out_col), .frame_done(frame_done),
        .out_mask(out_mask));

    // ------------------------------------------------------------------ LEDs
    logic [25:0] heartbeat;
    logic [21:0] rx_blink, tx_blink;     // ~40 ms flash per byte
    logic err_seen;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            heartbeat <= '0;
            rx_blink <= '0;
            tx_blink <= '0;
            err_seen <= 0;
        end else begin
            heartbeat <= heartbeat + 1'b1;
            if (rx_valid && rx_ready) rx_blink <= '1;
            else if (rx_blink != 0) rx_blink <= rx_blink - 1'b1;
            if (tx_valid && tx_ready) tx_blink <= '1;
            else if (tx_blink != 0) tx_blink <= tx_blink - 1'b1;
            if (rx_valid && rx_ready && rx_err) err_seen <= 1;
        end
    end
    assign LED = {heartbeat[25], tx_blink != 0, rx_blink != 0, err_seen,
                  rx_overrun, status[0], start_ready, frame_active};
endmodule
