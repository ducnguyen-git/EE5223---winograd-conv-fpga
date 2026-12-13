// UART settings shared by uart_rx/uart_tx/uart_baud_gen.
// Ported from github.com/lthnh/TangNano20k-UART (Tang Nano 20K, 27 MHz) to the
// Nexys A7 (Artix-7, 100 MHz). Defaults are 115200 baud, 8N1, 16x oversampling.
package uart_pkg;
  typedef enum logic [1:0] {NONE, ODD, EVEN} parity_bit_e;
  typedef enum logic [1:0] {RX_IDLE, RX_DATA, RX_PARITY, RX_STOP} rx_state_e;
  localparam int unsigned DATA_WIDTH = 8;
  localparam parity_bit_e PARITY_BIT = NONE;
  localparam int unsigned STOP_WIDTH = 1;
  localparam int unsigned BAUD_RATE = 115_200;
  localparam int unsigned XTAL_FREQ = 100_000_000;
  localparam int unsigned OVERSAMPLING_RATE = 16;
  localparam logic START_SIG = 1'b0;
  localparam logic STOP_SIG = 1'b1;
  localparam logic IDLE_SIG = 1'b1;

  // The original returned 'Z for NONE; a constant keeps synthesis free of
  // tristate warnings (the result is never used when parity is off).
  function automatic logic calc_parity(parity_bit_e cfg, logic [7:0] data);
    case (cfg)
      EVEN:    return ^data;
      ODD:     return ~^data;
      default: return 1'b0;
    endcase
  endfunction
endpackage
