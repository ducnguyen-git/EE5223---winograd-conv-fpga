`timescale 1ns / 1ps
// Byte protocol between a UART (valid/ready byte streams) and winograd_stream_top.
// All multi-byte values are little-endian; pixels, weights and outputs are int16.
//
//   Host -> FPGA                         FPGA -> host
//   'P'                                  'P' W:u16 H:u16 C:u16 F:u16 SHIFT:u8   (info)
//   'W' f:u8 c:u8 U[0][0]..U[3][3]       'K'                 weight tile loaded
//                                        'E' 01              filter/channel out of range
//   'S'                                  'S'                 frame started, then
//       H*W*C pixels (row, col, ch)      8 bytes per output tile: y00 y01 y10 y11,
//                                        in winograd_stream_top order (tile-major,
//                                        filter-minor), masked elements = 0, then
//                                        'D' status          frame finished
//                                        'E' 02              not every weight loaded
//   anything else                        'E' 03              unknown command
//   (no byte for TIMEOUT_CYCLES          'E' 04              command abandoned; a
//    in the middle of a command)                             frame also resets the core
//
// status bits: 0 = output FIFO overflow, 1 = UART RX overrun (sticky since reset),
//              2 = a received byte had a framing/parity error during the frame.
// Weights are the transformed tiles U = G g G^T as the core expects them.
module uart_winograd_bridge #(
    parameter int IMAGE_WIDTH = 32,
    parameter int IMAGE_HEIGHT = 32,
    parameter int CHANNELS = 3,
    parameter int FILTERS = 8,
    parameter int SHIFT_BITS = 6,
    parameter int TIMEOUT_CYCLES = 50_000_000      // 0.5 s at 100 MHz
)(
    input  logic clk, rst_n,
    // UART receiver
    input  logic [7:0] rx_data,
    input  logic rx_valid, rx_err, rx_overrun,
    output logic rx_ready,
    // UART transmitter
    output logic [7:0] tx_data,
    output logic tx_valid,
    input  logic tx_ready,
    // winograd_stream_top
    output logic core_rst_n,
    output logic weight_valid,
    input  logic weight_ready,
    output int unsigned weight_filter, weight_channel,
    output logic signed [15:0] weight_tile [0:3][0:3],
    output logic start,
    input  logic start_ready,
    output logic pixel_valid,
    input  logic pixel_ready,
    output logic signed [15:0] pixel_data,
    input  logic out_valid,
    input  logic signed [15:0] y_tile [0:1][0:1],
    input  logic frame_done,
    // board status
    output logic frame_active,
    output logic [2:0] status
);
    localparam int OUT_COLS = IMAGE_WIDTH-2;
    localparam int OUT_ROWS = IMAGE_HEIGHT-2;
    localparam int OUTPUTS = ((OUT_COLS+1)/2)*((OUT_ROWS+1)/2)*FILTERS;
    localparam int PIXELS = IMAGE_WIDTH*IMAGE_HEIGHT*CHANNELS;
    // The core cannot stall its outputs, so the FIFO holds a whole frame.
    localparam int FIFO_DEPTH = 1 << $clog2(OUTPUTS);
    localparam logic [7:0] CMD_PING = "P", CMD_WEIGHT = "W", CMD_START = "S";
    localparam logic [7:0] RSP_OK = "K", RSP_DONE = "D", RSP_ERR = "E";

    typedef enum logic [2:0] {
        S_IDLE, S_W_FILTER, S_W_CHANNEL, S_W_DATA, S_W_LOAD, S_PIXELS, S_DRAIN
    } state_e;
    state_e state;

    // ------------------------------------------------------------ response queue
    logic [7:0] resp [0:9];
    logic [3:0] resp_len, resp_idx;
    logic resp_pending;
    assign resp_pending = resp_idx != resp_len;

    // ---------------------------------------------------------------- tile drain
    logic fifo_rd, fifo_empty, fifo_overflow, rd_pending;
    logic [63:0] fifo_rd_data, tile_shift;
    logic [3:0] tile_bytes;
    logic tile_tx;

    tile_fifo #(.WIDTH(64), .DEPTH(FIFO_DEPTH)) u_fifo (
        .clk(clk), .rst_n(core_rst_n), .wr_en(out_valid),
        .wr_data({y_tile[1][1], y_tile[1][0], y_tile[0][1], y_tile[0][0]}),
        .rd_en(fifo_rd), .rd_data(fifo_rd_data), .empty(fifo_empty),
        .overflow(fifo_overflow));

    assign fifo_rd = !fifo_empty && !rd_pending && tile_bytes == 0;
    // Responses go first: the 'S' acknowledgment always precedes the tiles.
    assign tile_tx = !resp_pending && tile_bytes != 0;
    assign tx_valid = resp_pending || tile_bytes != 0;
    assign tx_data = resp_pending ? resp[resp_idx] : tile_shift[7:0];

    // ------------------------------------------------------------ command side
    logic [7:0] wt_low;
    logic [4:0] wt_byte;
    int unsigned pixel_count;
    logic pixel_low_phase;
    logic [7:0] pixel_low;
    logic frame_finished, frame_rx_err;
    logic [$clog2(TIMEOUT_CYCLES+1)-1:0] idle_cycles;
    logic timeout;
    logic rx_take;

    // A new command waits until the previous reply has left; data bytes of a
    // command are taken immediately (pixels: once the core took the last one).
    always_comb begin
        case (state)
            S_IDLE:                              rx_ready = !resp_pending;
            S_W_FILTER, S_W_CHANNEL, S_W_DATA:   rx_ready = 1'b1;
            S_PIXELS:                            rx_ready = !pixel_valid;
            default:                             rx_ready = 1'b0;
        endcase
    end
    assign rx_take = rx_valid && rx_ready;
    assign timeout = idle_cycles == TIMEOUT_CYCLES;
    assign frame_active = state == S_PIXELS || state == S_DRAIN;
    assign status = {frame_rx_err, rx_overrun, fifo_overflow};
    assign start = state == S_IDLE && rx_take && rx_data == CMD_START && start_ready;

    task automatic reply1(input logic [7:0] b0);
        resp[0] <= b0; resp_len <= 1; resp_idx <= 0;
    endtask
    task automatic reply2(input logic [7:0] b0, input logic [7:0] b1);
        resp[0] <= b0; resp[1] <= b1; resp_len <= 2; resp_idx <= 0;
    endtask

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            resp_len <= 0;
            resp_idx <= 0;
            rd_pending <= 0;
            tile_bytes <= 0;
            tile_shift <= '0;
            core_rst_n <= 0;
            weight_valid <= 0;
            weight_filter <= 0;
            weight_channel <= 0;
            pixel_valid <= 0;
            pixel_data <= '0;
            pixel_count <= 0;
            pixel_low_phase <= 1;
            pixel_low <= '0;
            wt_byte <= 0;
            wt_low <= '0;
            frame_finished <= 0;
            frame_rx_err <= 0;
            idle_cycles <= '0;
            for (int i=0; i<10; i++) resp[i] <= '0;
            for (int r=0; r<4; r++)
                for (int c=0; c<4; c++) weight_tile[r][c] <= '0;
        end else begin
            core_rst_n <= 1;

            // Transmit side.
            if (tx_valid && tx_ready) begin
                if (resp_pending) resp_idx <= resp_idx + 1;
                else begin
                    tile_shift <= tile_shift >> 8;
                    tile_bytes <= tile_bytes - 1;
                end
            end
            if (fifo_rd) rd_pending <= 1;
            if (rd_pending) begin
                rd_pending <= 0;
                tile_shift <= fifo_rd_data;
                tile_bytes <= 8;
            end

            // Inter-byte timeout inside a command.
            if (state == S_IDLE || rx_take || state == S_W_LOAD || state == S_DRAIN)
                idle_cycles <= '0;
            else if (!timeout)
                idle_cycles <= idle_cycles + 1'b1;

            if (frame_done) frame_finished <= 1;
            if (rx_take && rx_err) frame_rx_err <= 1;
            if (pixel_valid && pixel_ready) pixel_valid <= 0;

            case (state)
                S_IDLE: if (rx_take) begin
                    case (rx_data)
                        CMD_PING: begin
                            resp[0] <= CMD_PING;
                            {resp[2], resp[1]} <= 16'(IMAGE_WIDTH);
                            {resp[4], resp[3]} <= 16'(IMAGE_HEIGHT);
                            {resp[6], resp[5]} <= 16'(CHANNELS);
                            {resp[8], resp[7]} <= 16'(FILTERS);
                            resp[9] <= 8'(SHIFT_BITS);
                            resp_len <= 10;
                            resp_idx <= 0;
                        end
                        CMD_WEIGHT: state <= S_W_FILTER;
                        CMD_START:
                            if (start_ready) begin
                                reply1(CMD_START);
                                pixel_count <= 0;
                                pixel_low_phase <= 1;
                                frame_finished <= 0;
                                frame_rx_err <= 0;
                                state <= S_PIXELS;
                            end else reply2(RSP_ERR, 8'h02);
                        default: reply2(RSP_ERR, 8'h03);
                    endcase
                end
                S_W_FILTER: if (rx_take) begin
                    weight_filter <= rx_data;
                    state <= S_W_CHANNEL;
                end
                S_W_CHANNEL: if (rx_take) begin
                    weight_channel <= rx_data;
                    wt_byte <= 0;
                    state <= S_W_DATA;
                end
                S_W_DATA: if (rx_take) begin
                    if (!wt_byte[0]) wt_low <= rx_data;
                    else weight_tile[wt_byte[4:3]][wt_byte[2:1]] <= {rx_data, wt_low};
                    wt_byte <= wt_byte + 1;
                    if (wt_byte == 31) begin
                        if (weight_filter < FILTERS && weight_channel < CHANNELS) begin
                            weight_valid <= 1;
                            state <= S_W_LOAD;
                        end else begin
                            reply2(RSP_ERR, 8'h01);
                            state <= S_IDLE;
                        end
                    end
                end
                S_W_LOAD: if (weight_ready) begin    // weight_valid is high here
                    weight_valid <= 0;
                    reply1(RSP_OK);
                    state <= S_IDLE;
                end
                S_PIXELS: if (rx_take) begin
                    pixel_low_phase <= !pixel_low_phase;
                    if (pixel_low_phase) pixel_low <= rx_data;
                    else begin
                        pixel_data <= {rx_data, pixel_low};
                        pixel_valid <= 1;
                        pixel_count <= pixel_count + 1;
                        if (pixel_count == PIXELS-1) state <= S_DRAIN;
                    end
                end
                S_DRAIN:
                    // Every tile has left once the core is done and the FIFO,
                    // its read register and the byte shifter are empty.
                    if ((frame_finished || frame_done) && fifo_empty && !rd_pending &&
                        !fifo_rd && tile_bytes == 0 && !resp_pending && !pixel_valid) begin
                        reply2(RSP_DONE, {5'b0, status});
                        state <= S_IDLE;
                    end
                default: state <= S_IDLE;
            endcase

            if (timeout && state != S_IDLE) begin
                reply2(RSP_ERR, 8'h04);
                weight_valid <= 0;
                pixel_valid <= 0;
                if (state == S_PIXELS) begin         // abandon the frame
                    core_rst_n <= 0;                  // (clears the weights too)
                    rd_pending <= 0;
                    tile_bytes <= 0;
                end
                state <= S_IDLE;
            end
        end
    end
endmodule
