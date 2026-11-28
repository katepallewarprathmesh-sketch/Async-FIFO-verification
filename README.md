# Async FIFO verification

A parameterized **dual-clock (asynchronous) FIFO** written in SystemVerilog,
together with a class-based verification environment and a set of
clock-domain-crossing assertions.

The design is genuinely asynchronous: two independent clock domains, Gray-coded
pointers, and a two-flop synchronizer per pointer. Nothing is shared between the
domains other than the Gray-coded pointer values and the dual-port memory.

## Files

| File | Purpose |
| --- | --- |
| `rtl/async_fifo.sv` | The FIFO. Dual clock, Gray-code pointer CDC, FWFT read port. |
| `tb/async_fifo_if.sv` | Dual-clock interface with drive and sample clocking blocks. |
| `tb/async_fifo_util_pkg.sv` | Shared failure collector used by every component. |
| `tb/async_fifo_pkg.sv` | Configuration, transactions, reference model, coverage. |
| `tb/async_fifo_agent.sv` | Generator, write/read drivers, write/read monitors. |
| `tb/async_fifo_checker.sv` | Self-checking assertion module (CDC protocol, FWFT, reset). |
| `tb/tb_async_fifo.sv` | Top level: five directed and random phases plus the verdict. |
| `Makefile` | Lint, build, run, configuration sweep, waveform dump. |

## Design

```text
        write domain                              read domain
  wr_en, wr_data                                    rd_en
        |                                             |
   wr_bin  ->  wr_gray  ---(2FF sync)--->  wr_gray_sync2 --> empty test --> rd_empty
        |                                             |
   wr_full <-- (2FF sync) <-- rd_gray  <---  rd_gray <--  rd_bin
        |                                             |
        +-----------> dual-port memory <--------------+
                            rd_data (FWFT)
```

* `DEPTH` must be a power of two. The pointer is `ADDR_WIDTH+1` bits wide; the
  extra MSB distinguishes "full" from "empty" without an occupancy counter in
  either domain.
* The only signals that cross a clock domain are Gray-coded pointers. A Gray
  code changes by exactly one bit per increment, so a value sampled while it is
  changing is either the old or the new pointer, never a corrupted mix.
* `wr_full` is computed in the write domain from the synchronized read pointer;
  `rd_empty` in the read domain from the synchronized write pointer. Both are
  registered, so neither flag glitches.
* The read port is first-word-fall-through: `rd_data` always presents the word at
  the read pointer and is valid whenever `rd_empty` is low.

Handshakes:

| Direction | Accepted when | Effect |
| --- | --- | --- |
| Write | `wr_en && !wr_full` | `wr_data` stored, write pointer advances |
| Read | `rd_en && !rd_empty` | word on `rd_data` consumed, read pointer advances |

Resets are per domain: asynchronous assert, synchronous release. Each domain
must stay in reset for at least two destination clock cycles so the
synchronizers settle to a known value.

## Running

Verilator 5.x is the default. A self-contained build can be installed without
root:

```sh
pip install --user verilator
make
```

Other targets:

```sh
make lint                  # lint only, warnings are errors
make sim DW=32 DEPTH=64    # other widths and depths
make sweep                 # 8/16, 1/2, 16/4, 32/64, 64/256
make wave                  # FST trace in dump.fst
make clean
```

`make` returns a non-zero exit status when the verification fails, so it can be
used directly in CI.

## Verification environment

The environment is deliberately dependency free: plain SystemVerilog classes,
no UVM installation needed. It runs unchanged on Verilator.

```text
    generator
       |                 +--> wr_monitor --> scoreboard (golden queue)
       v                 |                     ^
   wr_driver --DUT--> interface                |
       ^                 |                     v
       |                 +--> rd_monitor --> scoreboard
    rd_driver  (independent clock, independent reset)
                              |
                         checker (SVA)
```

* **Scoreboard** - a golden queue fed only by writes the DUT accepted and
  drained only by words the DUT delivered. It checks data order and content
  across the clock boundary and that the FIFO never accepts more than `DEPTH`
  words. The writer and reader run as separate processes on separate clocks, so
  ordering is not assumed, it is verified.
* **Monitors** - one per domain, sampling with a clocking block so the
  scoreboard sees pre-edge values, exactly what the DUT decided at that edge.
* **Coverage** - hand-written bins, printed at the end of the run: request
  counts, accepted and rejected counts, back-to-back accepts, full/empty cycles
  and all `0..DEPTH` occupancy bins.

### Phases

| Phase | What it proves |
| --- | --- |
| 1. Basic | Words written in one domain come out, unchanged and in order, in the other. |
| 2. Boundaries | Filling to `DEPTH` raises `wr_full`; writes while full are dropped; draining raises `rd_empty`; reads while empty deliver nothing. |
| 3. Ratio sweep | Writer at 4 ns / reader at 23 ns and then the reverse; also checks that a fast reader starves on empty rather than inventing data. |
| 4. Random traffic | 1200 write-clock cycles of concurrent traffic with alternating writer-heavy and reader-heavy windows; every occupancy bin is hit. |
| 5. Reset | Reset while the FIFO holds data, the two domains released at different times, then proof that both directions still work. |

### Assertions

Checked by `tb/async_fifo_checker.sv`, each property confined to one clock
domain:

* `wr_gray_ptr` and `rd_gray_ptr` change by at most one bit per domain clock
  (the property that makes the synchronizers safe).
* Pointers, flags and accepted write data are never `X`/`Z`.
* A pointer moves if and only if a transfer was accepted on that edge.
* `wr_full` is registered, so it cannot drop in the cycle after it rose.
* `rd_data` is stable while the head word has not been consumed (FWFT contract).
* Both domains leave reset with a cleared pointer and the expected flag value.

## Verification results

* `make` passes on every run: 0 errors, 0 assertion violations, all occupancy
  bins covered.
* Five FIFO shapes verified end to end: width/depth of 8/16, 1/2, 16/4, 32/64
  and 64/256.
* Full occupancy coverage for every configuration: 17/17 bins at depth 16,
  257/257 bins at depth 256.
* Mutation tested against the bugs that matter in a CDC design - a wrong
  full/empty test, a binary pointer crossing the domain, missing overflow
  protection, a non-FWFT read port and spurious pointer movement - and all of
  them are caught by the scoreboard and the assertions together.
* `main` is always green: the run ends in `$fatal`, so a regression fails the
  build instead of passing quietly.

## Highlights

* **True dual-clock design** - two independent clocks, two independent resets.
* **Gray-code CDC** - one bit changes per pointer increment, so a synchronized
  pointer is always a legal value, never a corrupted mix.
* **No shared arithmetic** - full and empty are computed from the synchronized
  Gray pointers, so no counter is ever replicated across the boundary.
* **First-word-fall-through reads** - data is available on the cycle the word
  arrives, with no output register latency.
* **Registered flags** - glitch-free `wr_full` and `rd_empty` on every clock.
* **Power-of-two depths** - the extra pointer MSB removes the need for an
  occupancy counter and is checked at elaboration time.

## License

See `LICENSE`.
