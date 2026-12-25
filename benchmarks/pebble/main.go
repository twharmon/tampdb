package main

import (
	"fmt"
	"os"
	"sync"
	"time"

	"github.com/cockroachdb/pebble"
	"github.com/cockroachdb/pebble/bloom"
)

// Identical xorshift64* PRNG shared between Pebble and tampdb harnesses.
type rng struct {
	state uint64
}

func newRng(seed uint64) *rng {
	return &rng{state: seed}
}

func (r *rng) next() uint64 {
	x := r.state
	x ^= x >> 12
	x ^= x << 25
	x ^= x >> 27
	r.state = x
	return x * 0x2545f4914f6cdd1d
}

func (r *rng) intN(n int) int {
	return int(r.next() % uint64(n))
}

func makeKey(buf []byte, i int) []byte {
	return fmt.Appendf(buf[:0], "k%015d", i)
}

func makeVal(size int, seed byte) []byte {
	b := make([]byte, size)
	for i := range b {
		b[i] = byte('a' + (i+int(seed))%26)
	}
	return b
}

func openPebble(dir string) (*pebble.DB, *pebble.Cache) {
	cache := pebble.NewCache(64 << 20)
	levels := make([]pebble.LevelOptions, 7)
	for i := range levels {
		comp := pebble.ZstdCompression
		if i <= 1 {
			comp = pebble.NoCompression
		}
		levels[i] = pebble.LevelOptions{
			BlockSize:    4096,
			FilterPolicy: bloom.FilterPolicy(10),
			Compression:  comp,
		}
	}
	opts := &pebble.Options{
		Cache:        cache,
		MemTableSize: 64 << 20,
		Levels:       levels,
	}
	db, err := pebble.Open(dir, opts)
	if err != nil {
		panic(err)
	}
	return db, cache
}

func preload(db *pebble.DB, count int, valSize int) {
	val := makeVal(valSize, 1)
	var kbuf [32]byte
	for start := 0; start < count; start += 1000 {
		b := db.NewBatch()
		end := start + 1000
		if end > count {
			end = count
		}
		for i := start; i < end; i++ {
			if err := b.Set(makeKey(kbuf[:], i), val, nil); err != nil {
				panic(err)
			}
		}
		if err := b.Commit(pebble.NoSync); err != nil {
			panic(err)
		}
		_ = b.Close()
	}
	if err := db.Flush(); err != nil {
		panic(err)
	}
}

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintf(os.Stderr, "usage: %s <workload> <dir>\n", os.Args[0])
		os.Exit(2)
	}
	workload := os.Args[1]
	dir := os.Args[2]

	db, cache := openPebble(dir)
	defer func() {
		_ = db.Close()
		cache.Unref()
	}()

	var kbuf [32]byte
	var ops int
	var elapsed time.Duration

	switch workload {
	case "seq_write":
		ops = 100000
		val := makeVal(100, 1)
		t0 := time.Now()
		for i := 0; i < ops; i++ {
			if err := db.Set(makeKey(kbuf[:], i), val, pebble.NoSync); err != nil {
				panic(err)
			}
		}
		elapsed = time.Since(t0)

	case "batch_write":
		ops = 100000
		val := makeVal(100, 1)
		t0 := time.Now()
		for start := 0; start < ops; start += 100 {
			b := db.NewBatch()
			for i := start; i < start+100; i++ {
				if err := b.Set(makeKey(kbuf[:], i), val, nil); err != nil {
					panic(err)
				}
			}
			if err := b.Commit(pebble.NoSync); err != nil {
				panic(err)
			}
			_ = b.Close()
		}
		elapsed = time.Since(t0)

	case "conc_write_sync":
		workers := 4
		perWorker := 400
		ops = workers * perWorker
		val := makeVal(100, 2)
		var wg sync.WaitGroup
		t0 := time.Now()
		for w := 0; w < workers; w++ {
			wg.Add(1)
			go func(wid int) {
				defer wg.Done()
				var lk [32]byte
				for i := 0; i < perWorker; i++ {
					k := fmt.Appendf(lk[:0], "w%02d-k%011d", wid, i)
					if err := db.Set(k, val, pebble.Sync); err != nil {
						panic(err)
					}
				}
			}(w)
		}
		wg.Wait()
		elapsed = time.Since(t0)

	case "point_get_hit":
		const n = 100000
		preload(db, n, 100)
		ops = 100000
		r := newRng(0x5eedcafe12345678)
		var sink int
		t0 := time.Now()
		for i := 0; i < ops; i++ {
			v, closer, err := db.Get(makeKey(kbuf[:], r.intN(n)))
			if err != nil {
				panic(err)
			}
			sink += len(v)
			_ = closer.Close()
		}
		elapsed = time.Since(t0)
		_ = sink

	case "point_get_into":
		const n = 100000
		preload(db, n, 100)
		ops = 100000
		r := newRng(0x5eedcafe12345678)
		var sink int
		t0 := time.Now()
		for i := 0; i < ops; i++ {
			v, closer, err := db.Get(makeKey(kbuf[:], r.intN(n)))
			if err != nil {
				panic(err)
			}
			sink += len(v)
			_ = closer.Close()
		}
		elapsed = time.Since(t0)
		_ = sink

	case "point_get_miss":
		// Preload even keys 0, 2, 4, ... and query odd keys 1, 3, 5, ...
		// so every lookup falls inside the SST key range and tests the Bloom/Ribbon filter.
		const n = 100000
		val := makeVal(100, 1)
		for start := 0; start < n; start += 1000 {
			b := db.NewBatch()
			for i := start; i < start+1000; i++ {
				if err := b.Set(makeKey(kbuf[:], i*2), val, nil); err != nil {
					panic(err)
				}
			}
			if err := b.Commit(pebble.NoSync); err != nil {
				panic(err)
			}
			_ = b.Close()
		}
		if err := db.Flush(); err != nil {
			panic(err)
		}
		ops = 100000
		r := newRng(0x5eedcafe12345678)
		t0 := time.Now()
		for i := 0; i < ops; i++ {
			_, closer, err := db.Get(makeKey(kbuf[:], r.intN(n)*2+1))
			if err != pebble.ErrNotFound {
				panic(fmt.Sprintf("expected not found, got %v", err))
			}
			if closer != nil {
				_ = closer.Close()
			}
		}
		elapsed = time.Since(t0)

	case "range_scan_100":
		const n = 100000
		preload(db, n, 100)
		ops = 2000
		r := newRng(0x5eedcafe12345678)
		var sink int
		t0 := time.Now()
		for i := 0; i < ops; i++ {
			start := r.intN(n - 100)
			it, err := db.NewIter(nil)
			if err != nil {
				panic(err)
			}
			cnt := 0
			for it.SeekGE(makeKey(kbuf[:], start)); it.Valid() && cnt < 100; it.Next() {
				sink += len(it.Key()) + len(it.Value())
				cnt++
			}
			if err := it.Close(); err != nil {
				panic(err)
			}
		}
		elapsed = time.Since(t0)
		_ = sink

	case "full_scan_rev":
		const n = 100000
		preload(db, n, 100)
		ops = n
		var sink int
		t0 := time.Now()
		it, err := db.NewIter(nil)
		if err != nil {
			panic(err)
		}
		cnt := 0
		for it.Last(); it.Valid(); it.Prev() {
			sink += len(it.Key()) + len(it.Value())
			cnt++
		}
		if err := it.Close(); err != nil {
			panic(err)
		}
		elapsed = time.Since(t0)
		if cnt != n {
			panic(fmt.Sprintf("expected %d keys, got %d", n, cnt))
		}
		_ = sink

	case "mixed_rw_80_20":
		const n = 50000
		preload(db, n, 100)
		ops = 50000
		val := makeVal(100, 7)
		r := newRng(0x5eedcafe12345678)
		var sink int
		t0 := time.Now()
		for i := 0; i < ops; i++ {
			k := makeKey(kbuf[:], r.intN(n))
			if r.intN(5) == 0 {
				if err := db.Set(k, val, pebble.NoSync); err != nil {
					panic(err)
				}
			} else {
				v, closer, err := db.Get(k)
				if err != nil {
					panic(err)
				}
				sink += len(v)
				_ = closer.Close()
			}
		}
		elapsed = time.Since(t0)
		_ = sink

	case "large_val_16k":
		const n = 2000
		ops = n*2 + n/2 // 2000 writes + 1000 overwrites + 2000 reads
		v1 := makeVal(16384, 3)
		v2 := makeVal(16384, 9)
		r := newRng(0x5eedcafe12345678)
		var sink int
		t0 := time.Now()
		for i := 0; i < n; i++ {
			if err := db.Set(makeKey(kbuf[:], i), v1, pebble.NoSync); err != nil {
				panic(err)
			}
		}
		if err := db.Flush(); err != nil {
			panic(err)
		}
		for i := 0; i < n/2; i++ {
			if err := db.Set(makeKey(kbuf[:], i), v2, pebble.NoSync); err != nil {
				panic(err)
			}
		}
		if err := db.Compact([]byte("k000000000000000"), []byte("k999999999999999"), true); err != nil {
			panic(err)
		}
		for i := 0; i < n; i++ {
			v, closer, err := db.Get(makeKey(kbuf[:], r.intN(n)))
			if err != nil {
				panic(err)
			}
			sink += len(v)
			_ = closer.Close()
		}
		elapsed = time.Since(t0)
		_ = sink

	default:
		fmt.Fprintf(os.Stderr, "unknown workload: %s\n", workload)
		os.Exit(2)
	}

	fmt.Printf("RESULT %s %d %d\n", workload, ops, elapsed.Nanoseconds())
}
