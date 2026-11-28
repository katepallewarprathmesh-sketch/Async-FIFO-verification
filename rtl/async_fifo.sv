//=============================================================================
// async_fifo.sv
//
// Parameterized dual-clock (asynchronous) FIFO.
//
//   * Two fully independent clock domains: wr_clk and rd_clk.
//   * No combinationally-crossing signals. The only signals that cross the
//     clock domain boundary are Gray-coded pointers, each captured through a
//     two-flop synchronizer in the destination domain. Because a Gray code
//     changes by exactly one bit per increment, the synchronized value is
//     always either the old or the new pointer, never a corrupted mix.
//   * DEPTH must be a power of two. The pointer is ADDR_WIDTH+1 bits wide, so
//     the extra MSB provides the wrap-around bit needed for full/empty
//     discrimination without an occupancy counter in either domain.
//   * First-word-fall-through (FWFT) read port: rd_data always shows the word
//     at the read pointer, so no output register is in the data path.
//     rd_data is only meaningful when rd_empty is low.
//
//   Read  side handshake : rd_en && !rd_empty   -> rd_data is consumed
//   Write side handshake : wr_en && !wr_full    -> wr_data is accepted
//
// Both resets are asserted asynchronously and released synchronously by the
// testbench. Reset may be applied per domain; the usual requirement is that
// each domain stays in reset for at least two destination clock cycles so the
// synchronizers settle to a known (zero) pointer.
//=============================================================================

`timescale 1ns/1ps
`default_nettype none

module async_fifo #(
    parameter int DATA_WIDTH = 8,
    parameter int DEPTH      = 16,                    // power of two
    parameter int ADDR_WIDTH = $clog2(DEPTH)
) (
    // ---------------- write clock domain ----------------
    input  logic                  wr_clk,
    input  logic                  wr_rst_n,
    input  logic                  wr_en,
    input  logic [DATA_WIDTH-1:0] wr_data,
    output logic                  wr_full,

    // ---------------- read clock domain -----------------
    input  logic                  rd_clk,
    input  logic                  rd_rst_n,
    input  logic                  rd_en,
    output logic [DATA_WIDTH-1:0] rd_data,
    output logic                  rd_empty,

    // ---------------- observability ---------------------
    // Gray-coded pointers, driven from their own clock domain. Exposed for
    // debug and for CDC protocol checking in the testbench.
    output logic [ADDR_WIDTH:0]   wr_gray_ptr,
    output logic [ADDR_WIDTH:0]   rd_gray_ptr
);

    //-------------------------------------------------------------------------
    // Parameter checks (simulation only)
    //-------------------------------------------------------------------------
`ifndef SYNTHESIS
    initial begin
        if (DEPTH < 2 || ((DEPTH & (DEPTH - 1)) != 0)) begin
            $fatal(1, "async_fifo: DEPTH must be a power of two >= 2 (got %0d)", DEPTH);
        end
    end
`endif

    localparam int PTR_WIDTH = ADDR_WIDTH + 1;

    // Full test flip mask: the two MSBs of the synchronized read pointer are
    // inverted before it is compared with the next write pointer. Written as a
    // shifted parameter so the expression is valid for every PTR_WIDTH >= 2.
    localparam logic [PTR_WIDTH-1:0] FULL_FLIP_MASK = PTR_WIDTH'(2'b11) << (PTR_WIDTH - 2);

    //-------------------------------------------------------------------------
    // Storage
    //-------------------------------------------------------------------------
    logic [DATA_WIDTH-1:0] mem [0:DEPTH-1];

    //-------------------------------------------------------------------------
    // Write domain state
    //-------------------------------------------------------------------------
    logic [PTR_WIDTH-1:0] wr_bin, wr_bin_next;
    logic [PTR_WIDTH-1:0] wr_gray, wr_gray_next;
    logic                 wr_full_val;

    // Read-as-Gray pointer as seen from the write domain (2-flop synchronizer)
    logic [PTR_WIDTH-1:0] rd_gray_sync1, rd_gray_sync2;

    //-------------------------------------------------------------------------
    // Read domain state
    //-------------------------------------------------------------------------
    logic [PTR_WIDTH-1:0] rd_bin, rd_bin_next;
    logic [PTR_WIDTH-1:0] rd_gray, rd_gray_next;
    logic                 rd_empty_val;

    // Write-as-Gray pointer as seen from the read domain (2-flop synchronizer)
    logic [PTR_WIDTH-1:0] wr_gray_sync1, wr_gray_sync2;

    //-------------------------------------------------------------------------
    // Binary <-> Gray conversion
    //-------------------------------------------------------------------------
    function automatic logic [PTR_WIDTH-1:0] bin2gray(input logic [PTR_WIDTH-1:0] bin);
        return bin ^ (bin >> 1);
    endfunction

    //-------------------------------------------------------------------------
    // Write clock domain
    //
    // A write is accepted when wr_en is high and the FIFO is not full. The
    // write pointer advances by one and the word is stored at the old address.
    //-------------------------------------------------------------------------
    assign wr_bin_next  = wr_bin + PTR_WIDTH'(wr_en && !wr_full);
    assign wr_gray_next = bin2gray(wr_bin_next);

    // Full when the next write pointer has caught up with the read pointer
    // after one full lap. The two MSBs of the synchronized read pointer are
    // inverted, which is the standard Gray-code full test.
    assign wr_full_val = (wr_gray_next == (rd_gray_sync2 ^ FULL_FLIP_MASK));

    always_ff @(posedge wr_clk or negedge wr_rst_n) begin
        if (!wr_rst_n) begin
            wr_bin        <= '0;
            wr_gray       <= '0;
            wr_full       <= 1'b0;
            rd_gray_sync1 <= '0;
            rd_gray_sync2 <= '0;
        end else begin
            wr_bin        <= wr_bin_next;
            wr_gray       <= wr_gray_next;
            wr_full       <= wr_full_val;
            // Two-stage synchronizer for the Gray-coded read pointer
            rd_gray_sync1 <= rd_gray;
            rd_gray_sync2 <= rd_gray_sync1;
        end
    end

    // Memory write port (write domain only)
    always_ff @(posedge wr_clk) begin
        if (wr_en && !wr_full) begin
            mem[wr_bin[ADDR_WIDTH-1:0]] <= wr_data;
        end
    end

    //-------------------------------------------------------------------------
    // Read clock domain
    //
    // A read is accepted when rd_en is high and the FIFO is not empty. The
    // read pointer advances by one; the data itself is presented
    // combinationally (FWFT) from the current read address.
    //-------------------------------------------------------------------------
    assign rd_bin_next  = rd_bin + PTR_WIDTH'(rd_en && !rd_empty);
    assign rd_gray_next = bin2gray(rd_bin_next);

    // Empty when the next read pointer equals the synchronized write pointer.
    assign rd_empty_val = (rd_gray_next == wr_gray_sync2);

    always_ff @(posedge rd_clk or negedge rd_rst_n) begin
        if (!rd_rst_n) begin
            rd_bin        <= '0;
            rd_gray       <= '0;
            rd_empty      <= 1'b1;
            wr_gray_sync1 <= '0;
            wr_gray_sync2 <= '0;
        end else begin
            rd_bin        <= rd_bin_next;
            rd_gray       <= rd_gray_next;
            rd_empty      <= rd_empty_val;
            // Two-stage synchronizer for the Gray-coded write pointer
            wr_gray_sync1 <= wr_gray;
            wr_gray_sync2 <= wr_gray_sync1;
        end
    end

    // First-word-fall-through read port. The address is the read pointer, which
    // only advances after the word has been consumed, so the word stays valid
    // on rd_data until the next accepted read.
    assign rd_data = mem[rd_bin[ADDR_WIDTH-1:0]];

    //-------------------------------------------------------------------------
    // Debug / verification observability
    //-------------------------------------------------------------------------
    assign wr_gray_ptr = wr_gray;
    assign rd_gray_ptr = rd_gray;

endmodule

`default_nettype wire
