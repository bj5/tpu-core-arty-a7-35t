`default_nettype none

module weight_mem #(
    parameter int DEPTH_WORDS = 8192
)(
    input  logic        clk,

    // Byte-wide write port (UART bulk weight upload)
    input  logic [15:0] wr_byte_addr,
    input  logic [7:0]  wr_byte_data,
    input  logic        wr_en,

    // 64-bit synchronous read port (autonomous weight_loader)
    input  logic [12:0] rd_word_addr,
    input  logic        rd_en,
    output logic [63:0] rd_word_data
);

    // 8 parallel byte-wide block RAM banks -> 16 x RAMB36E1 on Artix-7 (64 KB).
    // No reset on BRAM storage so Vivado infers dedicated BRAM and weights
    // survive TPU soft resets.
    for (genvar b = 0; b < 8; b++) begin : g_bank
        (* ram_style = "block" *) logic [7:0] mem [0:DEPTH_WORDS-1];

        always_ff @(posedge clk) begin
            if (wr_en && (wr_byte_addr[2:0] == 3'(b))) begin
                mem[wr_byte_addr[15:3]] <= wr_byte_data;
            end
            if (rd_en) begin
                rd_word_data[b*8 +: 8] <= mem[rd_word_addr];
            end
        end
    end

endmodule

`default_nettype wire
