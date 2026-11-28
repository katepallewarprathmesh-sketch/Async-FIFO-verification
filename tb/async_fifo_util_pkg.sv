//=============================================================================
// async_fifo_util.sv
//
// Small shared helpers used by the testbench and the checker.
//
// errs_c is a tiny failure collector. Every checker, scoreboard and test
// component reports into one instance, so the final verdict is a single
// number and a failed run can never be masked by a passing component.
//
// Reporting uses $display rather than $error on purpose: Verilator turns an
// unfiltered $error into a simulator abort, which hides every later failure.
// The verdict at the end of the test uses $fatal(1) instead, so `make` exits
// non-zero on a red run and CI fails loudly.
//=============================================================================

`timescale 1ns/1ps
`default_nettype none

// The file holds a package by design; the DECLFILENAME waivers below keep the
// lint run strict about everything else.
/* verilator lint_off DECLFILENAME */
package async_fifo_util_pkg;

    class errs_c;
        int unsigned count;
        string       origin;

        function new(string o = "TB");
            count  = 0;
            origin = o;
        endfunction

        function void add(string msg);
            count++;
            $display("[%s] ERROR at %0t: %s", origin, $time, msg);
        endfunction

        function void add_tagged(string tag, string msg);
            count++;
            $display("[%0s] ERROR at %0t: %s", tag, $time, msg);
        endfunction

        function bit any();
            return (count != 0);
        endfunction

        function string summary();
            return $sformatf("%0d error(s)", count);
        endfunction
    endclass

endpackage
/* verilator lint_on DECLFILENAME */

`default_nettype wire
