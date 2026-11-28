#=============================================================================
# Makefile : asynchronous FIFO verification
#
#   make          lint, build and run the testbench
#   make sim      same as above (build + run)
#   make lint     Verilator lint only, warnings treated as errors
#   make sweep    run the same environment over several FIFO shapes
#   make wave     rebuild with FST tracing (dump.fst)
#   make clean
#
# Configuration override, e.g. a 32-bit FIFO that is 64 entries deep:
#   make sim DW=32 DEPTH=64
#=============================================================================

RTL      = rtl/async_fifo.sv
TB_DEFS  = tb/async_fifo_util_pkg.sv tb/async_fifo_pkg.sv tb/async_fifo_agent.sv \
           tb/async_fifo_if.sv tb/async_fifo_checker.sv tb/tb_async_fifo.sv
SOURCES  = $(RTL) $(TB_DEFS)

TOP      = tb_async_fifo
OBJ      = obj_dir
DW       ?= 8
DEPTH    ?= 16

# -std=c++20 is needed by the Verilator 5.x runtime for its coroutine support
VFLAGS   = --binary --timing --assert --top-module $(TOP) \
           -GDATA_WIDTH=$(DW) -GDEPTH=$(DEPTH) \
           -CFLAGS "-std=c++20" -LDFLAGS "-std=c++20"

.PHONY: all sim lint run sweep wave clean help

all: sim

#-----------------------------------------------------------------------------
# Lint: the core must be clean on its own, and the checker must elaborate
#-----------------------------------------------------------------------------
lint:
	@command -v verilator >/dev/null 2>&1 || { \
		echo "verilator not found. Install Verilator 5.x, e.g."; \
		echo "  pip install --user verilator   # ships a self-contained build"; \
		exit 1; }
	verilator --lint-only -Wall --top-module async_fifo $(RTL)
	verilator --lint-only -Wall -Itb --top-module async_fifo_checker \
		$(RTL) tb/async_fifo_util_pkg.sv tb/async_fifo_checker.sv
	@echo "lint clean"

#-----------------------------------------------------------------------------
# Build and run
#-----------------------------------------------------------------------------
sim: lint
	verilator $(VFLAGS) $(SOURCES) && ./$(OBJ)/V$(TOP)

run: sim

#-----------------------------------------------------------------------------
# Sweep: the same environment over very different widths and depths
#-----------------------------------------------------------------------------
sweep:
	@set -e; for cfg in "8 16" "1 2" "16 4" "32 64" "64 256"; do \
		set -- $$cfg; \
		echo ""; \
		echo "### DATA_WIDTH=$$1 DEPTH=$$2"; \
		$(MAKE) --no-print-directory sim DW=$$1 DEPTH=$$2 | tail -n 14; \
	done

wave:
	verilator $(VFLAGS) --trace-fst $(SOURCES) && ./$(OBJ)/V$(TOP)
	@command -v gtkwave >/dev/null 2>&1 && gtkwave dump.fst || \
		echo "trace written to dump.fst (install gtkwave to view it)"

clean:
	rm -rf $(OBJ) dump.fst dump.vcd simv simv.vcd *.vvp

help:
	@echo "targets  : all sim lint run sweep wave clean"
	@echo "variables: DW=<data width>  DEPTH=<fifo depth, power of two>"
