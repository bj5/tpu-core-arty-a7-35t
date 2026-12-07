`default_nettype none

module top_fpga #(
    parameter int CLK_FREQ          = 100_000_000,
    parameter int BAUD_RATE         = 921_600,
    parameter int DEBOUNCE_CYCLES   = 2_000_000,
    parameter int RX_STRETCH_CYCLES = 10_000_000,
    parameter int HB_HALF_CYCLES    = 50_000_000
)(
    input  logic       clk,
    input  logic       btn0_reset,
    input  logic       btn1_start,
    input  logic       rx,
    output logic       tx,
    output logic [3:0] led
);

    // ── Reset Synchronizer (async assert, sync deassert on BTN0) ──
    logic rst_sync_ff1, rst_sync_ff2;
    logic rst_n_physical;
    logic tpu_soft_reset;
    logic tpu_rst_n;

    always_ff @(posedge clk or posedge btn0_reset) begin
        if (btn0_reset) begin
            rst_sync_ff1 <= 1'b0;
            rst_sync_ff2 <= 1'b0;
        end else begin
            rst_sync_ff1 <= 1'b1;
            rst_sync_ff2 <= rst_sync_ff1;
        end
    end

    assign rst_n_physical = rst_sync_ff2;
    assign tpu_rst_n      = rst_n_physical & ~tpu_soft_reset;

    // ── Host / UART / BRAM / TPU Interconnect ────────────────────
    logic             rx_valid_pulse;
    logic             frame_error_pulse;
    logic             proto_err;
    logic             err_clear;
    logic             host_busy;

    logic [1:0]       act_sel;
    logic [4:0]       shift_amount;
    logic [2:0]       leak_shift;

    logic [2:0]       host_wb_wr_addr;
    logic [7:0][7:0]  host_wb_wr_data;
    logic             host_wb_wr_en;

    logic [2:0]       loader_wb_wr_addr;
    logic [7:0][7:0]  loader_wb_wr_data;
    logic             loader_wb_wr_en;

    logic [2:0]       wb_wr_addr;
    logic [7:0][7:0]  wb_wr_data;
    logic             wb_wr_en;
    logic             wb_ready;
    logic             wb_src_sel;

    logic [2:0]       ub_wr_addr;
    logic [7:0][7:0]  ub_wr_data;
    logic             ub_wr_en;
    logic             ub_ready;

    logic [2:0]       ub_rd_addr;
    logic             ub_rd_en;
    logic [7:0][7:0]  ub_rd_data;

    logic [2:0]       bias_wr_addr;
    logic [31:0]      bias_wr_data;
    logic             bias_wr_en;

    logic [1:0]       host_tpu_cmd;
    logic             host_tpu_start;
    logic [1:0]       tpu_cmd;
    logic             tpu_start;
    logic             tpu_done;

    logic [15:0]      mem_wr_byte_addr;
    logic [7:0]       mem_wr_byte_data;
    logic             mem_wr_en;
    logic [12:0]      mem_rd_word_addr;
    logic             mem_rd_en;
    logic [63:0]      mem_rd_word_data;

    logic             loader_start;
    logic [12:0]      loader_base_word_addr;
    logic             loader_done;
    logic             loader_busy;

    logic             fsm_busy;
    logic [31:0]      perf_cycles;
    logic             perf_read_clear;

    // ── Physical BTN1 Debounce & Gated COMPUTE Trigger ───────────
    localparam int DEB_W = (DEBOUNCE_CYCLES > 1) ? $clog2(DEBOUNCE_CYCLES + 1) : 1;

    logic             btn1_sync1, btn1_sync2;
    logic             btn1_stable, btn1_stable_d;
    logic [DEB_W-1:0] btn1_deb_cnt;
    logic             btn1_pulse;

    always_ff @(posedge clk) begin
        if (!rst_n_physical) begin
            btn1_sync1    <= 1'b0;
            btn1_sync2    <= 1'b0;
            btn1_stable   <= 1'b0;
            btn1_stable_d <= 1'b0;
            btn1_deb_cnt  <= '0;
        end else begin
            btn1_sync1    <= btn1_start;
            btn1_sync2    <= btn1_sync1;
            btn1_stable_d <= btn1_stable;

            if (btn1_sync2 != btn1_stable) begin
                if (btn1_deb_cnt == DEB_W'(DEBOUNCE_CYCLES - 1)) begin
                    btn1_stable  <= btn1_sync2;
                    btn1_deb_cnt <= '0;
                end else begin
                    btn1_deb_cnt <= btn1_deb_cnt + DEB_W'(1);
                end
            end else begin
                btn1_deb_cnt <= '0;
            end
        end
    end

    assign btn1_pulse = btn1_stable && !btn1_stable_d &&
                        !fsm_busy && !loader_busy && !host_busy;

    assign tpu_start = host_tpu_start | btn1_pulse;
    assign tpu_cmd   = host_tpu_start ? host_tpu_cmd : 2'b00; // CMD_COMPUTE

    // ── Weight Buffer Write-Port Mux ─────────────────────────────
    assign wb_wr_addr = wb_src_sel ? loader_wb_wr_addr : host_wb_wr_addr;
    assign wb_wr_data = wb_src_sel ? loader_wb_wr_data : host_wb_wr_data;
    assign wb_wr_en   = wb_src_sel ? loader_wb_wr_en   : host_wb_wr_en;

    // ── UART + Protocol Controller ───────────────────────────────
    uart_top #(
        .CLK_FREQ  (CLK_FREQ),
        .BAUD_RATE (BAUD_RATE)
    ) u_uart_top (
        .clk                   (clk),
        .rst_n                 (rst_n_physical),
        .rx                    (rx),
        .tx                    (tx),
        .rx_valid_pulse        (rx_valid_pulse),
        .frame_error_pulse     (frame_error_pulse),
        .proto_err             (proto_err),
        .err_clear             (err_clear),
        .host_busy             (host_busy),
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
        .tpu_cmd               (host_tpu_cmd),
        .tpu_start             (host_tpu_start),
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
        .perf_read_clear       (perf_read_clear)
    );

    // ── 64 KB BRAM Weight Memory ─────────────────────────────────
    weight_mem #(
        .DEPTH_WORDS (8192)
    ) u_weight_mem (
        .clk          (clk),
        .wr_byte_addr (mem_wr_byte_addr),
        .wr_byte_data (mem_wr_byte_data),
        .wr_en        (mem_wr_en),
        .rd_word_addr (mem_rd_word_addr),
        .rd_en        (mem_rd_en),
        .rd_word_data (mem_rd_word_data)
    );

    // ── Autonomous Weight Loader (10 cycles/tile) ────────────────
    weight_loader u_weight_loader (
        .clk            (clk),
        .rst_n          (rst_n_physical),
        .start          (loader_start),
        .base_word_addr (loader_base_word_addr),
        .mem_rd_addr    (mem_rd_word_addr),
        .mem_rd_en      (mem_rd_en),
        .mem_rd_data    (mem_rd_word_data),
        .wb_ready       (wb_ready),
        .wb_wr_addr     (loader_wb_wr_addr),
        .wb_wr_data     (loader_wb_wr_data),
        .wb_wr_en       (loader_wb_wr_en),
        .busy           (loader_busy),
        .done           (loader_done)
    );

    // ── TPU Core (Unmodified rtl/top.sv) ─────────────────────────
    top #(
        .ROWS   (8),
        .COLS   (8),
        .DATA_W (8),
        .ACC_W  (32)
    ) u_tpu (
        .clk          (clk),
        .rst_n        (tpu_rst_n),
        .wb_wr_addr   (wb_wr_addr),
        .wb_wr_data   (wb_wr_data),
        .wb_wr_en     (wb_wr_en),
        .ub_wr_addr   (ub_wr_addr),
        .ub_wr_data   (ub_wr_data),
        .ub_wr_en     (ub_wr_en),
        .ub_rd_addr   (ub_rd_addr),
        .ub_rd_en     (ub_rd_en),
        .ub_rd_data   (ub_rd_data),
        .bias_wr_addr (bias_wr_addr),
        .bias_wr_data (bias_wr_data),
        .bias_wr_en   (bias_wr_en),
        .cmd          (tpu_cmd),
        .start        (tpu_start),
        .done         (tpu_done),
        .act_sel      (act_sel),
        .shift_amount (shift_amount),
        .leak_shift   (leak_shift),
        .wb_ready     (wb_ready),
        .ub_ready     (ub_ready)
    );

    // ── FSM Busy Flag & Hardware Cycle Counter ───────────────────
    always_ff @(posedge clk) begin
        if (!tpu_rst_n) begin
            fsm_busy <= 1'b0;
        end else if (tpu_start) begin
            fsm_busy <= 1'b1;
        end else if (tpu_done) begin
            fsm_busy <= 1'b0;
        end
    end

    always_ff @(posedge clk) begin
        if (!rst_n_physical || perf_read_clear) begin
            perf_cycles <= 32'd0;
        end else if (fsm_busy || loader_busy) begin
            perf_cycles <= perf_cycles + 32'd1;
        end
    end

    // ── Status LEDs (busy / RX activity / error / heartbeat) ─────
    localparam int RX_W = (RX_STRETCH_CYCLES > 1) ? $clog2(RX_STRETCH_CYCLES + 1) : 1;
    localparam int HB_W = (HB_HALF_CYCLES > 1)    ? $clog2(HB_HALF_CYCLES + 1)    : 1;

    logic [RX_W-1:0] rx_stretch_cnt;
    logic [HB_W-1:0] hb_cnt;
    logic            hb_led;
    logic            err_sticky;
    logic            fsm_busy_led;

    always_ff @(posedge clk) begin
        if (!rst_n_physical) begin
            rx_stretch_cnt <= '0;
            hb_cnt         <= '0;
            hb_led         <= 1'b0;
            err_sticky     <= 1'b0;
            fsm_busy_led   <= 1'b0;
        end else begin
            fsm_busy_led <= fsm_busy || loader_busy;

            if (rx_valid_pulse) begin
                rx_stretch_cnt <= RX_W'(RX_STRETCH_CYCLES - 1);
            end else if (rx_stretch_cnt != '0) begin
                rx_stretch_cnt <= rx_stretch_cnt - RX_W'(1);
            end

            if (err_clear) begin
                err_sticky <= 1'b0;
            end else if (frame_error_pulse || proto_err) begin
                err_sticky <= 1'b1;
            end

            if (hb_cnt == HB_W'(HB_HALF_CYCLES - 1)) begin
                hb_cnt <= '0;
                hb_led <= ~hb_led;
            end else begin
                hb_cnt <= hb_cnt + HB_W'(1);
            end
        end
    end

    assign led[0] = fsm_busy_led;
    assign led[1] = (rx_stretch_cnt != '0);
    assign led[2] = err_sticky;
    assign led[3] = hb_led;

endmodule

`default_nettype wire
