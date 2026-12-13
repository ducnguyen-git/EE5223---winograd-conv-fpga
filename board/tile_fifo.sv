`timescale 1ns / 1ps
// Synchronous FIFO with a registered read port, so Vivado maps the storage to
// block RAM. rd_data is valid the cycle after a read (rd_en && !empty).
module tile_fifo #(
    parameter int WIDTH = 64,
    parameter int DEPTH = 2048          // power of two
)(
    input  logic clk, rst_n,
    input  logic wr_en,
    input  logic [WIDTH-1:0] wr_data,
    input  logic rd_en,
    output logic [WIDTH-1:0] rd_data,
    output logic empty,
    output logic overflow                // sticky: a write found the FIFO full
);
    localparam int AW = $clog2(DEPTH);
    initial if (DEPTH != (1 << AW)) $fatal(1, "tile_fifo DEPTH must be a power of two");

    (* ram_style = "block" *) logic [WIDTH-1:0] mem [0:DEPTH-1];
    logic [AW:0] wr_ptr, rd_ptr;
    logic full;

    assign empty = wr_ptr == rd_ptr;
    assign full = (wr_ptr[AW] != rd_ptr[AW]) && (wr_ptr[AW-1:0] == rd_ptr[AW-1:0]);

    always_ff @(posedge clk) begin
        if (wr_en && !full) mem[wr_ptr[AW-1:0]] <= wr_data;
        if (rd_en && !empty) rd_data <= mem[rd_ptr[AW-1:0]];
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_ptr <= '0;
            rd_ptr <= '0;
            overflow <= 1'b0;
        end else begin
            if (wr_en) begin
                if (full) overflow <= 1'b1;
                else wr_ptr <= wr_ptr + 1'b1;
            end
            if (rd_en && !empty) rd_ptr <= rd_ptr + 1'b1;
        end
    end
endmodule
