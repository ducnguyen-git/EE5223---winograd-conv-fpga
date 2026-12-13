`timescale 1ns / 1ps
// End-to-end test of the UART path on board/nexys_a7_top: a serial host model
// speaks the uart_winograd_bridge protocol over the UART pins, and every output
// byte is compared with a reference winograd_stream_top fed the same weights
// and pixels directly (no UART). Covers the error replies, both timeouts, an
// odd output width (masked border tiles) and pixel streams with gaps.
module uart_board_tb;
    parameter int IMAGE_WIDTH = 7;       // odd output width: partial border tiles
    parameter int IMAGE_HEIGHT = 8;
    parameter int CHANNELS = 2;
    parameter int FILTERS = 2;
    parameter int SHIFT_BITS = 6;
    localparam int BAUD = 1_000_000;     // fast simulation; same RTL as 115200
    localparam int OS = 10;
    localparam int TIMEOUT = 30_000;     // 300 us
    localparam real BIT_NS = 1.0e9 / BAUD;
    localparam int PIXELS = IMAGE_WIDTH*IMAGE_HEIGHT*CHANNELS;
    localparam int TILES = ((IMAGE_WIDTH-1)/2)*((IMAGE_HEIGHT-1)/2)*FILTERS;

    logic clk = 0;
    always #5 clk = ~clk;
    logic cpu_resetn = 0, host_tx = 1, host_rx;
    logic [7:0] led;

    nexys_a7_top #(.BAUD_RATE(BAUD), .OVERSAMPLING_RATE(OS), .IMAGE_WIDTH(IMAGE_WIDTH),
                   .IMAGE_HEIGHT(IMAGE_HEIGHT), .CHANNELS(CHANNELS), .FILTERS(FILTERS),
                   .SHIFT_BITS(SHIFT_BITS), .TIMEOUT_CYCLES(TIMEOUT)) dut (
        .CLK100MHZ(clk), .CPU_RESETN(cpu_resetn), .UART_TXD_IN(host_tx),
        .UART_RXD_OUT(host_rx), .LED(led));

    // ------------------------------------------------------ reference core
    logic ref_rst_n = 0, ref_wv = 0, ref_wr, ref_start = 0, ref_sr, ref_pv = 0, ref_pr;
    logic ref_ov, ref_done;
    int unsigned ref_wf = 0, ref_wc = 0, ref_of, ref_or, ref_oc;
    logic signed [15:0] ref_wt [0:3][0:3], ref_pd, ref_y [0:1][0:1];
    logic ref_mask [0:1][0:1];
    winograd_stream_top #(.IMAGE_WIDTH(IMAGE_WIDTH), .IMAGE_HEIGHT(IMAGE_HEIGHT),
                          .CHANNELS(CHANNELS), .FILTERS(FILTERS), .SHIFT_BITS(SHIFT_BITS)) ref_core (
        .clk, .rst_n(ref_rst_n), .weight_valid(ref_wv), .weight_ready(ref_wr),
        .weight_filter(ref_wf), .weight_channel(ref_wc), .weight_tile(ref_wt),
        .start(ref_start), .start_ready(ref_sr), .pixel_valid(ref_pv), .pixel_ready(ref_pr),
        .pixel_data(ref_pd), .out_valid(ref_ov), .y_tile(ref_y), .out_filter(ref_of),
        .out_row(ref_or), .out_col(ref_oc), .frame_done(ref_done), .out_mask(ref_mask));

    byte unsigned expected[$];
    always @(posedge clk) if (ref_ov)
        for (int r=0; r<2; r++) for (int c=0; c<2; c++) begin
            expected.push_back(ref_y[r][c][7:0]);
            expected.push_back(ref_y[r][c][15:8]);
        end

    task automatic ref_load_weight(input int f, input int c, input logic signed [15:0] u [0:3][0:3]);
        @(negedge clk);
        ref_wf = f; ref_wc = c; ref_wt = u; ref_wv = 1;
        do @(posedge clk); while (!ref_wr);
        @(negedge clk); ref_wv = 0;
    endtask

    task automatic ref_frame(input logic signed [15:0] px [PIXELS]);
        @(negedge clk);
        ref_start = 1;
        do @(posedge clk); while (!ref_sr);
        @(negedge clk); ref_start = 0;
        foreach (px[i]) begin
            ref_pd = px[i]; ref_pv = 1;
            do @(posedge clk); while (!ref_pr);
            @(negedge clk); ref_pv = 0;
        end
        wait (ref_done);
        @(negedge clk);
    endtask

    // ---------------------------------------------------------- host model
    int errors = 0;
    byte unsigned heard[$];

    initial forever begin                 // host RX: decode the FPGA's TX line
        byte unsigned b;
        @(negedge host_rx);
        #(BIT_NS * 1.5);
        for (int i=0; i<8; i++) begin b[i] = host_rx; #(BIT_NS); end
        if (host_rx !== 1) begin $error("stop bit missing"); errors++; end
        heard.push_back(b);
    end

    task automatic send(input byte unsigned b, input real gap_ns = 0);
        host_tx = 0; #(BIT_NS);
        for (int i=0; i<8; i++) begin host_tx = b[i]; #(BIT_NS); end
        host_tx = 1; #(BIT_NS + gap_ns);
    endtask

    task automatic send16(input logic [15:0] v, input real gap_ns = 0);
        send(v[7:0]);
        send(v[15:8], gap_ns);
    endtask

    task automatic expect_bytes(input string what, input byte unsigned want[$],
                                input real max_wait_ns = 200_000,
                                input bit keep_heard = 0);
        real waited = 0;
        while (heard.size() < want.size() && waited < max_wait_ns) begin
            #(BIT_NS); waited += BIT_NS;
        end
        #(BIT_NS * 12);                 // nothing extra may follow
        if (heard != want) begin
            $error("%s: expected %0d bytes, got %0d", what, want.size(), heard.size());
            for (int i=0; i<want.size() && i<heard.size(); i++)
                if (want[i] != heard[i]) begin
                    $display("  first difference at byte %0d: want %02h got %02h", i, want[i], heard[i]);
                    break;
                end
            errors++;
        end else $display("PASS %s (%0d bytes)", what, want.size());
        if (!keep_heard) heard.delete();
    endtask

    logic signed [15:0] u_tiles [FILTERS][CHANNELS][0:3][0:3];
    logic signed [15:0] pixels [PIXELS];

    task automatic host_frame(input string what, input int gaps);
        byte unsigned want[$];
        int nonzero_bytes;
        expected.delete();
        ref_frame(pixels);
        heard.delete();
        send("S");
        foreach (pixels[i])
            send16(pixels[i], (gaps && $urandom_range(0, 3) == 0) ? $urandom_range(1, 40) * BIT_NS : 0);
        want = {"S"};
        foreach (expected[i]) want.push_back(expected[i]);
        want.push_back("D");
        want.push_back(8'h00);
        // xelab 2026.1 hangs after static elaboration on a queue sum() with
        // an item predicate here. An explicit count preserves the same check.
        nonzero_bytes = 0;
        foreach (expected[i]) if (expected[i] != 0) nonzero_bytes++;
        if (nonzero_bytes < TILES*4) begin
            $error("reference output is mostly zero: weights or pixels were not set");
            errors++;
        end
        if (expected.size() != TILES*8) begin
            $error("reference produced %0d bytes, expected %0d", expected.size(), TILES*8);
            errors++;
        end
        expect_bytes(what, want, 1_000_000, 1);
        // For python/uart_test.py --check-sim: dims, weights, pixels, then the
        // bytes the host received, retained by expect_bytes for this capture.
        begin
            int fd;
            fd = $fopen("uart_frame_dump.txt", "w");
            if (!fd) $fatal(1, "Cannot open uart_frame_dump.txt");
            $fdisplay(fd, "%0d %0d %0d %0d %0d", IMAGE_WIDTH, IMAGE_HEIGHT, CHANNELS, FILTERS, SHIFT_BITS);
            for (int f=0; f<FILTERS; f++) for (int c=0; c<CHANNELS; c++)
                for (int r=0; r<4; r++) for (int k=0; k<4; k++) $fdisplay(fd, "%0d", u_tiles[f][c][r][k]);
            foreach (pixels[i]) $fdisplay(fd, "%0d", pixels[i]);
            foreach (heard[i]) $fdisplay(fd, "%0d", heard[i]);
            $fclose(fd);
        end
        heard.delete();
    endtask

    initial begin
        repeat (10) @(posedge clk);
        cpu_resetn = 1;
        ref_rst_n = 1;
        #(BIT_NS * 4);

        send("P");
        expect_bytes("ping", {"P", 8'(IMAGE_WIDTH), 8'h0, 8'(IMAGE_HEIGHT), 8'h0,
                              8'(CHANNELS), 8'h0, 8'(FILTERS), 8'h0, 8'(SHIFT_BITS)});
        send("S");
        expect_bytes("start before weights", {"E", 8'h02});
        send("x");
        expect_bytes("unknown command", {"E", 8'h03});
        send("W"); send(8'(FILTERS)); send(0);
        repeat (16) send16(16'h1234);
        expect_bytes("filter out of range", {"E", 8'h01});
        send("W"); send(0);
        #(TIMEOUT * 10.0 + 20_000);
        expect_bytes("weight timeout", {"E", 8'h04});

        // Load every weight tile (random transformed weights).
        for (int f=0; f<FILTERS; f++)
            for (int c=0; c<CHANNELS; c++) begin
                for (int r=0; r<4; r++) for (int k=0; k<4; k++)
                    u_tiles[f][c][r][k] = $signed(16'($urandom_range(0, 400))) - 200;
                ref_load_weight(f, c, u_tiles[f][c]);
                send("W"); send(f); send(c);
                for (int r=0; r<4; r++) for (int k=0; k<4; k++) send16(u_tiles[f][c][r][k]);
                expect_bytes($sformatf("weight f%0d c%0d", f, c), {"K"});
            end
        if (!led[1]) begin $error("LED1 (weights loaded) is off"); errors++; end

        foreach (pixels[i]) pixels[i] = $signed(16'($urandom_range(0, 255))) - 128;
        host_frame("frame 1", 0);
        foreach (pixels[i]) pixels[i] = $signed(16'($urandom_range(0, 255))) - 128;
        pixels[0] = 127; pixels[1] = -128;
        host_frame("frame 2 with gaps", 1);

        // Abandon a frame half way: the bridge times out and resets the core.
        heard.delete();
        send("S");
        for (int i=0; i<10; i++) send16(i);
        #(TIMEOUT * 10.0 + 20_000);
        expect_bytes("frame timeout", {"S", "E", 8'h04});
        send("S");
        expect_bytes("weights cleared by frame timeout", {"E", 8'h02});
        send("P");
        expect_bytes("ping after recovery", {"P", 8'(IMAGE_WIDTH), 8'h0, 8'(IMAGE_HEIGHT), 8'h0,
                                             8'(CHANNELS), 8'h0, 8'(FILTERS), 8'h0, 8'(SHIFT_BITS)});
        if (led[4:2] != 0) begin $error("error LEDs set: %b", led[4:2]); errors++; end

        if (errors == 0) $display("UART BOARD TEST PASSED");
        else $fatal(1, "UART BOARD TEST FAILED (%0d errors)", errors);
        $finish;
    end

    initial begin
        #50ms;
        $fatal(1, "UART BOARD TEST TIMED OUT");
    end
endmodule
