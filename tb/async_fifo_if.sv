//=============================================================================
// async_fifo_if.sv
//
// Dual-clock interface for the asynchronous FIFO testbench.
//
// Two clocking blocks exist per domain:
//   * wr_cb / rd_cb      : drive-side blocks used by the driver classes
//   * wr_mon_cb / rd_mon_cb : sample-side blocks used by the monitors
//
// Direction conventions of the FIFO (same for both interfaces):
//   wr_en && !wr_full   -> wr_data is accepted
//   rd_en && !rd_empty  -> rd_data is consumed (first-word-fall-through)
//=============================================================================

`timescale 1ns/1ps
`default_nettype none

interface async_fifo_if #(
    parameter int DATA_WIDTH = 8,
    parameter int DEPTH      = 16,
    parameter int ADDR_WIDTH = $clog2(DEPTH)
) (
    input logic wr_clk,
    input logic wr_rst_n,
    input logic rd_clk,
    input logic rd_rst_n
);

    localparam int PTR_WIDTH = ADDR_WIDTH + 1;

    // ---------------- write clock domain ----------------
    logic                  wr_en;
    logic [DATA_WIDTH-1:0] wr_data;
    logic                  wr_full;

    // ---------------- read clock domain -----------------
    logic                  rd_en;
    logic [DATA_WIDTH-1:0] rd_data;
    logic                  rd_empty;

    // ---------------- observability ---------------------
    logic [PTR_WIDTH-1:0] wr_gray_ptr;
    logic [PTR_WIDTH-1:0] rd_gray_ptr;

    // Occupancy maintained by the scoreboard (reference model size). Used for
    // directed occupancy checks; it is a testbench variable, not a DUT signal.
    int unsigned occupancy;

    // ---------------- drive side clocking blocks --------
    clocking wr_cb @(posedge wr_clk);
        default input #1step output #2;
        output wr_en, wr_data;
        input  wr_full;
    endclocking

    clocking rd_cb @(posedge rd_clk);
        default input #1step output #2;
        output rd_en;
        input  rd_data, rd_empty;
    endclocking

    // ---------------- sample side clocking blocks -------
    clocking wr_mon_cb @(posedge wr_clk);
        default input #1step;
        input wr_en, wr_data, wr_full, wr_gray_ptr;
    endclocking

    clocking rd_mon_cb @(posedge rd_clk);
        default input #1step;
        input rd_en, rd_data, rd_empty, rd_gray_ptr;
    endclocking

    // ---------------- modports --------------------------
    modport dut (
        input  wr_clk, wr_rst_n, wr_en, wr_data,
        output wr_full,
        input  rd_clk, rd_rst_n, rd_en,
        output rd_data, rd_empty,
        output wr_gray_ptr, rd_gray_ptr
    );

    modport wr_drv (input wr_clk, wr_rst_n, wr_full, clocking wr_cb);
    modport rd_drv (input rd_clk, rd_rst_n, rd_empty, clocking rd_cb);
    modport wr_mon (input wr_clk, wr_rst_n, clocking wr_mon_cb);
    modport rd_mon (input rd_clk, rd_rst_n, clocking rd_mon_cb);
    modport sb     (input wr_clk, rd_clk, occupancy);

endinterface

`default_nettype wire
