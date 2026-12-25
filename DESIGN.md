# tampdb Design Specification

An embedded LSM-tree key-value storage engine written in pure Baf, taking the proven strengths of RocksDB, Pebble, and Badger while omitting their complexity and failure modes.

## Goals

- **Flexible & general-purpose:** Raw `[]u8` keys and values; predictable latency across small-KV, scan-heavy, and mixed workloads.
- **Importable pure-Baf library:** Zero C dependencies; built directly on Baf's `std/` (`os`, `hash/crc32`, `compress/zstd`, `atomic`, `sync`, `task`, `unsafe`, `iter`).
- **Simple, rock-solid core:** Clean layering, small public API, crash-safe file protocol, and deterministic oracle + crash-injection testing from day 1.
- **GC-friendly memory layout:** Arena-slab skiplist memtables (no per-entry GC pointers) and an off-heap `mmap`-backed refcounted block cache invisible to GC tracing.

## What We Take & What We Leave Out

- **From RocksDB:** Dynamic leveled compaction, trivial moves, WAL group commit, prefix-compressed data blocks with restart points, optional zstd compression, incremental CRC-32C `MANIFEST`. *(Omitted: 300+ knobs, cliff write stalls, range deletes mixed into data blocks, column families, merge operators.)*
- **From Pebble:** Strict layering, immutable refcounted `Version` snapshots, separate pre-fragmented `rangedel` block per SST, injectable `FS` + deterministic crash/oracle tests. *(Omitted: distributed/virtual SST/shared storage machinery.)*
- **From Badger:** Clean MVCC sequence-number snapshots, future threshold-based key/value separation (Phase 2 flush/compaction-time blob files) and optional OCC transactions. *(Omitted: mandatory vLog for small values, online vLog GC stalls, `mmap`-by-default storage, forced retry loops for plain KV ops.)*

## Key & MVCC Model

- **Internal key:** `user_key || trailer (8-byte LE u64)` where `trailer = (seq << 8) | kind`.
  - `seq`: strictly monotonic 56-bit sequence number.
  - `kind`: `delete = 0`, `put = 1`, `range_delete = 2`, `put_blob = 3` (reserved for Phase 2).
- **Order:** `user_key` ascending (`bytes.compare`), then `trailer` descending (newest version first).
- **Visibility:** `visible_seq` advances with atomic `release` only after WAL write and memtable apply finish. Readers capture `read_seq = visible_seq.load(acquire)`.
- **Snapshots:** Active snapshot sequence numbers are tracked so compaction never drops versions or tombstones needed by an open snapshot.

## On-Disk Layout

```text
<db>/
  LOCK              # flock(LOCK_EX | LOCK_NB) single-writer lock
  CURRENT           # active MANIFEST filename (atomic rename)
  MANIFEST-NNNNNN   # framed CRC-32C log of VersionEdits
  NNNNNN.wal        # framed CRC-32C write-ahead log of WriteBatches
  NNNNNN.sst        # immutable sorted string table
```

### Framed Log (WAL & MANIFEST)
- 32 KiB physical blocks with 7-byte headers: `masked_crc32c u32`, `len u16`, `type u8` (`full=1, first=2, middle=3, last=4`).
- Torn tail frames terminate recovery cleanly.

### SST Format
```text
[ data block 0 .. N-1 ]
[ filter block (optional, tagged: 1=blocked_bloom, 2=ribbon) ]
[ rangedel block (optional, pre-fragmented non-overlapping spans) ]
[ index partition blocks (when 2-level index active) ]
[ index block (or top-level index when footer flag bit 0 is set) ]
[ metaindex block ]
[ footer (64 bytes: magic, version, flags, handles, masked_crc32c) ]
```
- Every block has a 5-byte trailer: `compression u8 (0=none, 1=zstd)` + `masked_crc32c u32`.
- Data blocks use prefix compression with restart points every 16 keys.
- **Hybrid filters (`FilterPolicy.hybrid`):** 64-byte cache-line blocked Bloom filters on L0/L1 for fast flushes, 64-bit Ribbon filters (8-bit fingerprint, ~0.39% FP) on L2+.
- **Two-level partitioned index:** automatically activated when an SST's index exceeds `index_block_size`; only the tiny top-level index stays resident while 2nd-level index partitions flow through the off-heap SIEVE `BlockCache`.
- **L0 sublevels:** `Version` partitions L0 files into the minimum number of non-overlapping sublevels (strictly preserving newer-above-older order for overlapping ranges), enabling $O(\log m)$ binary search on L0 gets and single `LevelIter` scans per sublevel.
- `FileMeta` bounds (`smallest`, `largest`, `largest_exclusive`) cover both point keys and range-delete endpoints.

### Blob Files (`NNNNNN.blob`)
- Values `>= blob_threshold` (default `4 KiB`) are separated into immutable `.blob` files during flush, leaving a compact `BlobHandle` (`file_num`, `offset`, `record_size`, `value_size`) in the SST under `KeyKind.put_blob`.
- Normal L1..Ln compaction copies handles by reference without reading blob bytes, while tracking exact discarded bytes per blob file in `MANIFEST`.
- Blob files with `>= 50%` garbage are rewritten during compaction; a `.blob` file is unlinked only once zero SSTs across all live `Version`s reference it in `blob_refs`.

### Transactions & Online Checkpoints
- **Optimistic MVCC (`begin` / `update` / `view`):** Reads observe a fixed snapshot plus uncommitted local writes (via a local overlay `MemTable` supporting forward and reverse scans). On `commit()`, a commit-conflict oracle validates point and range read sets against concurrent commits since `read_seq`, returning `err_conflict()` on conflict and incurring zero tracking overhead when no transactions are active.
- **Online Checkpoints (`checkpoint(dest_dir)`):** Flushes active data, pins the current `Version`, hardlinks immutable `.sst` and `.blob` files (falling back to copying across devices), and writes a self-contained `MANIFEST-000001` + `CURRENT`.

## Crash-Safety Invariants

1. Hold `flock(LOCK_EX | LOCK_NB)` on `LOCK` for the lifetime of `DB`.
2. Never overwrite an existing `.sst` file.
3. Always `fdatasync(file)` before referencing a file in `MANIFEST` or swapping `CURRENT`, and `fsync(dir)` after creates/renames.
4. Never unlink an obsolete file until the synced `MANIFEST` drops it and its refcount reaches zero.
5. Verify invariants continuously using `MemFS` crash-replay and differential oracle tests.
