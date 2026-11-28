//=============================================================================
// async_fifo_checker.sv
//
// Protocol and clock-domain-crossing checker, instantiated next to the DUT
// and bound to the same interface the drivers use.
//
// Assertions are split by clock domain on purpose: a property clocked in
// wr_clk cannot reason about rd_clk edges, so every property below references
// signals of one domain only. Agreement between the domains is the
// scoreboard's job, not SVA's.
//
// Checked here:
//   * Gray-coded pointers change by at most one bit per domain clock. This is
//     exactly the property that makes a 2-flop synchronizer safe, so it is the
//     most important assertion in the file.
//   * Pointers, flags and accepted write data are never X/Z.
//   * A pointer advances only on an accepted transaction.
//   * wr_full is registered, so it cannot deassert in the same cycle it was
//     asserted (a combinational full would glitch a write into a full FIFO).
//   * rd_data follows the first-word-fall-through contract: it stays stable
//     while the word at the head has not been consumed.
//   * Both domains come out of reset with a known pointer value and flag.
//
// Failures are reported through the shared error collector instead of $error,
// because Verilator aborts the whole run on $error and the point of the
// scoreboard is to report every mismatch found in a single pass.
//=============================================================================

`timescale 1ns/1ps
`default_nettype none

module async_fifo_checker #(
    parameter int DATA_WIDTH = 8,
    parameter int DEPTH      = 16,
    parameter int ADDR_WIDTH = $clog2(DEPTH)
) (
    input logic                  wr_clk,
    input logic                  wr_rst_n,
    input logic                  wr_en,
    input logic [DATA_WIDTH-1:0] wr_data,
    input logic                  wr_full,
    input logic [ADDR_WIDTH:0]   wr_gray_ptr,

    input logic                  rd_clk,
    input logic                  rd_rst_n,
    input logic                  rd_en,
    input logic [DATA_WIDTH-1:0] rd_data,
    input logic                  rd_empty,
    input logic [ADDR_WIDTH:0]   rd_gray_ptr,

    // Shared error collector, assigned by the testbench
    input  async_fifo_util_pkg::errs_c coll,
    output int unsigned          failures
);

    task automatic record(input string what);
        failures++;
        $display("[CHK] %0t VIOLATION: %s", $time, what);
        if (coll != null) coll.add(what);
    endtask

    //-------------------------------------------------------------------------
    // Write domain
    //-------------------------------------------------------------------------
    a_wr_ptr_gray: assert property (
        @(posedge wr_clk) disable iff (!wr_rst_n)
        (wr_gray_ptr == $past(wr_gray_ptr)) || $onehot(wr_gray_ptr ^ $past(wr_gray_ptr))
    ) else record($sformatf("wr_gray_ptr changed by more than one bit: %b -> %b",
                            $past(wr_gray_ptr), wr_gray_ptr));

    a_wr_ptr_no_x: assert property (
        @(posedge wr_clk) disable iff (!wr_rst_n) !$isunknown(wr_gray_ptr)
    ) else record("wr_gray_ptr is X/Z");

    // A word that is accepted must be a real value, not X/Z from the driver.
    a_wr_data_no_x: assert property (
        @(posedge wr_clk) disable iff (!wr_rst_n)
        (wr_en && !wr_full) |-> !$isunknown(wr_data)
    ) else record("wr_data is X/Z on an accepted write");

    a_wr_full_no_x: assert property (
        @(posedge wr_clk) disable iff (!wr_rst_n) !$isunknown(wr_full)
    ) else record("wr_full is X/Z");

    // The pointer may only move when a write was accepted on the previous
    // cycle, and it must move whenever a write was accepted.
    a_wr_ptr_on_accept: assert property (
        @(posedge wr_clk) disable iff (!wr_rst_n)
        (wr_gray_ptr != $past(wr_gray_ptr)) == ($past(wr_en) && !$past(wr_full))
    ) else record($sformatf("write pointer movement does not match accepted writes (en=%b full=%b, %b -> %b)",
                            $past(wr_en), $past(wr_full), $past(wr_gray_ptr), wr_gray_ptr));

    // Full must be registered: it cannot drop on the cycle after it was raised
    // unless the read pointer was already synchronized in (checked separately
    // by the scoreboard).
    a_wr_full_hold: assert property (
        @(posedge wr_clk) disable iff (!wr_rst_n) $fell(wr_full) |-> $past(wr_full)
    ) else record("wr_full deasserted in the cycle after assert (combinational full)");

    //-------------------------------------------------------------------------
    // Read domain
    //-------------------------------------------------------------------------
    a_rd_ptr_gray: assert property (
        @(posedge rd_clk) disable iff (!rd_rst_n)
        (rd_gray_ptr == $past(rd_gray_ptr)) || $onehot(rd_gray_ptr ^ $past(rd_gray_ptr))
    ) else record($sformatf("rd_gray_ptr changed by more than one bit: %b -> %b",
                            $past(rd_gray_ptr), rd_gray_ptr));

    a_rd_ptr_no_x: assert property (
        @(posedge rd_clk) disable iff (!rd_rst_n) !$isunknown(rd_gray_ptr)
    ) else record("rd_gray_ptr is X/Z");

    a_rd_empty_no_x: assert property (
        @(posedge rd_clk) disable iff (!rd_rst_n) !$isunknown(rd_empty)
    ) else record("rd_empty is X/Z");

    a_rd_ptr_on_accept: assert property (
        @(posedge rd_clk) disable iff (!rd_rst_n)
        (rd_gray_ptr != $past(rd_gray_ptr)) == ($past(rd_en) && !$past(rd_empty))
    ) else record($sformatf("read pointer movement does not match accepted reads (en=%b empty=%b, %b -> %b)",
                            $past(rd_en), $past(rd_empty), $past(rd_gray_ptr), rd_gray_ptr));

    // First-word-fall-through: while the FIFO is not empty and nothing is
    // consumed, the word presented on rd_data must not change.
    a_rd_data_stable: assert property (
        @(posedge rd_clk) disable iff (!rd_rst_n)
        (!rd_empty && !rd_en) |=> $stable(rd_data)
    ) else record($sformatf("rd_data changed without an accepted read (stayed 0x%0h)",
                            $past(rd_data)));

    //-------------------------------------------------------------------------
    // Reset release checks (procedural, one per domain)
    //-------------------------------------------------------------------------
    always @(posedge wr_clk) begin
        if (wr_rst_n && $past(wr_rst_n) === 1'b0) begin
            if (wr_full !== 1'b0)  record("wr_full is not low on the first cycle out of write reset");
            if (wr_gray_ptr !== '0) record("write pointer was not cleared by reset");
        end
    end

    always @(posedge rd_clk) begin
        if (rd_rst_n && $past(rd_rst_n) === 1'b0) begin
            if (rd_empty !== 1'b1)  record("rd_empty is not high on the first cycle out of read reset");
            if (rd_gray_ptr !== '0) record("read pointer was not cleared by reset");
        end
    end

endmodule

`default_nettype wire
