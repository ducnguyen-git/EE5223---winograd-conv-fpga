// =============================================================================
// Testbench: direct_conv_tb
// Description: Self-checking testbench for the direct_conv_top baseline.
// Compares every output pixel, and the internal channel sums, against an
// integer golden model:
//   - random channel groups of 1..CIN channels with random gaps,
//   - full-range extreme tiles (all -32768 data and weights) over CIN channels,
//     which overflow a 36-bit accumulator at 64 channels,
//   - rounding, arithmetic shift and saturation to DATA_OUT_WIDTH.
// Fails with $fatal on any mismatch, missing/extra output, or timeout.
// =============================================================================
`timescale 1ns / 1ps

module direct_conv_tb;

    parameter CIN          = 4;    // longest channel group sent (= MAX_CHANNELS)
    parameter SHIFT_BITS   = 6;
    parameter NUM_GROUPS   = 40;
    parameter INSERT_GAPS  = 1;
    localparam ACCUM_WIDTH = 32 + $clog2(9 * CIN);

    logic        clk = 0;
    always #5 clk = ~clk;
    logic        rst_n = 0;
    logic        in_valid = 0;
    logic        in_ready;
    logic signed [15:0] d_tile [0:3][0:3];
    logic signed [15:0] w_kernel [0:2][0:2];
    logic        first_ch = 0;
    logic        last_ch = 0;
    logic        out_valid;
    logic signed [15:0] y_tile [0:1][0:1];

    direct_conv_top #(
        .MAX_CHANNELS(CIN),
        .DATA_IN_WIDTH(16),
        .WEIGHT_WIDTH(16),
        .DATA_OUT_WIDTH(16),
        .SHIFT_BITS(SHIFT_BITS)
    ) dut (.*);

    // Golden channel sums, 4 per group in [r][c] order, in the order the groups
    // were sent: one queue is consumed when the accumulator finishes a group,
    // one when the output appears.
    longint expected_acc [$];
    longint expected_out [$];
    int     outputs = 0, sums = 0, groups_sent = 0;

    function automatic logic signed [15:0] requantize(input longint value);
        longint shifted;
        shifted = (SHIFT_BITS > 0) ? ((value + (longint'(1) <<< (SHIFT_BITS-1))) >>> SHIFT_BITS) : value;
        if (shifted > 32767) return 16'sh7FFF;
        if (shifted < -32768) return 16'sh8000;
        return 16'(shifted);
    endfunction

    // Check the finished channel sum (exact, before requantization) and each
    // output tile against the model.
    always @(posedge clk) begin
        if (rst_n && dut.accum_valid) begin
            if (expected_acc.size() < 4) $fatal(1, "Unexpected extra channel sum");
            for (int r = 0; r < 2; r++) begin
                for (int c = 0; c < 2; c++) begin
                    longint sum;
                    sum = expected_acc.pop_front();
                    if (longint'(dut.ch_accum[r][c]) != sum)
                        $fatal(1, "Group %0d [%0d,%0d]: accumulator %0d expected %0d (overflow?)",
                               sums, r, c, dut.ch_accum[r][c], sum);
                end
            end
            sums++;
        end
        if (rst_n && out_valid) begin
            if (expected_out.size() < 4) $fatal(1, "Unexpected extra output");
            for (int r = 0; r < 2; r++) begin
                for (int c = 0; c < 2; c++) begin
                    longint sum;
                    sum = expected_out.pop_front();
                    if (y_tile[r][c] !== requantize(sum))
                        $fatal(1, "Group %0d [%0d,%0d]: got %0d expected %0d",
                               outputs, r, c, y_tile[r][c], requantize(sum));
                end
            end
            outputs++;
        end
    end

    // Send one channel group; extreme = 1 uses -32768 everywhere.
    task automatic send_group(input int channels, input bit extreme);
        longint sum [0:1][0:1];
        for (int r = 0; r < 2; r++)
            for (int c = 0; c < 2; c++) sum[r][c] = 0;
        for (int ch = 0; ch < channels; ch++) begin
            if (INSERT_GAPS && $urandom_range(0, 3) == 0) repeat ($urandom_range(1, 2)) @(negedge clk);
            for (int r = 0; r < 4; r++)
                for (int c = 0; c < 4; c++)
                    d_tile[r][c] = extreme ? 16'sh8000 : 16'($urandom);
            for (int r = 0; r < 3; r++)
                for (int c = 0; c < 3; c++)
                    w_kernel[r][c] = extreme ? 16'sh8000 : 16'($urandom);
            for (int r = 0; r < 2; r++)
                for (int c = 0; c < 2; c++)
                    for (int kr = 0; kr < 3; kr++)
                        for (int kc = 0; kc < 3; kc++)
                            sum[r][c] += longint'(d_tile[r+kr][c+kc]) * longint'(w_kernel[kr][kc]);
            first_ch = (ch == 0);
            last_ch  = (ch == channels-1);
            in_valid = 1;
            @(negedge clk);
            in_valid = 0;
            // Markers on invalid cycles must be ignored.
            first_ch = 1;
            last_ch  = 1;
        end
        for (int r = 0; r < 2; r++) begin
            for (int c = 0; c < 2; c++) begin
                expected_acc.push_back(sum[r][c]);
                expected_out.push_back(sum[r][c]);
            end
        end
        groups_sent++;
    endtask

    initial begin
        repeat (2) @(negedge clk);
        rst_n = 1;
        @(negedge clk);
        if (!in_ready) $fatal(1, "Baseline must always be ready");
        send_group(CIN, 1);                 // worst case: full range over every channel
        send_group(1, 1);
        for (int g = 0; g < NUM_GROUPS; g++) send_group($urandom_range(1, CIN), 0);
        send_group(CIN, 1);
        repeat (10) @(negedge clk);
        if (outputs != groups_sent || sums != groups_sent)
            $fatal(1, "Missing outputs: %0d sums, %0d outputs of %0d", sums, outputs, groups_sent);
        $display("PASS: direct_conv_tb %0d groups, up to %0d channels, %0d-bit accumulator, shift %0d",
                 groups_sent, CIN, ACCUM_WIDTH, SHIFT_BITS);
        $finish;
    end

    initial begin
        #200000;
        $fatal(1, "Direct baseline watchdog timeout");
    end

endmodule
