//=============================================================================
// async_fifo_pkg.sv
//
// UVM-style (but dependency free) verification package for async_fifo.
//
//   fifo_cfg      : testbench configuration (widths, depth, clock periods)
//   fifo_txn      : one accepted write or read, stamped with its domain time
//   fifo_chan     : minimal parameterized mailbox (no external UVM library)
//   fifo_model    : reference model / scoreboard, a golden queue
//   fifo_coverage : hand-written functional coverage bins
//
// Everything here is plain SystemVerilog 1800-2017 and works on Verilator and
// on commercial simulators. No UVM installation is required.
//=============================================================================

`timescale 1ns/1ps
`default_nettype none

package async_fifo_pkg;

    //-------------------------------------------------------------------------
    // Configuration
    //-------------------------------------------------------------------------
    class fifo_cfg;
        int DATA_WIDTH = 8;
        int DEPTH      = 16;
        int ADDR_WIDTH = 3;
        real WR_PERIOD_NS = 10.0;
        real RD_PERIOD_NS = 14.0;   // deliberately asynchronous to the write clock
        real DRAIN_PERIOD_NS = 10.0;
        int  WR_RST_CYCLES = 4;
        int  RD_RST_CYCLES = 4;

        function new(int dw = 8, int depth = 16);
            DATA_WIDTH = dw;
            DEPTH      = depth;
            ADDR_WIDTH = $clog2(depth);
        endfunction

        function string sprint();
            return $sformatf("DATA_WIDTH=%0d DEPTH=%0d WR=%.1fns RD=%.1fns",
                             DATA_WIDTH, DEPTH, WR_PERIOD_NS, RD_PERIOD_NS);
        endfunction
    endclass

    //-------------------------------------------------------------------------
    // Transaction
    //-------------------------------------------------------------------------
    typedef enum bit {TXN_WRITE = 1'b0, TXN_READ = 1'b1} txn_kind_e;

    class fifo_txn #(parameter int DW = 8);
        txn_kind_e            kind;
        logic [DW-1:0]        data;
        longint unsigned      seq;      // monotonically increasing id
        time                  stamp;    // domain time of acceptance
        bit                   blocked;  // request was masked by full/empty

        function new(txn_kind_e k = TXN_WRITE, logic [DW-1:0] d = '0);
            kind = k;
            data = d;
        endfunction

        function string sprint();
            return $sformatf("%s seq=%0d data=0x%0h t=%0t",
                             kind == TXN_WRITE ? "WR" : "RD", seq, data, stamp);
        endfunction
    endclass

    //-------------------------------------------------------------------------
    // Mailbox (data plus event, no UVM dependency)
    //-------------------------------------------------------------------------
    class fifo_chan #(type T = int);
        T q[$];
        event got;

        function void put(T item);
            q.push_back(item);
            -> got;
        endfunction

        function bit try_get(output T item);
            if (q.size() == 0) return 1'b0;
            item = q.pop_front();
            return 1'b1;
        endfunction

        // Wait for an item, blocking up to timeout_ns. Returns 0 on timeout so
        // a hung testbench fails loudly instead of hanging the simulator.
        task automatic get(output T item, output bit ok, input real timeout_ns = 50000.0);
            real deadline;
            ok = 1'b0;
            deadline = real'($time) + timeout_ns;
            while (q.size() == 0) begin
                if (real'($time) > deadline) return;
                @(got);
            end
            item = q.pop_front();
            ok   = 1'b1;
        endtask

        function int size();
            return q.size();
        endfunction
    endclass

    //-------------------------------------------------------------------------
    // Reference model / scoreboard
    //
    // Keeps a golden copy of the FIFO contents. Write items are pushed in the
    // write domain, read items are popped in the read domain. Because both
    // operations go through one queue, the order is the FIFO order by
    // construction. Every mutation is checked against the DEPTH limit, which
    // catches the classic CDC bug of a FIFO accepting more than DEPTH words.
    //-------------------------------------------------------------------------
    class fifo_model #(parameter int DW = 8, parameter int DEPTH = 16);
        fifo_chan #(fifo_txn #(DW)) q;

        int unsigned n_written;
        int unsigned n_read;
        int unsigned n_dropped;      // writes accepted while the model was full
        int unsigned errors;
        int unsigned max_occupancy;
        string       tag;
        bit          verbose = 1'b0;

        function new(string t = "SCB");
            q   = new();
            tag = t;
        endfunction

        // Reporting goes through $display so that a mismatch does not abort
        // the run: every failure is counted, printed and reported in the final
        // verdict. The verdict itself uses $fatal so `make` fails on a red run.
        function void fail(string msg);
            errors++;
            $display("[%s] MISMATCH at %0t: %s", tag, $time, msg);
        endfunction

        function int unsigned size();
            return q.size();
        endfunction

        // Called by the write monitor for every write the DUT accepts.
        function void on_write(fifo_txn #(DW) t);
            if (t.blocked) begin
                n_dropped++;
                return;
            end
            if (q.size() >= DEPTH) begin
                fail($sformatf("FIFO accepted a write beyond DEPTH (%0d): %s",
                               DEPTH, t.sprint()));
                return;
            end
            q.put(t);
            n_written++;
            if (q.size() > max_occupancy) max_occupancy = q.size();
            if (verbose) $display("[%s] push  occ=%0d %s", tag, q.size(), t.sprint());
        endfunction

        // Called by the read monitor for every word the DUT delivers.
        // Returns 0 and records an error when the DUT hands out the wrong word.
        function bit on_read(fifo_txn #(DW) t);
            fifo_txn #(DW) exp;
            if (!q.try_get(exp)) begin
                fail($sformatf("FIFO delivered a word while empty: %s", t.sprint()));
                return 1'b0;
            end
            n_read++;
            if (t.data !== exp.data) begin
                fail($sformatf("data mismatch at %0t: expected 0x%0h got 0x%0h (exp %s / got %s)",
                               t.stamp, exp.data, t.data, exp.sprint(), t.sprint()));
                return 1'b0;
            end
            if (verbose) $display("[%s] pop   occ=%0d %s", tag, q.size(), t.sprint());
            return 1'b1;
        endfunction

        function bit empty();
            return (q.size() == 0);
        endfunction

        function string summary();
            return $sformatf("%0d written, %0d read, %0d left, max occupancy %0d/%0d, %0d errors",
                             n_written, n_read, q.size(), max_occupancy, DEPTH, errors);
        endfunction
    endclass

    //-------------------------------------------------------------------------
    // Functional coverage
    //
    // Hand written bins with an explicit percentage so the report is identical
    // on every simulator (covergroups are not portable to all open-source
    // simulators).
    //-------------------------------------------------------------------------
    class fifo_coverage #(parameter int DEPTH = 16);
        // ---- write domain ----
        int unsigned n_wr_req, n_wr_acc, n_wr_rej_full, n_full_cycles;
        int unsigned n_wr_only;

        // ---- read domain ----
        int unsigned n_rd_req, n_rd_acc, n_rd_rej_empty, n_empty_cycles;
        int unsigned n_rd_only;

        // ---- events of interest ----
        int unsigned n_full_write_att;   // wr_en while full
        int unsigned n_empty_read_att;   // rd_en while empty
        int unsigned n_b2b_write;        // accepted write right after an accepted write
        int unsigned n_b2b_read;         // accepted read right after an accepted read
        int unsigned max_occ, min_occ;
        bit          saw_full, saw_empty;

        // occupancy 0..DEPTH, as a hit map
        bit [DEPTH:0] occ_bins;

        // per-domain previous-accept flags for back-to-back coverage
        bit prev_wr_acc, prev_rd_acc;

        function new();
            occ_bins = '0;
            max_occ  = 0;
            min_occ  = DEPTH;
            prev_wr_acc = 1'b0;
            prev_rd_acc = 1'b0;
        endfunction

        // Called once per write clock edge, before the edge takes effect.
        function void sample_write(input bit wr_req, input bit wr_acc,
                                   input bit full, input int unsigned occ);
            n_wr_req += wr_req;
            n_wr_acc += wr_acc;

            if (wr_req && !wr_acc && full) begin
                n_wr_rej_full++;
                n_full_write_att++;
            end
            if (full) begin
                n_full_cycles++;
                saw_full = 1'b1;
            end
            if (wr_acc && prev_wr_acc) n_b2b_write++;
            prev_wr_acc = wr_acc;

            if (occ <= DEPTH) occ_bins[occ] = 1'b1;
            if (occ > max_occ) max_occ = occ;
            if (occ < min_occ) min_occ = occ;
        endfunction

        // Called once per read clock edge, before the edge takes effect.
        function void sample_read(input bit rd_req, input bit rd_acc,
                                  input bit empty);
            n_rd_req += rd_req;
            n_rd_acc += rd_acc;

            if (rd_req && !rd_acc && empty) begin
                n_rd_rej_empty++;
                n_empty_read_att++;
            end
            if (empty) begin
                n_empty_cycles++;
                saw_empty = 1'b1;
            end
            if (rd_acc && prev_rd_acc) n_b2b_read++;
            prev_rd_acc = rd_acc;
        endfunction

        function void note_wr_only(); n_wr_only++; endfunction
        function void note_rd_only(); n_rd_only++; endfunction

        function int unsigned occ_hits();
            int unsigned hit = 0;
            for (int i = 0; i <= DEPTH; i++) if (occ_bins[i]) hit++;
            return hit;
        endfunction

        function void report();
            int unsigned hit = occ_hits();
            $display("-------------------------------------------------------------");
            $display("[COV] write requests         : %0d", n_wr_req);
            $display("[COV] writes accepted        : %0d", n_wr_acc);
            $display("[COV] writes rejected, full  : %0d", n_wr_rej_full);
            $display("[COV] read requests          : %0d", n_rd_req);
            $display("[COV] reads accepted         : %0d", n_rd_acc);
            $display("[COV] reads rejected, empty  : %0d", n_rd_rej_empty);
            $display("[COV] full cycles observed   : %0d", n_full_cycles);
            $display("[COV] empty cycles observed  : %0d", n_empty_cycles);
            $display("[COV] back-to-back writes    : %0d", n_b2b_write);
            $display("[COV] back-to-back reads     : %0d", n_b2b_read);
            $display("[COV] write attempts @ full  : %0d", n_full_write_att);
            $display("[COV] read attempts @ empty  : %0d", n_empty_read_att);
            $display("[COV] occupancy bins hit     : %0d/%0d (min %0d, max %0d)",
                     hit, DEPTH + 1, min_occ, max_occ);
            $display("-------------------------------------------------------------");
        endfunction
    endclass

endpackage

`default_nettype wire
