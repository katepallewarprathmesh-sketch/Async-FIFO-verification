//=============================================================================
// tb_async_fifo.sv
//
// Top-level verification environment for async_fifo.
//
// Architecture
// ------------
//   generator  -> decides when the writer and the reader request a transfer
//   wr_driver  -> drives wr_en/wr_data in the write clock domain
//   rd_driver  -> drives rd_en in the read clock domain
//   wr_monitor -> samples accepted writes, feeds scoreboard and coverage
//   rd_monitor -> samples accepted reads, feeds scoreboard and coverage
//   scoreboard -> golden queue: data order, data content, DEPTH limit
//   checker    -> SVA: Gray-code pointers, X checks, FWFT data stability,
//                 pointer-moves-only-on-accept, registered full, reset values
//
// One process owns each handshake signal. Directed tests do not touch the
// interface: they call wr_drv.issue()/rd_drv.issue_rd() and read results from
// rd_mon.capture_q, so there is never more than one driver per signal.
//
// The writer and reader are independent processes on independent clocks with
// independent resets. The nominal periods (10 ns and 14 ns) are unrelated, so
// the two pointers meet at every phase alignment over time.
//
// Directed phases
//   P1 basic write and read across the clock boundary
//   P2 fill to full, write while full, drain to empty, read while empty
//   P3 clock ratio sweep: writer much faster, then reader much faster
//   P4 concurrent random traffic on both domains
//   P5 reset while the FIFO holds data, then prove both domains recover
//=============================================================================

`timescale 1ns/1ps
`default_nettype none

module tb_async_fifo #(
    // Overridable so one environment can sweep FIFO configurations,
    // see the `sweep` target in the Makefile.
    parameter int DATA_WIDTH = 8,
    parameter int DEPTH      = 16
);

    import async_fifo_pkg::*;
    import async_fifo_agent_pkg::*;
    import async_fifo_util_pkg::*;

    localparam int ADDR_WIDTH = $clog2(DEPTH);
    localparam int NW = (DEPTH < 3) ? DEPTH : 3;   // words in the basic phase

    localparam real WR_PERIOD = 10.0;   // 100 MHz
    localparam real RD_PERIOD = 14.0;   //  ~71 MHz, deliberately unrelated
    localparam real WR_FAST   =  4.0;
    localparam real RD_SLOW   = 23.0;
    localparam real WR_SLOW   = 23.0;
    localparam real RD_FAST   =  4.0;

    // Any single request must be answered within this window, otherwise the
    // test reports a stall instead of waiting forever. Time based, not cycle
    // based, so the ratio sweep (4 ns to 23 ns clocks) behaves the same.
    localparam time GUARD_NS = 100us;

    //-------------------------------------------------------------------------
    // Clocks and resets
    //-------------------------------------------------------------------------
    logic wr_clk;
    logic rd_clk;
    logic wr_rst_n;
    logic rd_rst_n;

    real wr_half = WR_PERIOD / 2.0;
    real rd_half = RD_PERIOD / 2.0;

    // Clock generators run in initial blocks so the half periods are dynamic
    // delays and can be changed during the ratio sweep in phase 3.
    // The half periods are variables (changed in phase 3), so Verilator cannot
    // prove a non-zero delay at elaboration time. That is intended here.
    /* verilator lint_off ZERODLY */
    initial begin
        wr_clk = 1'b0;
        forever begin
            #(wr_half) wr_clk = 1'b1;
            #(wr_half) wr_clk = 1'b0;
        end
    end

    initial begin
        rd_clk = 1'b0;
        forever begin
            #(rd_half) rd_clk = 1'b1;
            #(rd_half) rd_clk = 1'b0;
        end
    end
    /* verilator lint_on ZERODLY */

    //-------------------------------------------------------------------------
    // Interface, DUT, checker
    //-------------------------------------------------------------------------
    async_fifo_if #(DATA_WIDTH, DEPTH) vif (
        .wr_clk   (wr_clk),
        .wr_rst_n (wr_rst_n),
        .rd_clk   (rd_clk),
        .rd_rst_n (rd_rst_n)
    );

    async_fifo #(
        .DATA_WIDTH (DATA_WIDTH),
        .DEPTH      (DEPTH)
    ) dut (
        .wr_clk      (vif.wr_clk),
        .wr_rst_n    (vif.wr_rst_n),
        .wr_en       (vif.wr_en),
        .wr_data     (vif.wr_data),
        .wr_full     (vif.wr_full),
        .rd_clk      (vif.rd_clk),
        .rd_rst_n    (vif.rd_rst_n),
        .rd_en       (vif.rd_en),
        .rd_data     (vif.rd_data),
        .rd_empty    (vif.rd_empty),
        .wr_gray_ptr (vif.wr_gray_ptr),
        .rd_gray_ptr (vif.rd_gray_ptr)
    );

    errs_c tb_errors;

    async_fifo_checker #(
        .DATA_WIDTH (DATA_WIDTH),
        .DEPTH      (DEPTH)
    ) chk (
        .wr_clk      (vif.wr_clk),
        .wr_rst_n    (vif.wr_rst_n),
        .wr_en       (vif.wr_en),
        .wr_data     (vif.wr_data),
        .wr_full     (vif.wr_full),
        .wr_gray_ptr (vif.wr_gray_ptr),
        .rd_clk      (vif.rd_clk),
        .rd_rst_n    (vif.rd_rst_n),
        .rd_en       (vif.rd_en),
        .rd_data     (vif.rd_data),
        .rd_empty    (vif.rd_empty),
        .rd_gray_ptr (vif.rd_gray_ptr),
        .coll        (tb_errors),
        .failures    (sva_failures)
    );

    //-------------------------------------------------------------------------
    // Environment objects
    //-------------------------------------------------------------------------
    int unsigned sva_failures;
    fifo_cfg                        cfg;
    fifo_gen     #(DATA_WIDTH, DEPTH) gen;
    fifo_model   #(DATA_WIDTH, DEPTH) sb;
    fifo_coverage #(DEPTH)            cov;
    fifo_wr_driver  #(DATA_WIDTH, DEPTH) wr_drv;
    fifo_rd_driver  #(DATA_WIDTH, DEPTH) rd_drv;
    fifo_wr_monitor #(DATA_WIDTH, DEPTH) wr_mon;
    fifo_rd_monitor #(DATA_WIDTH, DEPTH) rd_mon;

    int unsigned phase_count;
    int unsigned phase_errors;

    // words popped by the directed phases, in pop order
    logic [DATA_WIDTH-1:0] popped_q[$];

    //-------------------------------------------------------------------------
    // Phase bookkeeping
    //-------------------------------------------------------------------------
    task automatic begin_phase(string name);
        phase_errors = tb_errors.count;
        phase_count++;
        popped_q.delete();
        $display("");
        $display("--- PHASE %0d: %s ---", phase_count, name);
        $display("    reference model: %0s", sb.summary());
    endtask

    task automatic end_phase(string name);
        if (tb_errors.count == phase_errors) begin
            $display("--- PHASE %0d PASSED: %s ---", phase_count, name);
        end else begin
            $display("--- PHASE %0d FAILED: %s (%0d new error(s)) ---",
                     phase_count, name, tb_errors.count - phase_errors);
        end
        if (sb.size() > DEPTH) begin
            tb_errors.add($sformatf("%s: model holds %0d words, DEPTH is %0d",
                                    name, sb.size(), DEPTH));
        end
    endtask

    //-------------------------------------------------------------------------
    // Driver control
    //-------------------------------------------------------------------------
    task automatic drivers_enable(bit en);
        wr_drv.enable = en;
        rd_drv.enable = en;
    endtask

    //-------------------------------------------------------------------------
    // Directed primitives
    //-------------------------------------------------------------------------
    // Issue one write and wait for the write monitor to account for the
    // outcome (accepted or rejected because the FIFO was full).
    task automatic push_word(logic [DATA_WIDTH-1:0] data, output bit accepted);
        int unsigned req_before;
        time         deadline;

        wr_drv.enable = 1'b1;
        req_before = wr_mon.n_requests;
        deadline   = $time + GUARD_NS;
        wr_drv.issue(data);

        while (wr_mon.n_requests == req_before && $time < deadline) begin
            @(posedge wr_clk);
        end
        if ($time >= deadline) begin
            tb_errors.add("push_word: the write driver never presented the request");
            accepted = 1'b0;
            return;
        end
        // The monitor has now recorded the outcome of this request.
        accepted = wr_mon.last_accepted;
        repeat (2) @(posedge wr_clk);   // let wr_full settle for the caller
    endtask

    // Issue one read and wait for the read monitor to capture the word.
    task automatic pop_word(output logic [DATA_WIDTH-1:0] data, output bit ok);
        fifo_txn #(DATA_WIDTH) t;
        int unsigned req_before;
        time         deadline;

        ok = 1'b0;
        rd_drv.enable = 1'b1;
        req_before = rd_mon.n_requests;
        deadline   = $time + GUARD_NS;
        rd_drv.issue_rd();

        while (rd_mon.n_requests == req_before && $time < deadline) begin
            @(posedge rd_clk);
        end
        if ($time >= deadline) begin
            tb_errors.add("pop_word: the read driver never presented the request");
            return;
        end

        // A read is legal only when the FIFO was not empty at that edge. The
        // read monitor has already applied the same rule to the scoreboard, so
        // here it is only used to report the delivered word to the caller.
        if (rd_mon.last_accepted && rd_mon.have_last) begin
            t    = rd_mon.last_acc;
            data = t.data;
            ok   = 1'b1;
            popped_q.push_back(t.data);
        end
        repeat (1) @(posedge rd_clk);
    endtask

    // Wait for the write side to report full, then let the monitor sample it.
    task automatic wait_until_full();
        time deadline;
        deadline = $time + GUARD_NS;
        while (!vif.wr_full && $time < deadline) begin
            @(posedge wr_clk);
        end
        if (!vif.wr_full) tb_errors.add("FIFO never asserted wr_full");
        repeat (2) @(posedge wr_clk);
    endtask

    // Wait for the read side to report empty and for the model to agree.
    task automatic wait_until_empty();
        time deadline;
        int unsigned acc_before;
        deadline = $time + GUARD_NS;
        while (!vif.rd_empty && $time < deadline) begin
            @(posedge rd_clk);
        end
        if (!vif.rd_empty) begin
            tb_errors.add("FIFO never asserted rd_empty");
            return;
        end

        // rd_empty only means "nothing visible in the read domain yet": a write
        // accepted a moment ago may still be crossing the synchronizer. So wait
        // for a window in which no new write is accepted, then check that the
        // model really drained.
        for (int tries = 0; tries < 200; tries++) begin
            acc_before = wr_mon.n_accepted;
            repeat (8) @(posedge rd_clk);
            if (wr_mon.n_accepted == acc_before) break;
        end
        repeat (4) @(posedge rd_clk);

        if (!sb.empty()) begin
            tb_errors.add($sformatf("rd_empty is high and the writer is idle, but the model still holds %0d word(s)",
                                    sb.size()));
        end
    endtask

    //-------------------------------------------------------------------------
    // Reset: asynchronous assert on both domains, synchronous release, and the
    // two domains are released at different times (a real CDC reset).
    //-------------------------------------------------------------------------
    task automatic rst_sequence();
        drivers_enable(1'b0);

        wr_rst_n = 1'b0;
        rd_rst_n = 1'b0;
        repeat (3) @(posedge wr_clk);
        repeat (3) @(posedge rd_clk);

        wr_rst_n = 1'b1;
        repeat (cfg.WR_RST_CYCLES) @(posedge wr_clk);
        rd_rst_n = 1'b1;
        repeat (cfg.RD_RST_CYCLES) @(posedge rd_clk);

        // the DUT lost its contents; the model and the monitors must follow
        // Only the contents are lost. The statistics are cumulative so the
        // final report covers the whole run, including everything that went
        // through the FIFO before the reset.
        sb.q.q.delete();
        wr_mon.last_accepted = 1'b0;
        rd_mon.last_accepted = 1'b0;
        rd_mon.have_last     = 1'b0;
        popped_q.delete();

        drivers_enable(1'b1);
    endtask

    //-------------------------------------------------------------------------
    // P1: basic cross-domain transfer
    //-------------------------------------------------------------------------
    task automatic phase_basic();
        bit accepted;
        bit ok;
        logic [DATA_WIDTH-1:0] got;
        logic [DATA_WIDTH-1:0] sent [0:2];

        begin_phase("basic cross-domain write/read");
        drv_quiesce_random(1'b0);

        sent[0] = DATA_WIDTH'(8'hA5);
        sent[1] = DATA_WIDTH'(8'h5A);
        sent[2] = DATA_WIDTH'(8'h3C);

        // a tiny FIFO cannot hold three words, so scale the pattern to DEPTH
        for (int i = 0; i < NW; i++) begin
            push_word(sent[i], accepted);
            if (!accepted) tb_errors.add($sformatf("basic: write %0d was rejected with an empty FIFO", i));
        end

        if (sb.size() != NW) begin
            tb_errors.add($sformatf("basic: model holds %0d words, expected %0d", sb.size(), NW));
        end

        for (int i = 0; i < NW; i++) begin
            pop_word(got, ok);
            if (!ok) continue;
            if (got !== sent[i]) begin
                tb_errors.add($sformatf("basic: word %0d out is 0x%0h, expected 0x%0h", i, got, sent[i]));
            end
        end

        if (!sb.empty()) tb_errors.add("basic: model is not empty after reading every word");
        if (!vif.rd_empty) tb_errors.add("basic: rd_empty is not asserted after draining");

        end_phase("basic cross-domain write/read");
    endtask

    // Random traffic is off during directed phases.
    task automatic drv_quiesce_random(bit on);
        gen.set_rates(on ? 60 : 0, on ? 60 : 0);
    endtask

    //-------------------------------------------------------------------------
    // P2: full and empty boundaries
    //-------------------------------------------------------------------------
    task automatic phase_boundaries();
        bit accepted;
        bit ok;
        logic [DATA_WIDTH-1:0] got;
        int unsigned n_written_before;

        begin_phase("full / empty boundaries");

        for (int i = 0; i < DEPTH; i++) begin
            push_word(DATA_WIDTH'(i + 1), accepted);
            if (!accepted) tb_errors.add($sformatf("boundary: write %0d of DEPTH was rejected", i));
        end
        wait_until_full();

        if (sb.size() != DEPTH) begin
            tb_errors.add($sformatf("boundary: model holds %0d words at full, expected %0d",
                                    sb.size(), DEPTH));
        end

        // Write while full: must be rejected, must not change anything.
        n_written_before = sb.n_written;
        for (int i = 0; i < 4; i++) begin
            push_word(DATA_WIDTH'(8'hEE), accepted);
            if (accepted) tb_errors.add("boundary: the FIFO accepted a write while full");
        end
        if (sb.n_written != n_written_before) begin
            tb_errors.add("boundary: the reference model recorded a write while full");
        end
        if (sb.size() != DEPTH) begin
            tb_errors.add($sformatf("boundary: occupancy changed to %0d while writing into a full FIFO",
                                    sb.size()));
        end

        // Drain completely and verify FIFO order.
        for (int i = 0; i < DEPTH; i++) begin
            pop_word(got, ok);
            if (!ok) continue;
            if (got !== DATA_WIDTH'(i + 1)) begin
                tb_errors.add($sformatf("boundary: word %0d is 0x%0h, expected 0x%0h",
                                        i, got, DATA_WIDTH'(i + 1)));
            end
        end
        wait_until_empty();

        // Read while empty: must be ignored.
        for (int i = 0; i < 4; i++) begin
            pop_word(got, ok);
            if (ok) tb_errors.add("boundary: the FIFO delivered a word while empty");
        end
        if (!sb.empty()) tb_errors.add("boundary: model is not empty after reading while empty");
        if (!vif.rd_empty) tb_errors.add("boundary: rd_empty dropped while reading an empty FIFO");

        end_phase("full / empty boundaries");
    endtask

    //-------------------------------------------------------------------------
    // P3: clock ratio sweep
    //-------------------------------------------------------------------------
    task automatic phase_ratio_sweep();
        int unsigned empty_cycles_before;
        begin_phase("clock ratio sweep");

        // ---- fast writer, slow reader ----
        $display("[PHASE %0d] writer %.0f ns/cycle, reader %.0f ns/cycle",
                 phase_count, WR_FAST, RD_SLOW);
        drv_quiesce_random(1'b1);
        writers_reader_control(1'b1, 1'b0);
        wr_half = WR_FAST / 2.0;
        rd_half = RD_SLOW / 2.0;
        repeat (4) @(posedge wr_clk);

        wait_until_full();
        // the slow reader must drain the FIFO without any data error
        writers_reader_control(1'b0, 1'b1);
        wait_until_empty();

        // ---- slow writer, fast reader ----
        // Here the reader is faster than the writer, so the FIFO can never
        // fill: the interesting behaviour is the opposite one. The reader must
        // starve on an empty FIFO and never invent data, and the few words
        // that do arrive must still come out in order.
        wr_half = WR_SLOW / 2.0;
        rd_half = RD_FAST / 2.0;
        repeat (4) @(posedge rd_clk);
        $display("[PHASE %0d] writer %.0f ns/cycle, reader %.0f ns/cycle",
                 phase_count, WR_SLOW, RD_FAST);
        empty_cycles_before = cov.n_empty_cycles;
        writers_reader_control(1'b1, 1'b1);
        repeat (60) @(posedge rd_clk);
        if (cov.n_empty_cycles == empty_cycles_before) begin
            tb_errors.add("ratio sweep: the fast reader never found the FIFO empty");
        end
        writers_reader_control(1'b0, 1'b1);
        wait_until_empty();

        // ---- restore the nominal asynchronous ratio ----
        wr_half = WR_PERIOD / 2.0;
        rd_half = RD_PERIOD / 2.0;
        drv_quiesce_random(1'b0);
        writers_reader_control(1'b1, 1'b1);
        repeat (4) @(posedge rd_clk);

        end_phase("clock ratio sweep");
    endtask

    task automatic writers_reader_control(bit wr_on, bit rd_on);
        wr_drv.enable = wr_on;
        rd_drv.enable = rd_on;
    endtask

    //-------------------------------------------------------------------------
    // P4: concurrent random traffic
    //-------------------------------------------------------------------------
    task automatic phase_random(int unsigned wr_cycles);
        begin_phase($sformatf("concurrent random traffic over %0d write cycles", wr_cycles));

        writers_reader_control(1'b1, 1'b1);

        // Alternate between writer-heavy and reader-heavy windows so the
        // occupancy walks the whole 0..DEPTH range instead of hovering.
        for (int i = 0; i < 4; i++) begin
            gen.set_shapes(SHAPE_RANDOM, SHAPE_RANDOM);
            gen.set_rates(95, 25);
            repeat (wr_cycles / 8 + 1) @(posedge wr_clk);
            gen.set_rates(25, 95);
            repeat (wr_cycles / 8 + 1) @(posedge wr_clk);
        end

        // stop requesting, then drain what is left
        wr_drv.enable = 1'b0;
        repeat (4) @(posedge wr_clk);
        wait_until_empty();

        writers_reader_control(1'b0, 1'b0);
        end_phase("concurrent random traffic");
    endtask

    //-------------------------------------------------------------------------
    // P5: reset while data is in flight, then prove recovery
    //-------------------------------------------------------------------------
    task automatic phase_reset_recovery();
        bit accepted;
        bit ok;
        logic [DATA_WIDTH-1:0] got;

        begin_phase("reset with data in the FIFO");
        drv_quiesce_random(1'b0);   // directed traffic only
        drivers_enable(1'b1);

        for (int i = 0; i < 5; i++) begin
            push_word(DATA_WIDTH'(8'h40 + i), accepted);
        end
        if (sb.size() == 0) tb_errors.add("reset: could not load the FIFO before reset");

        rst_sequence();

        if (!sb.empty()) tb_errors.add("reset: reference model was not cleared by the reset");
        if (!vif.rd_empty) tb_errors.add("reset: rd_empty is low right after reset");
        if (vif.wr_full)   tb_errors.add("reset: wr_full is high right after reset");

        // usable again in both directions
        push_word(DATA_WIDTH'(8'h11), accepted);
        push_word(DATA_WIDTH'(8'h22), accepted);
        pop_word(got, ok);
        if (ok && got !== DATA_WIDTH'(8'h11)) tb_errors.add($sformatf("reset: first post-reset word 0x%0h, expected 0x11", got));
        pop_word(got, ok);
        if (ok && got !== DATA_WIDTH'(8'h22)) tb_errors.add($sformatf("reset: second post-reset word 0x%0h, expected 0x22", got));
        wait_until_empty();

        end_phase("reset with data in the FIFO");
    endtask

    //-------------------------------------------------------------------------
    // Main sequence
    //-------------------------------------------------------------------------
    initial begin
        wr_rst_n = 1'b0;
        rd_rst_n = 1'b0;
        sva_failures = 0;
        phase_count  = 0;
        phase_errors = 0;

        tb_errors = new("TB");
        cfg       = new(DATA_WIDTH, DEPTH);
        gen       = new(cfg);
        sb        = new("SCB");
        cov       = new();
        wr_drv    = new(vif.wr_drv, gen);
        rd_drv    = new(vif.rd_drv, gen);
        wr_mon    = new(vif.wr_mon, sb, cov);
        rd_mon    = new(vif.rd_mon, sb, cov);

        $display("=============================================================");
        $display(" async_fifo verification environment");
        $display(" %0s", cfg.sprint());
        $display(" independent clocks, independent resets, Gray-code CDC");
        $display("=============================================================");

        fork
            wr_drv.run();
            rd_drv.run();
            wr_mon.run();
            rd_mon.run();
        join_none

        rst_sequence();

        phase_basic();
        phase_boundaries();
        phase_ratio_sweep();
        phase_random(1200);
        phase_reset_recovery();

        // final quiesce
        drivers_enable(1'b0);
        repeat (4) @(posedge wr_clk);
        repeat (4) @(posedge rd_clk);

        $display("");
        $display("=============================================================");
        $display(" SCOREBOARD  : %0s", sb.summary());
        $display(" MONITORS    : %0d writes accepted (%0d rejected at full), %0d reads accepted (%0d rejected at empty)",
                 wr_mon.n_accepted, wr_mon.n_rejected_full,
                 rd_mon.n_accepted, rd_mon.n_rejected_empty);
        $display(" DIRECTED    : %0d words pushed, %0d words popped in directed phases",
                 wr_drv.n_dir, rd_drv.n_dir);
        $display(" PHASES      : %0d", phase_count);
        $display(" SVA         : %0d violation(s)", sva_failures);
        $display(" RESULT      : %0s", tb_errors.summary());
        $display("=============================================================");
        cov.report();

        if ((tb_errors.count == 0) && (sva_failures == 0) && sb.empty()) begin
            $display("");
            $display("=== TEST PASSED: async FIFO behaved correctly ===");
            $display("");
            $finish;
        end else begin
            $display("");
            $display("=== TEST FAILED: %0s, %0d SVA violation(s), %0d word(s) left in the model ===",
                     tb_errors.summary(), sva_failures, sb.size());
            $display("");
            $fatal(1, "async_fifo verification failed");
        end
    end

    //-------------------------------------------------------------------------
    // Watchdog: a deadlock must fail the run instead of hanging the build
    //-------------------------------------------------------------------------
    initial begin
        #2_000_000;
        $display("=== TEST FAILED: global timeout, the FIFO stopped making progress ===");
        $fatal(1, "async_fifo timeout");
    end

endmodule

`default_nettype wire
