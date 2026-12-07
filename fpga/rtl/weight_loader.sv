`default_nettype none

module weight_loader (
    input  logic             clk,
    input  logic             rst_n,

    // Control interface
    input  logic             start,
    input  logic [12:0]      base_word_addr,

    // weight_mem read interface (1-cycle synchronous read latency)
    output logic [12:0]      mem_rd_addr,
    output logic             mem_rd_en,
    input  logic [63:0]      mem_rd_data,

    // TPU weight buffer write interface
    input  logic             wb_ready,
    output logic [2:0]       wb_wr_addr,
    output logic [7:0][7:0]  wb_wr_data,
    output logic             wb_wr_en,

    // Status
    output logic             busy,
    output logic             done
);

    typedef enum logic [1:0] {
        IDLE     = 2'b00,
        PREFETCH = 2'b01,
        STREAM   = 2'b10,
        LAST     = 2'b11
    } state_t;

    state_t      state;
    logic [12:0] base_addr;
    logic [2:0]  rd_cnt;
    logic [2:0]  wr_cnt;

    assign busy = (state != IDLE);

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state     <= IDLE;
            base_addr <= '0;
            rd_cnt    <= '0;
            wr_cnt    <= '0;
        end else begin
            case (state)
                IDLE: begin
                    if (start && wb_ready) begin
                        base_addr <= base_word_addr;
                        rd_cnt    <= 3'd0;
                        wr_cnt    <= 3'd0;
                        state     <= PREFETCH;
                    end
                end

                PREFETCH: begin
                    rd_cnt <= 3'd1;
                    state  <= STREAM;
                end

                STREAM: begin
                    if (wr_cnt == 3'd6) begin
                        state <= LAST;
                    end else begin
                        wr_cnt <= wr_cnt + 3'd1;
                        rd_cnt <= rd_cnt + 3'd1;
                    end
                end

                LAST: begin
                    state <= IDLE;
                end

                default: state <= IDLE;
            endcase
        end
    end

    always_comb begin
        mem_rd_addr = '0;
        mem_rd_en   = 1'b0;
        wb_wr_addr  = '0;
        wb_wr_data  = '0;
        wb_wr_en    = 1'b0;
        done        = 1'b0;

        case (state)
            PREFETCH: begin
                mem_rd_en   = 1'b1;
                mem_rd_addr = base_addr;
            end

            STREAM: begin
                wb_wr_en    = 1'b1;
                wb_wr_addr  = wr_cnt;
                wb_wr_data  = mem_rd_data;
                mem_rd_en   = 1'b1;
                mem_rd_addr = base_addr + {10'd0, rd_cnt};
            end

            LAST: begin
                wb_wr_en   = 1'b1;
                wb_wr_addr = 3'd7;
                wb_wr_data = mem_rd_data;
                done       = 1'b1;
            end

            default: ;
        endcase
    end

endmodule

`default_nettype wire
