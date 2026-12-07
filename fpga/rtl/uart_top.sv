`default_nettype none

module uart_top #(
    parameter int CLK_FREQ  = 100_000_000,
    parameter int BAUD_RATE = 921_600
)(
    input  logic             clk,
    input  logic             rst_n,

    // Physical UART pins
    input  logic             rx,
    output logic             tx,

    // Activity & error telemetry
    output logic             rx_valid_pulse,
    output logic             frame_error_pulse,
    output logic             proto_err,
    output logic             err_clear,
    output logic             host_busy,

    // TPU configuration
    output logic [1:0]       act_sel,
    output logic [4:0]       shift_amount,
    output logic [2:0]       leak_shift,

    // TPU weight buffer host write port
    output logic [2:0]       host_wb_wr_addr,
    output logic [7:0][7:0]  host_wb_wr_data,
    output logic             host_wb_wr_en,

    // TPU unified buffer write / read ports
    output logic [2:0]       ub_wr_addr,
    output logic [7:0][7:0]  ub_wr_data,
    output logic             ub_wr_en,
    input  logic             ub_ready,

    output logic [2:0]       ub_rd_addr,
    output logic             ub_rd_en,
    input  logic [7:0][7:0]  ub_rd_data,

    // TPU bias write port
    output logic [2:0]       bias_wr_addr,
    output logic [31:0]      bias_wr_data,
    output logic             bias_wr_en,

    // TPU command interface
    output logic [1:0]       tpu_cmd,
    output logic             tpu_start,
    input  logic             tpu_done,

    // BRAM weight memory write port
    output logic [15:0]      mem_wr_byte_addr,
    output logic [7:0]       mem_wr_byte_data,
    output logic             mem_wr_en,

    // Autonomous weight_loader control
    output logic             loader_start,
    output logic [12:0]      loader_base_word_addr,
    input  logic             loader_done,
    input  logic             loader_busy,
    input  logic             wb_ready,

    // Weight-source mux select & soft reset & cycle counter
    output logic             wb_src_sel,
    output logic             tpu_soft_reset,
    input  logic [31:0]      perf_cycles,
    output logic             perf_read_clear
);

    logic [7:0] rx_data;
    logic       rx_valid;
    logic [7:0] tx_data;
    logic       tx_start;
    logic       tx_busy;

    assign rx_valid_pulse = rx_valid;

    uart_rx #(
        .CLK_FREQ  (CLK_FREQ),
        .BAUD_RATE (BAUD_RATE)
    ) u_uart_rx (
        .clk         (clk),
        .rst_n       (rst_n),
        .rx          (rx),
        .rx_data     (rx_data),
        .rx_valid    (rx_valid),
        .frame_error (frame_error_pulse)
    );

    uart_tx #(
        .CLK_FREQ  (CLK_FREQ),
        .BAUD_RATE (BAUD_RATE)
    ) u_uart_tx (
        .clk      (clk),
        .rst_n    (rst_n),
        .tx_data  (tx_data),
        .tx_start (tx_start),
        .tx       (tx),
        .tx_busy  (tx_busy)
    );

    host_controller u_host_controller (
        .clk                   (clk),
        .rst_n                 (rst_n),
        .rx_data               (rx_data),
        .rx_valid              (rx_valid),
        .tx_data               (tx_data),
        .tx_start              (tx_start),
        .tx_busy               (tx_busy),
        .act_sel               (act_sel),
        .shift_amount          (shift_amount),
        .leak_shift            (leak_shift),
        .host_wb_wr_addr       (host_wb_wr_addr),
        .host_wb_wr_data       (host_wb_wr_data),
        .host_wb_wr_en         (host_wb_wr_en),
        .ub_wr_addr            (ub_wr_addr),
        .ub_wr_data            (ub_wr_data),
        .ub_wr_en              (ub_wr_en),
        .ub_ready              (ub_ready),
        .ub_rd_addr            (ub_rd_addr),
        .ub_rd_en              (ub_rd_en),
        .ub_rd_data            (ub_rd_data),
        .bias_wr_addr          (bias_wr_addr),
        .bias_wr_data          (bias_wr_data),
        .bias_wr_en            (bias_wr_en),
        .tpu_cmd               (tpu_cmd),
        .tpu_start             (tpu_start),
        .tpu_done              (tpu_done),
        .mem_wr_byte_addr      (mem_wr_byte_addr),
        .mem_wr_byte_data      (mem_wr_byte_data),
        .mem_wr_en             (mem_wr_en),
        .loader_start          (loader_start),
        .loader_base_word_addr (loader_base_word_addr),
        .loader_done           (loader_done),
        .loader_busy           (loader_busy),
        .wb_ready              (wb_ready),
        .wb_src_sel            (wb_src_sel),
        .tpu_soft_reset        (tpu_soft_reset),
        .perf_cycles           (perf_cycles),
        .perf_read_clear       (perf_read_clear),
        .proto_err             (proto_err),
        .err_clear             (err_clear),
        .host_busy             (host_busy)
    );

endmodule

`default_nettype wire
