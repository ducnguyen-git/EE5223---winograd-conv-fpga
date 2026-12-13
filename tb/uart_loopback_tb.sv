`timescale 1ns / 1ps
// UART RX/TX unit test (rtl/uart). A serial model drives uart_rx with bytes at
// the nominal baud rate and at +/-2.5% off, back to back and with gaps, and
// decodes what uart_tx sends. Also checks the RX overrun flag.
module uart_loopback_tb;
    localparam int CLK_FREQ = 100_000_000;
    localparam int BAUD = 1_000_000;
    localparam int OS = 10;
    localparam real BIT_NS = 1.0e9 / BAUD;

    logic clk = 0;
    always #5 clk = ~clk;
    logic rst_n = 0;
    logic tx_tick, rx_tick;
    logic line_in = 1, line_out;
    logic [7:0] rx_data, tx_data;
    logic rx_valid, rx_ready = 1, rx_err, rx_overrun, tx_valid = 0, tx_ready;

    uart_baud_gen #(.XTAL_FREQ(CLK_FREQ), .BAUD_RATE(BAUD), .OVERSAMPLING_RATE(OS)) u_baud (.*);
    uart_rx #(.OVERSAMPLING_RATE(OS)) u_rx (.clk, .rst_n, .rx_tick, .rx(line_in), .rx_data,
        .rx_err, .rx_valid, .rx_ready, .rx_overrun);
    uart_tx u_tx (.clk, .rst_n, .tx_tick, .tx_data, .tx_valid, .tx_ready, .tx(line_out));

    int errors = 0;
    byte unsigned got[$], heard[$];

    always @(posedge clk) if (rx_valid && rx_ready) begin
        if (rx_err) begin $error("framing error on byte %02h", rx_data); errors++; end
        got.push_back(rx_data);
    end

    // Serial decoder for the TX line, sampling mid-bit at the nominal rate.
    initial forever begin
        byte unsigned b;
        @(negedge line_out);
        #(BIT_NS * 1.5);
        for (int i=0; i<8; i++) begin b[i] = line_out; #(BIT_NS); end
        if (line_out !== 1) begin $error("TX stop bit missing"); errors++; end
        heard.push_back(b);
    end

    task automatic send_serial(input byte unsigned b, input real bit_ns, input real gap_ns = 0);
        line_in = 0; #(bit_ns);
        for (int i=0; i<8; i++) begin line_in = b[i]; #(bit_ns); end
        line_in = 1; #(bit_ns + gap_ns);
    endtask

    task automatic check_rx(input real scale, input int gaps);
        byte unsigned sent[$];
        got.delete();
        for (int i=0; i<40; i++) begin
            byte unsigned b = (i == 0) ? 8'h00 : (i == 1) ? 8'hFF : 8'($urandom);
            sent.push_back(b);
            send_serial(b, BIT_NS * scale, gaps ? real'($urandom_range(0, 3)) * BIT_NS / 2 : 0);
        end
        #(BIT_NS * 2);
        if (got != sent) begin
            $error("RX mismatch at %.3fx bit time (gaps %0d): got %0d bytes", scale, gaps, got.size());
            errors++;
        end else $display("PASS rx %0d bytes, bit time x%.3f, gaps %0d", sent.size(), scale, gaps);
    endtask

    initial begin
        repeat (5) @(posedge clk);
        rst_n = 1;
        repeat (5) @(posedge clk);
        check_rx(1.0, 0);
        check_rx(0.975, 0);
        check_rx(1.025, 0);
        check_rx(1.0, 1);

        // TX: 64 bytes back to back through the valid/ready handshake.
        begin
            byte unsigned sent[$];
            heard.delete();
            for (int i=0; i<64; i++) begin
                automatic byte unsigned b = 8'($urandom);
                sent.push_back(b);
                @(negedge clk);
                tx_data = b;
                tx_valid = 1;
                do @(posedge clk); while (!tx_ready);
                @(negedge clk);
                tx_valid = 0;
            end
            wait (tx_ready);
            #(BIT_NS * 12);
            if (heard != sent) begin
                $error("TX mismatch: heard %0d of %0d bytes", heard.size(), sent.size());
                errors++;
            end else $display("PASS tx %0d bytes", sent.size());
        end

        // Overrun: hold rx_ready low across two bytes; the first is kept.
        rx_ready = 0;
        got.delete();
        send_serial(8'hA5, BIT_NS);
        send_serial(8'h5A, BIT_NS);
        #(BIT_NS);
        if (!rx_overrun || !rx_valid || rx_data != 8'hA5) begin
            $error("overrun not reported correctly"); errors++;
        end else $display("PASS overrun flagged, first byte kept");
        rx_ready = 1;

        if (errors == 0) $display("UART LOOPBACK TEST PASSED");
        else $fatal(1, "UART LOOPBACK TEST FAILED (%0d errors)", errors);
        $finish;
    end
endmodule
