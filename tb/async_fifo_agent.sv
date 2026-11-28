//=============================================================================
// async_fifo_agent.sv
//
// Class-based agent layer for async_fifo:
//
//   fifo_gen       : chooses the workload for each domain
//   fifo_wr_driver : drives wr_en/wr_data on wr_clk
//   fifo_rd_driver : drives rd_en on rd_clk
//   fifo_wr_monitor: samples the write domain, publishes accepted writes
//   fifo_rd_monitor: samples the read domain, publishes accepted reads
//
// Only the drivers ever write to the interface handshake signals; directed
// tests request traffic through issue()/issue_rd() instead of driving the
// interface directly, so there is exactly one driver per signal.
//
// The two domains run as independent processes with independent clocks and
// independent resets, so nothing here assumes a clock ratio. 1:1, fast writer,
// fast reader and non-integer ratios are all covered by changing the clock
// periods at run time.
//=============================================================================

`timescale 1ns/1ps
`default_nettype none

package async_fifo_agent_pkg;

    import async_fifo_pkg::*;

    //=========================================================================
    // Workload shape
    //=========================================================================
    typedef enum {
        SHAPE_RANDOM,       // uniformly random request rate
        SHAPE_SPARSE,       // low request rate, exercises idle windows
        SHAPE_WR_BURST,     // back-to-back writes, then a gap
        SHAPE_RD_BURST,     // back-to-back reads, then a gap
        SHAPE_ALTERNATE     // alternating write-only / read-only windows
    } shape_e;

    //=========================================================================
    // Generator
    //=========================================================================
    class fifo_gen #(parameter int DW = 8, parameter int DEPTH = 16);
        fifo_cfg     cfg;
        shape_e      wr_shape = SHAPE_RANDOM;
        shape_e      rd_shape = SHAPE_RANDOM;
        int unsigned wr_rate  = 60;      // percent, SHAPE_RANDOM only
        int unsigned rd_rate  = 60;
        int unsigned seed_w   = 32'h00C0_FFEE;
        int unsigned seed_r   = 32'h00BA_DA55;

        function new(fifo_cfg c);
            cfg = c;
            // Seed the generator once. Passing the same seed on every call
            // would return the same value every time, which is exactly the bug
            // that makes a "random" test never vary its traffic.
            void'($urandom(seed_w));
        endfunction

        function void set_shapes(shape_e ws, shape_e rs);
            wr_shape = ws;
            rd_shape = rs;
        endfunction

        function void set_rates(int unsigned wr_pct, int unsigned rd_pct);
            wr_rate = wr_pct;
            rd_rate = rd_pct;
        endfunction

        function bit next_wr_req(int unsigned cycle);
            bit req;
            case (wr_shape)
                SHAPE_RANDOM:    req = ($urandom_range(0, 99) < wr_rate);
                SHAPE_SPARSE:    req = ($urandom_range(0, 99) < 15);
                SHAPE_WR_BURST:  req = ((cycle % 12) < 8);
                SHAPE_RD_BURST:  req = ($urandom_range(0, 99) < 25);
                SHAPE_ALTERNATE: req = (((cycle / 16) % 2) == 0);
                default:         req = 1'b0;
            endcase
            return req;
        endfunction

        function bit next_rd_req(int unsigned cycle);
            bit req;
            case (rd_shape)
                SHAPE_RANDOM:    req = ($urandom_range(0, 99) < rd_rate);
                SHAPE_SPARSE:    req = ($urandom_range(0, 99) < 15);
                SHAPE_WR_BURST:  req = ($urandom_range(0, 99) < 25);
                SHAPE_RD_BURST:  req = ((cycle % 12) < 8);
                SHAPE_ALTERNATE: req = (((cycle / 16) % 2) == 1);
                default:         req = 1'b0;
            endcase
            return req;
        endfunction

        // Mix a walking pattern with noise. A stuck address bit or an off-by-one
        // word selection then shows up as a data mismatch rather than as a
        // silently matching value.
        function logic [DW-1:0] next_data(int unsigned cycle);
            logic [63:0] noise;
            noise = {$urandom(), $urandom()};
            return DW'((cycle * 8'h37) ^ noise);
        endfunction
    endclass

    //=========================================================================
    // Write driver
    //=========================================================================
    class fifo_wr_driver #(parameter int DW = 8, parameter int DEPTH = 16);
        virtual async_fifo_if #(DW, DEPTH).wr_drv vif;
        fifo_gen #(DW, DEPTH) gen;

        int unsigned cycle;
        bit          enable   = 1'b1;

        // Directed request: the next accepted slot carries this word instead of
        // generator traffic. Set by issue(), cleared when the request is driven.
        bit            dir_pending;
        logic [DW-1:0] dir_data;
        int unsigned   n_dir;

        function new(virtual async_fifo_if #(DW, DEPTH).wr_drv v,
                     fifo_gen #(DW, DEPTH) g);
            vif         = v;
            gen         = g;
            cycle       = 0;
            dir_pending = 1'b0;
            dir_data    = '0;
            n_dir       = 0;
        endfunction

        // Ask for one write of `d` on the next clock. The request is presented
        // on wr_en whether or not the FIFO is full; the DUT decides.
        task automatic issue(logic [DW-1:0] d);
            dir_data    = d;
            dir_pending = 1'b1;
            n_dir++;
        endtask

        task automatic quiesce();
            enable = 1'b0;
            vif.wr_cb.wr_en   <= 1'b0;
            vif.wr_cb.wr_data <= '0;
        endtask

        task automatic run();
            bit req;
            forever begin
                @(vif.wr_cb);
                if (!vif.wr_rst_n || !enable) begin
                    vif.wr_cb.wr_en   <= 1'b0;
                    vif.wr_cb.wr_data <= '0;
                    cycle = 0;
                end else if (dir_pending) begin
                    vif.wr_cb.wr_en   <= 1'b1;
                    vif.wr_cb.wr_data <= dir_data;
                    dir_pending       = 1'b0;
                    cycle             = cycle + 1;
                end else begin
                    req = gen.next_wr_req(cycle);
                    vif.wr_cb.wr_en   <= req;
                    vif.wr_cb.wr_data <= req ? gen.next_data(cycle) : '0;
                    cycle             = cycle + 1;
                end
            end
        endtask
    endclass

    //=========================================================================
    // Read driver
    //=========================================================================
    class fifo_rd_driver #(parameter int DW = 8, parameter int DEPTH = 16);
        virtual async_fifo_if #(DW, DEPTH).rd_drv vif;
        fifo_gen #(DW, DEPTH) gen;

        int unsigned cycle;
        bit          enable = 1'b1;

        bit          dir_pending;
        int unsigned n_dir;

        function new(virtual async_fifo_if #(DW, DEPTH).rd_drv v,
                     fifo_gen #(DW, DEPTH) g);
            vif         = v;
            gen         = g;
            cycle       = 0;
            dir_pending = 1'b0;
            n_dir       = 0;
        endfunction

        task automatic issue_rd();
            dir_pending = 1'b1;
            n_dir++;
        endtask

        task automatic quiesce();
            enable = 1'b0;
            vif.rd_cb.rd_en <= 1'b0;
        endtask

        task automatic run();
            bit req;
            forever begin
                @(vif.rd_cb);
                if (!vif.rd_rst_n || !enable) begin
                    vif.rd_cb.rd_en <= 1'b0;
                    cycle = 0;
                end else if (dir_pending) begin
                    vif.rd_cb.rd_en <= 1'b1;
                    dir_pending     = 1'b0;
                    cycle           = cycle + 1;
                end else begin
                    req = gen.next_rd_req(cycle);
                    vif.rd_cb.rd_en <= req;
                    cycle           = cycle + 1;
                end
            end
        endtask
    endclass

    //=========================================================================
    // Write monitor
    //=========================================================================
    class fifo_wr_monitor #(parameter int DW = 8, parameter int DEPTH = 16);
        virtual async_fifo_if #(DW, DEPTH).wr_mon vif;
        fifo_model    #(DW, DEPTH) sb;
        fifo_coverage #(DEPTH)     cov;

        longint unsigned seq;
        int unsigned     n_accepted;
        int unsigned     n_rejected_full;
        int unsigned     n_requests;
        bit              last_accepted;   // outcome of the latest request

        function new(virtual async_fifo_if #(DW, DEPTH).wr_mon v,
                     fifo_model #(DW, DEPTH) m,
                     fifo_coverage #(DEPTH) c);
            vif  = v;
            sb   = m;
            cov  = c;
            seq  = 0;
        endfunction

        task automatic run();
            fifo_txn #(DW) t;
            bit req, acc;
            forever begin
                @(vif.wr_mon_cb);
                if (vif.wr_rst_n) begin
                    req = vif.wr_mon_cb.wr_en;
                    acc = req && !vif.wr_mon_cb.wr_full;
                    n_requests += req;
                    if (req) last_accepted = acc;
                    if (req && !acc) n_rejected_full++;
                    cov.sample_write(req, acc, vif.wr_mon_cb.wr_full, sb.size());
                    if (acc) begin
                        t       = new(TXN_WRITE);
                        t.data  = vif.wr_mon_cb.wr_data;
                        t.seq   = seq++;
                        t.stamp = $time;
                        sb.on_write(t);
                        n_accepted++;
                    end
                end
            end
        endtask
    endclass

    //=========================================================================
    // Read monitor
    //=========================================================================
    class fifo_rd_monitor #(parameter int DW = 8, parameter int DEPTH = 16);
        virtual async_fifo_if #(DW, DEPTH).rd_mon vif;
        fifo_model    #(DW, DEPTH) sb;
        fifo_coverage #(DEPTH)     cov;

        // Directed tests read the most recently delivered word from here.
        fifo_txn #(DW)   last_acc;
        bit              have_last;

        longint unsigned seq;
        int unsigned     n_accepted;
        int unsigned     n_rejected_empty;
        int unsigned     n_requests;
        bit              last_accepted;

        function new(virtual async_fifo_if #(DW, DEPTH).rd_mon v,
                     fifo_model #(DW, DEPTH) m,
                     fifo_coverage #(DEPTH) c);
            vif       = v;
            sb        = m;
            cov       = c;
            have_last = 1'b0;
            seq       = 0;
        endfunction

        task automatic run();
            fifo_txn #(DW) t;
            bit req, acc;
            forever begin
                @(vif.rd_mon_cb);
                if (vif.rd_rst_n) begin
                    req = vif.rd_mon_cb.rd_en;
                    acc = req && !vif.rd_mon_cb.rd_empty;
                    n_requests += req;
                    if (req) last_accepted = acc;
                    if (req && !acc) n_rejected_empty++;
                    cov.sample_read(req, acc, vif.rd_mon_cb.rd_empty);
                    if (acc) begin
                        t       = new(TXN_READ);
                        // FWFT: the word presented on the accept edge is the one
                        // consumed, so sample it from the same clocking block.
                        t.data  = vif.rd_mon_cb.rd_data;
                        t.seq   = seq++;
                        t.stamp = $time;
                        void'(sb.on_read(t));
                        last_acc  = t;
                        have_last = 1'b1;
                        n_accepted++;
                    end
                end
            end
        endtask
    endclass

endpackage

`default_nettype wire
