# A Postgres 19 fork whose write-ahead log stops queueing on locks

This branch, `stu/wal-no-insert-lock`, is an experimental fork of PostgreSQL 19. Its goal is a write path that stops queueing on locks and keeps the disk and CPU busy instead, at about 3x stock throughput, with durability unchanged.

**Where it stands.** On a shared test machine with 256 clients, the fork writes WAL 2.7 to 3.1 times as fast as stock Postgres 19 on bulk inserts, and about twice as fast on small commits. In both cases it keeps the disk at its measured bandwidth limit. With fewer clients, small commits do not fill the disk. With `synchronous_commit` and `fsync` on, as in these tests, commits are synced to disk before they return, exactly as in stock. With the log on a RAM disk, where the disk cannot be the limit, it peaks at 17.1 million log records a second against stock's 6.2 million, 2.8x.

WAL, the write-ahead log, is the journal every change is written to before the data files. After a crash, Postgres replays it to recover. With the default `synchronous_commit = on` and `fsync = on`, a commit returns only once its WAL record is on disk.

## Why

A UTXO store (the set of unspent transaction outputs of a blockchain node) runs on Postgres 19 on a 96-core AMD EPYC 9655 server. It stopped at about 4 million WAL records a second. At that point 100 to 200 backends (one server process per client connection) were waiting to insert into the WAL, and two thirds of the cores were idle. The disk had bandwidth to spare. The limit was how stock Postgres lets backends into the WAL.

## What changed

Stock Postgres puts every WAL record through three steps:
1. Reserve space at the end of the log. That is one shared position, guarded by a spinlock.
2. Copy the record into shared WAL buffers, holding one of 8 insertion locks.
3. At commit, write the buffers to disk and fsync them (wait until the disk confirms the data is stored). One process does this at a time.

The fork changes each step, in four stages.

**Stage 1: reserve with one atomic instruction.** Upstream commitfest patch 5633 (v9) replaces the reservation spinlock with a 128-bit compare-and-swap (CAS). The CAS is a single CPU instruction that updates the log's end position and the previous record's start together. Each record needs the previous record's start for its `xl_prev` field, the back-link that recovery uses to check the chain of records. This stage also raised the insertion locks from 8 to 64.

**Stage 2: no insertion locks.** The 8 locks also told the log writer how far each in-progress copy had got, so it never wrote a page still being filled. The fork replaces them with 256 insertion slots. Each slot publishes how far its backend's copy has got, and nobody has to take a lock to read it. Every other job the locks did is kept: checkpoints, `full_page_writes` changes and log-segment switches still briefly hold back all new insertions. Also, when the WAL buffers are full, a backend now writes out every finished page, not only the one it needs.

**Flush side: a pipelined flush.** Writing WAL to the kernel and syncing it to disk now happen under separate locks. Backends keep writing new WAL while one backend waits on fsync. With `synchronous_commit` and `fsync` on, a commit still returns only after an fsync that covers its own record.

**Stage 3: reserve in groups.** With many backends, the single CAS on the log's end becomes the wall. It tops out near 12 million a second on the test machine, because the cache line holding it has to move between cores for every swap. So backends that arrive at the same moment form a group, and one of them reserves for all of them.

For example, take backends A, B and C, each with a record of 120, 200 and 64 bytes. The log currently ends at byte 10,000. A arrives first and becomes the group's leader. B and C join A's group. A reserves 384 bytes with one CAS, moving the end from 10,000 to 10,384. It then hands out the positions:
- A writes at 10,000.
- B writes at 10,120, with `xl_prev` pointing at 10,000.
- C writes at 10,320, with `xl_prev` pointing at 10,120.

The record after the group points back at C. The log's end moved once for three records.

A backend first tries to reserve alone, with one CAS. It joins groups only after that CAS fails, so a lightly loaded server pays nothing for grouping.

## Results

All figures come from one shared 128-thread AMD EPYC 9554 test box. Its WAL disk is a two-drive NVMe mirror, shared with other workloads. Stock and fork runs were interleaved.
- Each disk run gives the median of its per-second samples from seconds when other workloads wrote less than 100 MB/s. A range spans 3 or 4 separate runs; a single number is one run. Treat them as estimates.
- Each RAM-disk figure is the median of 5 interleaved rounds of 10-second windows. These figures measure the insert path alone, because no disk is involved.

**Real disk**, with synchronous commit, data checksums and full-page writes on. fio measured the mirror's ceiling at 360 to 418 MB/s, depending on how much is written between syncs.

| Workload | Stock Postgres 19 | Fork |
|---|---|---|
| Bulk inserts, 256 clients, 64 rows a commit | 134 MB/s | 366-411 MB/s |
| Small commits, 256 clients, about 16 records a commit | 158-175 MB/s | 314-357 MB/s |
| Small commits, 64 clients | 133 MB/s | 245-278 MB/s |

On bulk inserts, the fork's WAL plus the other workloads' writes reached 376 to 414 MB/s, which is the disk's ceiling. With 64 clients, too few commits arrive during each fsync to fill the disk.

**RAM disk**: WAL records a second, small records written with `pg_logical_emit_message`.

| Clients | Stock | Fork |
|---|---|---|
| 16 | 6.2M | 9.7M |
| 64 | 2.6M | 14.7M |
| 128 | 2.9M | 17.1M |
| 256 | 3.1M | 14.8M |
| Bulk inserts, 256 clients | 1.5M | 11.4M |

Stock is fastest at 16 clients and slows beyond that, as backends queue on its insertion locks.

## Durability

Nothing about what is logged, or when it is flushed, has changed:
- `fsync`, `full_page_writes` and `synchronous_commit` behave as in stock.
- Each record's `xl_prev` back-link is kept.
- The WAL and control-file formats are stock's. Stock Postgres 19.0 recovers WAL written by the fork, and the fork recovers stock's.

What was tested:
- **Crash loops:** 25 cycles per build. Each cycle kills the server with `kill -9` under load, then recovers it. After each cycle, `pg_waldump` reads every record to the end, `amcheck` (Postgres's index and heap consistency checker) finds no fault, and every commit acknowledged to a client is present.
- **Cross-build crash loops:** 20 cycles in each direction, one starting from a cluster stock created and one from a cluster the fork created. Each crash under load on one build is recovered by the other, alternating, with the same checks after every recovery.
- **Replication and restore:** a streaming replica replays to identical data. A point-in-time restore from a base backup stops at a named point with exactly the data the primary had there.
- **The full regression and TAP test suite**, in three configurations: defaults, every small record grouped, and grouping off.
- **A new test**, `src/test/recovery/t/063_wal_grouped_reservation.pl`. It pauses backends with injection points in each narrow window of the group protocol.
- **Independent code review** of every change.

## New settings

| Setting | Default | Change it with | What it does |
|---|---|---|---|
| `wal_pipelined_flush` | on | restart | Writes WAL while another backend syncs it. |
| `wal_grouped_reservation` | on | reload | Lets small records reserve WAL space in groups. |
| `wal_early_writeback` | off | reload | Starts disk writeback as soon as WAL is written. It helped only very large commits. |
| `wal_group_join_slots` | 8 | reload | Developer setting: how many places groups can form. |
| `wal_group_direct_first` | on | reload | Developer setting: try to reserve alone before joining a group. |

## Building

Build it like Postgres 19, with one addition on x86-64. The compiler must be allowed to emit the 128-bit CAS instruction (`cmpxchg16b`), so add `-mcx16` to the C flags, or use `-march=x86-64-v2` or later:

```
meson setup build -Dc_args=-mcx16
ninja -C build install
```

or

```
./configure CFLAGS="-O2 -mcx16"
make && make install
```

The meson setup output says whether native 128-bit CAS is available. Without it, reservation falls back to a spinlock. That is correct, but slow.

## Status

This is experimental. It has not been reviewed by the PostgreSQL project, and it is not ready for production. All measurements so far come from one test machine.

## Credits

- **Commitfest patch 5633**, by Zhiguo Zhou and Yura Sokolov, which introduced the 128-bit CAS reservation that Stage 1 applies.
- **MySQL 8's redo log**, for reserving log space without a lock and tracking in-progress copies separately from reservation.
- **Aether** (Johnson et al., VLDB 2010), for consolidating concurrent log inserts into groups, and for flush pipelining.
- **openGauss**, for its lock-free WAL insertion work.

## Licence

The PostgreSQL Licence, unchanged; see `COPYRIGHT`.

---

PostgreSQL Database Management System
=====================================

This directory contains the source code distribution of the PostgreSQL
database management system.

PostgreSQL is an advanced object-relational database management system
that supports an extended subset of the SQL standard, including
transactions, foreign keys, subqueries, triggers, user-defined types
and functions.  This distribution also contains C language bindings.

Copyright and license information can be found in the file COPYRIGHT.

General documentation about this version of PostgreSQL can be found at
<https://www.postgresql.org/docs/19/>.  In particular, information
about building PostgreSQL from the source code can be found at
<https://www.postgresql.org/docs/19/installation.html>.

The latest version of this software, and related software, may be
obtained at <https://www.postgresql.org/download/>.  For more information
look at our web site located at <https://www.postgresql.org/>.
