`default_nettype none

module host_controller (
    input  logic             clk,
    input  logic             rst_n,

    // UART RX / TX interfaces
    input  logic [7:0]       rx_data,
    input  logic             rx_valid,
    output logic [7:0]       tx_data,
    output logic             tx_start,
    input  logic             tx_busy,

    // TPU configuration
    output logic [1:0]       act_sel,
    output logic [4:0]       shift_amount,
    output logic [2:0]       leak_shift,

    // TPU weight buffer host write port (legacy OP_WRITE_WEIGHT)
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

    // BRAM weight memory write port (OP_WRITE_WEIGHT_BULK)
    output logic [15:0]      mem_wr_byte_addr,
    output logic [7:0]       mem_wr_byte_data,
    output logic             mem_wr_en,

    // Autonomous weight_loader control (OP_LOAD_WEIGHT_TILE)
    output logic             loader_start,
    output logic [12:0]      loader_base_word_addr,
    input  logic             loader_done,
    input  logic             loader_busy,
    input  logic             wb_ready,

    // Registered mux select for TPU wb_wr_* (0=host UART, 1=weight_loader)
    output logic             wb_src_sel,

    // Reset, performance counter, and status
    output logic             tpu_soft_reset,
    input  logic [31:0]      perf_cycles,
    output logic             perf_read_clear,
    output logic             proto_err,
    output logic             err_clear,
    output logic             host_busy
);

    // ── Protocol Opcodes & ACKs ───────────────────────────────────
    localparam logic [7:0] OP_SET_CONFIG        = 8'h01,
                           OP_WRITE_ACTIVATION  = 8'h02,
                           OP_WRITE_BIAS        = 8'h03,
                           OP_EXEC              = 8'h04,
                           OP_READ_RESULT       = 8'h05,
                           OP_RESET             = 8'h06,
                           OP_PING              = 8'h07,
                           OP_WRITE_WEIGHT_BULK = 8'h08,
                           OP_WRITE_WEIGHT      = 8'h09,
                           OP_LOAD_WEIGHT_TILE  = 8'h0A,
                           OP_READ_CYCLES       = 8'h0B;

    localparam logic [7:0] ACK_OK   = 8'hAA,
                           ACK_ERR  = 8'hEE,
                           ACK_PING = 8'hA5;

    typedef enum logic [4:0] {
        ST_IDLE          = 5'd0,
        ST_RX_LEN        = 5'd1,
        ST_RX_PAYLOAD    = 5'd2,
        ST_DRAIN_ERR     = 5'd3,
        ST_COMMIT_WAIT   = 5'd4,
        ST_EXEC_PULSE    = 5'd5,
        ST_EXEC_WAIT     = 5'd6,
        ST_LOADER_PULSE  = 5'd7,
        ST_LOADER_WAIT   = 5'd8,
        ST_SOFT_RESET    = 5'd9,
        ST_LATCH_CYCLES  = 5'd10,
        ST_RD_ISSUE      = 5'd11,
        ST_RD_CAPTURE    = 5'd12,
        ST_TX_LAUNCH     = 5'd13,
        ST_TX_WAIT       = 5'd14,
        ST_TX_ACK_LAUNCH = 5'd15,
        ST_TX_ACK_WAIT   = 5'd16
    } state_t;

    state_t      state;
    logic [7:0]  cur_opcode;
    logic [7:0]  payload_len;
    logic [7:0]  rem_len;
    logic [7:0]  byte_idx;

    logic [2:0]  col_idx;
    logic [2:0]  sub_cnt;
    logic [3:0]  tx_cols_rem;
    logic [3:0]  tx_len;
    logic [7:0]  ack_byte;
    logic        burst_mode;

    logic [7:0][7:0] col_buf;
    logic [3:0][7:0] bias_buf;
    logic [15:0]     mem_addr;
    logic [1:0]      reset_cnt;

    // Registered single-cycle write strobes (for streaming burst writes)
    logic            reg_ub_wr_en;
    logic [2:0]      reg_ub_wr_addr;
    logic [7:0][7:0] reg_ub_wr_data;

    logic            reg_wb_wr_en;
    logic [2:0]      reg_wb_wr_addr;
    logic [7:0][7:0] reg_wb_wr_data;

    logic            reg_bias_wr_en;
    logic [2:0]      reg_bias_wr_addr;
    logic [31:0]     reg_bias_wr_data;

    logic            reg_mem_wr_en;
    logic [15:0]     reg_mem_wr_addr;
    logic [7:0]      reg_mem_wr_data;

    assign host_busy        = (state != ST_IDLE);
    assign ub_wr_en         = reg_ub_wr_en & ub_ready;
    assign ub_wr_addr       = reg_ub_wr_addr;
    assign ub_wr_data       = reg_ub_wr_data;
    assign host_wb_wr_en    = reg_wb_wr_en;
    assign host_wb_wr_addr  = reg_wb_wr_addr;
    assign host_wb_wr_data  = reg_wb_wr_data;
    assign bias_wr_en       = reg_bias_wr_en;
    assign bias_wr_addr     = reg_bias_wr_addr;
    assign bias_wr_data     = reg_bias_wr_data;
    assign mem_wr_en        = reg_mem_wr_en;
    assign mem_wr_byte_addr = reg_mem_wr_addr;
    assign mem_wr_byte_data = reg_mem_wr_data;

    assign ub_rd_en         = (state == ST_RD_ISSUE);
    assign ub_rd_addr       = col_idx;
    assign tpu_start        = (state == ST_EXEC_PULSE);
    assign loader_start     = (state == ST_LOADER_PULSE) && wb_ready && !loader_busy;
    assign tpu_soft_reset   = (state == ST_SOFT_RESET);
    assign perf_read_clear  = (state == ST_LATCH_CYCLES);

    always_comb begin
        tx_start = 1'b0;
        tx_data  = 8'h00;
        if (state == ST_TX_LAUNCH && !tx_busy) begin
            tx_start = 1'b1;
            tx_data  = col_buf[sub_cnt];
        end else if (state == ST_TX_ACK_LAUNCH && !tx_busy) begin
            tx_start = 1'b1;
            tx_data  = ack_byte;
        end
    end

    // Validate (opcode, len) combination
    function automatic logic is_valid_cmd_len(input logic [7:0] op, input logic [7:0] len);
        case (op)
            OP_SET_CONFIG:        return (len == 8'd3);
            OP_WRITE_ACTIVATION:  return (len == 8'd9) || (len == 8'd64);
            OP_WRITE_BIAS:        return (len == 8'd5) || (len == 8'd32);
            OP_EXEC:              return (len == 8'd1);
            OP_READ_RESULT:       return (len == 8'd0) || (len == 8'd1);
            OP_RESET:             return (len == 8'd0);
            OP_PING:              return (len == 8'd0);
            OP_WRITE_WEIGHT_BULK: return (len >= 8'd3);
            OP_WRITE_WEIGHT:      return (len == 8'd9) || (len == 8'd64);
            OP_LOAD_WEIGHT_TILE:  return (len == 8'd2);
            OP_READ_CYCLES:       return (len == 8'd0);
            default:              return 1'b0;
        endcase
    endfunction

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state                 <= ST_IDLE;
            cur_opcode            <= 8'h00;
            payload_len           <= 8'd0;
            rem_len               <= 8'd0;
            byte_idx              <= 8'd0;
            col_idx               <= 3'd0;
            sub_cnt               <= 3'd0;
            tx_cols_rem           <= 4'd0;
            tx_len                <= 4'd0;
            ack_byte              <= ACK_OK;
            burst_mode            <= 1'b0;

            col_buf               <= '0;
            bias_buf              <= '0;
            mem_addr              <= 16'd0;
            reset_cnt             <= 2'd0;

            act_sel               <= 2'd0;
            shift_amount          <= 5'd0;
            leak_shift            <= 3'd0;
            tpu_cmd               <= 2'd0;
            loader_base_word_addr <= 13'd0;
            wb_src_sel            <= 1'b0;

            reg_ub_wr_en          <= 1'b0;
            reg_ub_wr_addr        <= 3'd0;
            reg_ub_wr_data        <= '0;
            reg_wb_wr_en          <= 1'b0;
            reg_wb_wr_addr        <= 3'd0;
            reg_wb_wr_data        <= '0;
            reg_bias_wr_en        <= 1'b0;
            reg_bias_wr_addr      <= 3'd0;
            reg_bias_wr_data      <= 32'd0;
            reg_mem_wr_en         <= 1'b0;
            reg_mem_wr_addr       <= 16'd0;
            reg_mem_wr_data       <= 8'd0;

            proto_err             <= 1'b0;
            err_clear             <= 1'b0;
        end else begin
            // Default 1-cycle strobes low
            reg_ub_wr_en   <= 1'b0;
            reg_wb_wr_en   <= 1'b0;
            reg_bias_wr_en <= 1'b0;
            reg_mem_wr_en  <= 1'b0;
            proto_err      <= 1'b0;
            err_clear      <= 1'b0;

            case (state)
                ST_IDLE: begin
                    if (rx_valid) begin
                        cur_opcode <= rx_data;
                        // Latch weight-source mux select at opcode capture
                        if (rx_data == OP_WRITE_WEIGHT) begin
                            wb_src_sel <= 1'b0;
                        end else if (rx_data == OP_LOAD_WEIGHT_TILE) begin
                            wb_src_sel <= 1'b1;
                        end
                        state <= ST_RX_LEN;
                    end
                end

                ST_RX_LEN: begin
                    if (rx_valid) begin
                        payload_len <= rx_data;
                        rem_len     <= rx_data;
                        byte_idx    <= 8'd0;
                        sub_cnt     <= 3'd0;
                        col_idx     <= 3'd0;
                        burst_mode  <= 1'b0;

                        if (!is_valid_cmd_len(cur_opcode, rx_data)) begin
                            proto_err <= 1'b1;
                            ack_byte  <= ACK_ERR;
                            if (rx_data == 8'd0) begin
                                state <= ST_TX_ACK_LAUNCH;
                            end else begin
                                state <= ST_DRAIN_ERR;
                            end
                        end else if (rx_data == 8'd0) begin
                            case (cur_opcode)
                                OP_PING: begin
                                    ack_byte <= ACK_PING;
                                    state    <= ST_TX_ACK_LAUNCH;
                                end
                                OP_RESET: begin
                                    reset_cnt <= 2'd0;
                                    err_clear <= 1'b1;
                                    state     <= ST_SOFT_RESET;
                                end
                                OP_READ_RESULT: begin
                                    col_idx     <= 3'd0;
                                    tx_cols_rem <= 4'd8;
                                    ack_byte    <= ACK_OK;
                                    state       <= ST_RD_ISSUE;
                                end
                                OP_READ_CYCLES: begin
                                    state <= ST_LATCH_CYCLES;
                                end
                                default: begin
                                    proto_err <= 1'b1;
                                    ack_byte  <= ACK_ERR;
                                    state     <= ST_TX_ACK_LAUNCH;
                                end
                            endcase
                        end else begin
                            if ((cur_opcode == OP_WRITE_ACTIVATION || cur_opcode == OP_WRITE_WEIGHT) &&
                                (rx_data == 8'd64)) begin
                                burst_mode <= 1'b1;
                            end else if (cur_opcode == OP_WRITE_BIAS && rx_data == 8'd32) begin
                                burst_mode <= 1'b1;
                            end
                            state <= ST_RX_PAYLOAD;
                        end
                    end
                end

                ST_DRAIN_ERR: begin
                    if (rx_valid) begin
                        if (rem_len == 8'd1) begin
                            ack_byte <= ACK_ERR;
                            state    <= ST_TX_ACK_LAUNCH;
                        end else begin
                            rem_len <= rem_len - 8'd1;
                        end
                    end
                end

                ST_RX_PAYLOAD: begin
                    if (rx_valid) begin
                        byte_idx <= byte_idx + 8'd1;
                        rem_len  <= rem_len - 8'd1;

                        case (cur_opcode)
                            OP_SET_CONFIG: begin
                                if (byte_idx == 8'd0) act_sel      <= rx_data[1:0];
                                if (byte_idx == 8'd1) shift_amount <= rx_data[4:0];
                                if (byte_idx == 8'd2) leak_shift   <= rx_data[2:0];
                                if (rem_len == 8'd1) begin
                                    ack_byte <= ACK_OK;
                                    state    <= ST_TX_ACK_LAUNCH;
                                end
                            end

                            OP_EXEC: begin
                                tpu_cmd <= rx_data[1:0];
                                state   <= ST_EXEC_PULSE;
                            end

                            OP_READ_RESULT: begin
                                col_idx     <= rx_data[2:0];
                                tx_cols_rem <= 4'd1;
                                ack_byte    <= ACK_OK;
                                state       <= ST_RD_ISSUE;
                            end

                            OP_LOAD_WEIGHT_TILE: begin
                                if (byte_idx == 8'd0) begin
                                    loader_base_word_addr[7:0] <= rx_data;
                                end else begin
                                    loader_base_word_addr[12:8] <= rx_data[4:0];
                                    state <= ST_LOADER_PULSE;
                                end
                            end

                            OP_WRITE_ACTIVATION: begin
                                if (!burst_mode && (byte_idx == 8'd0)) begin
                                    col_idx <= rx_data[2:0];
                                    sub_cnt <= 3'd0;
                                end else begin
                                    col_buf[sub_cnt] <= rx_data;
                                    if (sub_cnt == 3'd7) begin
                                        reg_ub_wr_en         <= 1'b1;
                                        reg_ub_wr_addr       <= col_idx;
                                        reg_ub_wr_data       <= {rx_data, col_buf[6], col_buf[5], col_buf[4],
                                                                 col_buf[3], col_buf[2], col_buf[1], col_buf[0]};
                                        col_idx              <= col_idx + 3'd1;
                                        sub_cnt              <= 3'd0;
                                    end else begin
                                        sub_cnt <= sub_cnt + 3'd1;
                                    end
                                    if (rem_len == 8'd1) begin
                                        ack_byte <= ACK_OK;
                                        state    <= ST_COMMIT_WAIT;
                                    end
                                end
                            end

                            OP_WRITE_WEIGHT: begin
                                if (!burst_mode && (byte_idx == 8'd0)) begin
                                    col_idx <= rx_data[2:0];
                                    sub_cnt <= 3'd0;
                                end else begin
                                    col_buf[sub_cnt] <= rx_data;
                                    if (sub_cnt == 3'd7) begin
                                        reg_wb_wr_en         <= 1'b1;
                                        reg_wb_wr_addr       <= col_idx;
                                        reg_wb_wr_data       <= {rx_data, col_buf[6], col_buf[5], col_buf[4],
                                                                 col_buf[3], col_buf[2], col_buf[1], col_buf[0]};
                                        col_idx              <= col_idx + 3'd1;
                                        sub_cnt              <= 3'd0;
                                    end else begin
                                        sub_cnt <= sub_cnt + 3'd1;
                                    end
                                    if (rem_len == 8'd1) begin
                                        ack_byte <= ACK_OK;
                                        state    <= ST_COMMIT_WAIT;
                                    end
                                end
                            end

                            OP_WRITE_BIAS: begin
                                if (!burst_mode && (byte_idx == 8'd0)) begin
                                    col_idx <= rx_data[2:0];
                                    sub_cnt <= 3'd0;
                                end else begin
                                    bias_buf[sub_cnt[1:0]] <= rx_data;
                                    if (sub_cnt[1:0] == 2'd3) begin
                                        reg_bias_wr_en   <= 1'b1;
                                        reg_bias_wr_addr <= col_idx;
                                        reg_bias_wr_data <= {rx_data, bias_buf[2], bias_buf[1], bias_buf[0]};
                                        col_idx          <= col_idx + 3'd1;
                                        sub_cnt          <= 3'd0;
                                    end else begin
                                        sub_cnt <= sub_cnt + 3'd1;
                                    end
                                    if (rem_len == 8'd1) begin
                                        ack_byte <= ACK_OK;
                                        state    <= ST_COMMIT_WAIT;
                                    end
                                end
                            end

                            OP_WRITE_WEIGHT_BULK: begin
                                if (byte_idx == 8'd0) begin
                                    mem_addr[7:0] <= rx_data;
                                end else if (byte_idx == 8'd1) begin
                                    mem_addr[15:8] <= rx_data;
                                end else begin
                                    reg_mem_wr_en   <= 1'b1;
                                    reg_mem_wr_addr <= mem_addr;
                                    reg_mem_wr_data <= rx_data;
                                    mem_addr        <= mem_addr + 16'd1;
                                    if (rem_len == 8'd1) begin
                                        ack_byte <= ACK_OK;
                                        state    <= ST_COMMIT_WAIT;
                                    end
                                end
                            end

                            default: begin
                                proto_err <= 1'b1;
                                ack_byte  <= ACK_ERR;
                                state     <= ST_DRAIN_ERR;
                            end
                        endcase
                    end
                end

                ST_COMMIT_WAIT: begin
                    // Ensures final registered write strobe lands before ACK_OK
                    state <= ST_TX_ACK_LAUNCH;
                end

                ST_EXEC_PULSE: begin
                    state <= ST_EXEC_WAIT;
                end

                ST_EXEC_WAIT: begin
                    if (tpu_done) begin
                        ack_byte <= ACK_OK;
                        state    <= ST_TX_ACK_LAUNCH;
                    end
                end

                ST_LOADER_PULSE: begin
                    if (wb_ready && !loader_busy) begin
                        state <= ST_LOADER_WAIT;
                    end
                end

                ST_LOADER_WAIT: begin
                    if (loader_done) begin
                        ack_byte <= ACK_OK;
                        state    <= ST_TX_ACK_LAUNCH;
                    end
                end

                ST_SOFT_RESET: begin
                    if (reset_cnt == 2'd3) begin
                        ack_byte <= ACK_OK;
                        state    <= ST_TX_ACK_LAUNCH;
                    end else begin
                        reset_cnt <= reset_cnt + 2'd1;
                    end
                end

                ST_LATCH_CYCLES: begin
                    // Snapshot perf_cycles on same clock edge perf_read_clear clears it
                    col_buf[0]  <= perf_cycles[7:0];
                    col_buf[1]  <= perf_cycles[15:8];
                    col_buf[2]  <= perf_cycles[23:16];
                    col_buf[3]  <= perf_cycles[31:24];
                    tx_len      <= 4'd4;
                    tx_cols_rem <= 4'd1;
                    sub_cnt     <= 3'd0;
                    ack_byte    <= ACK_OK;
                    state       <= ST_TX_LAUNCH;
                end

                ST_RD_ISSUE: begin
                    // unified_buffer samples ub_rd_en on this edge and updates ub_rd_data
                    state <= ST_RD_CAPTURE;
                end

                ST_RD_CAPTURE: begin
                    col_buf <= ub_rd_data;
                    tx_len  <= 4'd8;
                    sub_cnt <= 3'd0;
                    state   <= ST_TX_LAUNCH;
                end

                ST_TX_LAUNCH: begin
                    if (!tx_busy) begin
                        state <= ST_TX_WAIT;
                    end
                end

                ST_TX_WAIT: begin
                    if (!tx_busy) begin
                        if ({1'b0, sub_cnt} + 4'd1 < tx_len) begin
                            sub_cnt <= sub_cnt + 3'd1;
                            state   <= ST_TX_LAUNCH;
                        end else if (tx_cols_rem > 4'd1) begin
                            tx_cols_rem <= tx_cols_rem - 4'd1;
                            col_idx     <= col_idx + 3'd1;
                            state       <= ST_RD_ISSUE;
                        end else begin
                            state <= ST_TX_ACK_LAUNCH;
                        end
                    end
                end

                ST_TX_ACK_LAUNCH: begin
                    if (!tx_busy) begin
                        state <= ST_TX_ACK_WAIT;
                    end
                end

                ST_TX_ACK_WAIT: begin
                    if (!tx_busy) begin
                        state <= ST_IDLE;
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
