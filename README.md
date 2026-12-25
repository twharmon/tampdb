# tampdb

An embedded LSM-tree key-value storage engine written in pure [Baf](../baf), with zero C dependencies.

**tampdb** combines proven ideas from RocksDB, Pebble, and Badger while omitting their complexity and failure modes:

- **Raw `[]u8` keys & values** with MVCC sequence numbers, snapshots, and half-open range deletions (`delete_range`) stored in separate pre-fragmented SST blocks.
- **GC-friendly memory layout:** slab-arena lock-free skiplist memtables and a sharded off-heap (`mmap`) SIEVE block cache invisible to Baf's garbage collector.
- **Threshold-based immutable blob files:** small values stay inline; large values (`>= 4 KiB` by default) separate into immutable zstd/CRC-32C `.blob` files at flush time with reference-counted GC during compaction.
- **Hybrid filters & partitioned indexes:** 64-byte cache-line blocked Bloom filters on L0/L1, 64-bit Ribbon filters on L2+, and automatic two-level partitioned SST indexes for large tables.
- **Pebble-style L0 sublevels & dynamic leveled compaction:** $O(\log m)$ binary search per L0 sublevel, trivial moves, and smooth backpressure.
- **WAL group commit & crash safety:** 32 KiB framed CRC-32C WAL and `MANIFEST`, `flock` single-writer locking, atomic `CURRENT` swaps, and `MemFS` crash-replay testing.
- **Optimistic MVCC / SSI transactions & online checkpoints:** `db.begin()` / `db.update(...)` with point and phantom range conflict detection (`err_conflict()`), plus hardlink-based `db.checkpoint(dest)`.

See [DESIGN.md](DESIGN.md) for the full architecture and on-disk layout.

## Quick Start

```baf
import (
	"fmt"
	"tampdb"
)

fn main() error {
	db := try tampdb.open("./data", tampdb.default_options())
	defer db.close()

	try db.set([]u8("user:1"), []u8("alice"))
	try db.set([]u8("user:2"), []u8("bob"))

	val := try db.get([]u8("user:1"))
	fmt.println(str(val))

	// Idiomatic Baf `try for` scan over [start, end)
	try for k, v := range db.items([]u8("user:"), []u8("user;")) {
		fmt.printf("%s = %s\n", str(k), str(v))
	}

	// Optimistic MVCC transaction with conflict detection
	try db.update((tx *tampdb.Tx) error => {
		cur := try tx.get([]u8("user:1"))
		return tx.set([]u8("user:1"), append(cur, ...[]u8("!")))
	})

	return nil
}
```

## Background Workers (Structured Concurrency)

By default, flushes and compactions run synchronously inline when thresholds are reached. For server workloads using `std/task`, attach background flush and compaction workers to a `task.Scope`:

```baf
try task.scope((s task.Scope) error => {
	db.start_background(s)
	defer db.close()
	// serve concurrent readers & writers...
	return nil
})
```

## Bidirectional Iteration & Buffer-Reusing Reads

```baf
// Reusable buffer read (avoids value allocation)
buf := make([]u8, 0, 256)
buf = try db.get_into([]u8("user:1"), buf)

// Existence check (never copies values or reads blob files)
exists := try db.has([]u8("user:1"))

// Reverse iteration & seeking
it := try db.scan(nil, nil)
defer it.close()
for ok := it.last(); ok; ok = it.prev() {
	fmt.println(str(it.key()))
}
```

## Testing & Benchmarks

```sh
baf test
baf test -O
BAF_GC_VERIFY=1 baf test
baf bench
```

### Pebble vs tampdb Benchmark

Compare `tampdb` against CockroachDB Pebble (`v1.1.5`) across 10 common workloads (sequential/batch/concurrent-sync writes, random point hits/misses, 100-key range scans, reverse scans, 80/20 mixed R/W, and 16 KiB values) with identical keys, PRNG seeds, 64 MiB cache, 64 MiB memtable, 4 KiB blocks, 10-bit filters, and zstd on L2+:

```sh
./benchmarks/run.sh                    # uses $TMPDIR (often tmpfs on Linux)
TMPDIR=./tmp_disk ./benchmarks/run.sh  # run on real disk filesystem
RUNS=5 ./benchmarks/run.sh point_get_hit range_scan_100
```
