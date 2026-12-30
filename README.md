# MESI Cache-Coherence Model

A SystemVerilog model of four private caches kept coherent by the MESI snooping protocol on a shared bus, with a testbench that checks every read against a golden memory, checks the single-writer / multiple-reader invariant on every cycle, and reports hit rate, miss rate and miss penalty for four workloads.

> **About this repository.** This is a clean, fully commented rebuild of my MESI cache-coherence model, written with AI assistance in December 2026. The original modelled MESI state transitions in SystemVerilog and reported hit rate, miss rate and miss penalty; this version adds the coherence checks and an injected bug, and runs on the open-source Verilator simulator so every result below can be reproduced.

## Results from this code

4 cores, 8 one-word lines per direct-mapped cache, 2,000 requests per core. A hit takes 1 cycle.

| Workload | Hit rate | Miss rate | Avg miss penalty | Fills from memory / from an M cache | Invalidations | Result |
| --- | --- | --- | --- | --- | --- | --- |
| private: each core on its own 8 words | 99.6% | 0.4% | 37.7 cycles | 32 / 0 | 0 | PASS |
| shared_read: one shared 8-word table, 2% writes | 92.0% | 8.0% | 13.9 cycles | 326 / 160 | 458 | PASS |
| contended: all cores read and write 4 words | 37.8% | 62.2% | 23.8 cycles | 1,289 / 3,051 | 4,336 | PASS |
| mixed: 60% private, 30% shared table, 10% hot words | 44.4% | 55.6% | 40.0 cycles | 3,639 / 602 | 775 | PASS |
| Injected bug: BusUpgr leaves the other sharers valid | | | | | | FAIL, as it must: SWMR check fires |

Every passing run had zero read mismatches, zero single-writer violations and zero stale-memory checks. Full output: [`results/regression.txt`](results/regression.txt).

What the numbers say:

- **Private data costs no coherence traffic.** Only the 32 cold misses touch the bus, and their penalty is mostly waiting for the bus while the other cores take their own cold misses.
- **Read-shared data settles in S.** Each rare write invalidates the other copies, and the re-reads after it are what make up the 8% miss rate.
- **Contended data ping-pongs.** Each write moves ownership, so 70% of fills come from another cache's M copy rather than from memory, and 8,000 requests cause 4,336 invalidations.
- **Mixed traffic adds conflict misses.** Private words and the shared table map to the same sets of a direct-mapped cache, so they keep evicting each other; 1,250 of those evictions are dirty and need a writeback.

## The protocol

| Event | Requester | Other caches holding the line |
| --- | --- | --- |
| Read hit (M, E or S) | no change, 1 cycle | none |
| Write hit in M | no change, 1 cycle | none |
| Write hit in E | E -> M silently, 1 cycle | none (E means nobody else has it) |
| Write hit in S | BusUpgr, then S -> M | S -> I |
| Read miss | BusRd, then E if nobody else had it, else S | M -> S (supplies data, memory updated), E -> S |
| Write miss | BusRdX, then M | any -> I (an M copy supplies its data first) |

Bus latency: 2 cycles for BusUpgr, 5 when another cache's M copy supplies the line, 10 from memory, plus 5 to write back a dirty victim. The bus runs one transaction at a time with round-robin arbitration, so a miss penalty includes the time spent waiting for the bus.

Two details that matter for correctness:

- **The transaction type is chosen when the bus is granted, not when the request arrives.** A line that was S when its write request arrived can be invalidated by another core's BusRdX while it waits, turning an upgrade into a full BusRdX.
- **All snoop effects land in the cycle the transaction completes,** and a local hit to the set being updated that cycle waits one cycle. Together these make the bus the single point of serialization, which is what makes a single golden memory a valid reference.

## Verification

| Check | When | Catches |
| --- | --- | --- |
| Data value: each read returns the last value written to that address by any core | every response | lost writes, stale copies, wrong owner supplying data |
| Single writer, multiple readers: one M/E holder and all others I, or any number in S | every cycle, every address | missed invalidations, two owners |
| Memory is current for every line no cache holds in M | every cycle, every address | missing flushes and writebacks |

Each written value carries the writer's core number in its top byte, so a mismatch shows whose data leaked. The injected bug (`+define+MESI_BUG_UPGRADE`) makes BusUpgr skip invalidating the other sharers; the single-writer check catches it on the first upgrade with a sharer present.

## How to run

Needs Verilator 5 (with `--timing`), for example from the [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build).

```
./sim/regress.sh                                    # four workloads and the injected bug
verilator --binary --timing --assert --top-module tb_mesi -Mdir build/obj \
    rtl/mesi_system.sv tb/tb_mesi.sv -o sim
./build/obj/sim +WORKLOAD=contended +REQS=2000 +SEED=1
```

## Files

| File | What it holds |
| --- | --- |
| [`rtl/mesi_system.sv`](rtl/mesi_system.sv) | Cache arrays, local hit logic, bus arbiter, transaction latency, snoop and fill logic, statistics counters |
| [`tb/tb_mesi.sv`](tb/tb_mesi.sv) | Four cores issuing random traffic, golden memory, the three coherence checks, the report |
| [`sim/regress.sh`](sim/regress.sh) | Builds the clean and buggy versions and runs every workload |

## Limits and next steps

- One-word lines and an atomic bus keep the model readable; real caches use multi-word lines and split-transaction buses with transient states.
- Next: rebuild the checks as a UVM environment with one agent per cache and state-transition coverage.

## License

MIT, see [LICENSE](LICENSE).
