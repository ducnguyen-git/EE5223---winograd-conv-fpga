`timescale 1ns / 1ps
// File-driven harness for real images (used by python/cifar10_verify.py).
// Loads transformed weights once, streams NUM_IMAGES raster frames through
// winograd_stream_top and dumps every valid output pixel to a text file.
//
// Plusargs:
//   +VECTOR_DIR=<dir>   directory with pixels.hex and weights.hex (default "tb")
//   +NUM_IMAGES=<n>     frames to stream (default 1)
//   +GAPS=1             insert pseudo-random idle cycles between pixels
// Output: <VECTOR_DIR>/rtl_output.txt, one line "image filter row col value".
module cifar_stream_tb;
    parameter IMAGE_WIDTH = 32;
    parameter IMAGE_HEIGHT = 32;
    parameter CHANNELS = 3;
    parameter FILTERS = 8;
    parameter SHIFT_BITS = 6;
    localparam OUT_COLS = IMAGE_WIDTH-2;
    localparam OUT_ROWS = IMAGE_HEIGHT-2;
    localparam TILE_COLS = (OUT_COLS+1)/2;
    localparam TILE_ROWS = (OUT_ROWS+1)/2;
    localparam OUTPUTS = TILE_COLS*TILE_ROWS*FILTERS;

    logic clk = 0;
    always #5 clk = ~clk;
    logic rst_n = 0, weight_valid = 0, weight_ready, start = 0, start_ready;
    logic pixel_valid = 0, pixel_ready, out_valid, frame_done;
    int unsigned weight_filter = 0, weight_channel = 0, out_filter, out_row, out_col;
    logic signed [15:0] weight_tile [0:3][0:3], pixel_data;
    logic signed [15:0] y_tile [0:1][0:1];
    logic out_mask [0:1][0:1];

    winograd_stream_top #(.IMAGE_WIDTH(IMAGE_WIDTH), .IMAGE_HEIGHT(IMAGE_HEIGHT),
                          .CHANNELS(CHANNELS), .FILTERS(FILTERS),
                          .SHIFT_BITS(SHIFT_BITS)) dut (.*);

    string vector_dir;
    int num_images = 1, gaps = 0, image_id = 0, tiles_seen = 0, frames_done = 0;
    int fd_pix, fd_wt, fd_out;
    int unsigned lfsr = 32'h1234_5678;

    // Record every real output pixel (masked border elements are skipped).
    always @(posedge clk) begin
        if (rst_n && out_valid) begin
            for (int r=0; r<2; r++)
                for (int c=0; c<2; c++)
                    if (out_mask[r][c])
                        $fdisplay(fd_out, "%0d %0d %0d %0d %0d", image_id, out_filter,
                                  int'(out_row)+r, int'(out_col)+c, y_tile[r][c]);
            tiles_seen++;
        end
        if (rst_n && frame_done) frames_done++;
    end

    function automatic logic [15:0] read_word(input int fd, input string what);
        logic [15:0] value;
        if ($fscanf(fd, "%h", value) != 1) $fatal(1, "Ran out of data in %s", what);
        return value;
    endfunction

    task automatic send_pixel(input logic signed [15:0] value);
        if (gaps != 0) begin
            lfsr = lfsr ^ (lfsr << 13);
            lfsr = lfsr ^ (lfsr >> 17);
            lfsr = lfsr ^ (lfsr << 5);
            if (lfsr[2:0] == 0) repeat (int'(lfsr[5:4])+1) @(negedge clk);
        end
        pixel_data = value;
        pixel_valid = 1;
        do @(posedge clk); while (!pixel_ready);
        @(negedge clk);
        pixel_valid = 0;
    endtask

    initial begin
        if (!$value$plusargs("VECTOR_DIR=%s", vector_dir)) vector_dir = "tb";
        void'($value$plusargs("NUM_IMAGES=%d", num_images));
        void'($value$plusargs("GAPS=%d", gaps));
        fd_pix = $fopen({vector_dir, "/pixels.hex"}, "r");
        fd_wt = $fopen({vector_dir, "/weights.hex"}, "r");
        fd_out = $fopen({vector_dir, "/rtl_output.txt"}, "w");
        if (fd_pix == 0 || fd_wt == 0 || fd_out == 0)
            $fatal(1, "Cannot open pixels.hex / weights.hex / rtl_output.txt in %s", vector_dir);

        repeat (2) @(negedge clk);
        rst_n = 1;
        @(negedge clk);
        // weights.hex: filter-major, then channel, then 16 U values row-major.
        for (int f=0; f<FILTERS; f++) begin
            for (int ch=0; ch<CHANNELS; ch++) begin
                weight_filter = f;
                weight_channel = ch;
                for (int r=0; r<4; r++)
                    for (int c=0; c<4; c++) weight_tile[r][c] = read_word(fd_wt, "weights.hex");
                weight_valid = 1;
                do @(posedge clk); while (!weight_ready);
                @(negedge clk);
                weight_valid = 0;
            end
        end
        $fclose(fd_wt);

        // pixels.hex: image-major, raster order (row, col, channel).
        for (int img=0; img<num_images; img++) begin
            image_id = img;
            tiles_seen = 0;
            start = 1;
            do @(posedge clk); while (!start_ready);
            @(negedge clk);
            start = 0;
            for (int row=0; row<IMAGE_HEIGHT; row++)
                for (int col=0; col<IMAGE_WIDTH; col++)
                    for (int ch=0; ch<CHANNELS; ch++)
                        send_pixel(read_word(fd_pix, "pixels.hex"));
            while (frames_done != img+1) @(negedge clk);
            if (tiles_seen != OUTPUTS)
                $fatal(1, "Image %0d: got %0d output tiles, expected %0d", img, tiles_seen, OUTPUTS);
        end
        $fclose(fd_pix);
        $fclose(fd_out);
        $display("DONE: streamed %0d image(s) %0dx%0dx%0d through %0d filter(s), %0d cycles",
                 num_images, IMAGE_WIDTH, IMAGE_HEIGHT, CHANNELS, FILTERS, $time/10);
        $finish;
    end
endmodule
