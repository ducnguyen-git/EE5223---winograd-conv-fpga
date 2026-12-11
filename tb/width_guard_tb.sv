// =============================================================================
// Testbench: width_guard_tb
// Description: Negative tests for the elaboration-time width guards.
// GUARD = 0 builds every guarded module with legal widths and must PASS
// (positive control). GUARD = 1..4 each build one module with too little
// headroom; the simulation must stop at time 0 with that module's $fatal
// message. tb/run_regression.py checks both the failure and the message.
//   1: winograd_top ACCUM_WIDTH too narrow for MAX_CHANNELS = 64
//   2: winograd_top V_WIDTH too narrow for two transform passes
//   3: output_transform_2d INTER_WIDTH too narrow for the column pass
//   4: direct_conv_top ACCUM_WIDTH = 36 with MAX_CHANNELS = 64 (needs 42)
// =============================================================================
`timescale 1ns / 1ps

module width_guard_tb;

    parameter GUARD = 0;

    logic clk = 0;
    always #5 clk = ~clk;
    logic rst_n = 0;
    logic in_valid = 0, first_ch = 0, last_ch = 0, reuse_input = 0;
    logic signed [15:0] d_tile [0:3][0:3];
    logic signed [15:0] u_tile [0:3][0:3];
    logic signed [15:0] w_kernel [0:2][0:2];
    logic signed [35:0] m_in [0:3][0:3];

    initial begin
        for (int r = 0; r < 4; r++)
            for (int c = 0; c < 4; c++) begin
                d_tile[r][c] = 0;
                u_tile[r][c] = 0;
                m_in[r][c] = 0;
            end
        for (int r = 0; r < 3; r++)
            for (int c = 0; c < 3; c++) w_kernel[r][c] = 0;
    end

    winograd_top #(.MAX_CHANNELS(64), .V_WIDTH(GUARD == 2 ? 17 : 18),
                   .ACCUM_WIDTH(GUARD == 1 ? 36 : 40)) u_wino (
        .clk(clk), .rst_n(rst_n), .in_valid(in_valid), .in_ready(),
        .d_tile(d_tile), .u_tile(u_tile), .first_ch(first_ch), .last_ch(last_ch),
        .reuse_input(reuse_input), .out_valid(), .y_tile());
    output_transform_2d #(.IN_WIDTH(36), .INTER_WIDTH(GUARD == 3 ? 37 : 38)) u_out (
        .clk(clk), .rst_n(rst_n), .valid_in(in_valid), .m_in(m_in),
        .valid_out(), .y_out());
    direct_conv_top #(.MAX_CHANNELS(64), .ACCUM_WIDTH(GUARD == 4 ? 36 : 42)) u_direct (
        .clk(clk), .rst_n(rst_n), .in_valid(in_valid), .in_ready(),
        .d_tile(d_tile), .w_kernel(w_kernel), .first_ch(first_ch), .last_ch(last_ch),
        .out_valid(), .y_tile());

    initial begin
        repeat (2) @(negedge clk);
        rst_n = 1;
        repeat (4) @(negedge clk);
        if (GUARD != 0) $fatal(1, "Width guard %0d did not stop the simulation", GUARD);
        $display("PASS: legal widths elaborate for winograd_top, direct_conv_top and output_transform_2d");
        $finish;
    end

endmodule
