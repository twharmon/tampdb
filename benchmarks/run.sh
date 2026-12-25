#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BENCH_DIR="$ROOT/benchmarks"
BIN_DIR="$BENCH_DIR/bin"
RUNS="${RUNS:-3}"

mkdir -p "$BIN_DIR"

echo "Building tampdb benchmark (baf build -O)..."
(cd "$ROOT" && baf build -O benchmarks/tamp -o "$BIN_DIR/tamp_bench")

echo "Building Pebble benchmark (go build)..."
(cd "$BENCH_DIR/pebble" && go build -o "$BIN_DIR/pebble_bench" .)

WORKLOADS=(
  seq_write
  batch_write
  conc_write_sync
  point_get_hit
  point_get_into
  point_get_miss
  range_scan_100
  full_scan_rev
  mixed_rw_80_20
  large_val_16k
)

if [ "$#" -gt 0 ]; then
  WORKLOADS=("$@")
fi

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/tamp_vs_pebble.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

echo ""
echo "Running Pebble (v1.1.5, $(go version | awk '{print $3}')) vs tampdb ($(baf version | awk '{print $1, $2}'))"
echo "Trials per workload: $RUNS (median reported) | Temp dir: $TMP_ROOT"
echo ""

python3 - "$BIN_DIR/pebble_bench" "$BIN_DIR/tamp_bench" "$TMP_ROOT" "$RUNS" "${WORKLOADS[@]}" <<'PY'
import os, shutil, statistics, subprocess, sys

pebble_bin, tamp_bin, tmp_root, runs_s = sys.argv[1:5]
runs = int(runs_s)
workloads = sys.argv[5:]

def dir_bytes(path):
    total = 0
    for root, _, files in os.walk(path):
        for fn in files:
            try:
                total += os.path.getsize(os.path.join(root, fn))
            except OSError:
                pass
    return total

def run_one(bin_path, workload, tag):
    d = os.path.join(tmp_root, f"{workload}_{tag}")
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d, exist_ok=True)
    proc = subprocess.Popen(
        [bin_path, workload, d],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    _, status, rusage = os.wait4(proc.pid, 0)
    out = proc.stdout.read().strip()
    err = proc.stderr.read().strip()
    proc.stdout.close()
    proc.stderr.close()
    if status != 0:
        raise RuntimeError(f"{bin_path} {workload} failed (status={status}): {err}")
    disk = dir_bytes(d)
    rss_kib = rusage.ru_maxrss  # KiB on Linux
    shutil.rmtree(d, ignore_errors=True)
    for line in out.splitlines():
        if line.startswith("RESULT "):
            parts = line.split()
            return int(parts[2]), int(parts[3]), rss_kib, disk
    raise RuntimeError(f"unexpected output from {bin_path}: {out}")

def fmt_ops(ops, ns):
    if ns <= 0:
        return "inf"
    ops_s = ops * 1e9 / ns
    if ops_s >= 1e6:
        return f"{ops_s/1e6:6.2f}M/s"
    if ops_s >= 1e3:
        return f"{ops_s/1e3:6.1f}k/s"
    return f"{ops_s:6.0f}/s"

def fmt_lat(ops, ns):
    per = ns / ops
    if per >= 1e6:
        return f"{per/1e6:5.2f}ms"
    if per >= 1e3:
        return f"{per/1e3:5.2f}us"
    return f"{per:5.0f}ns"

def fmt_mb(kib):
    return f"{kib/1024.0:5.1f}M"

def fmt_disk(b):
    if b >= 1024 * 1024:
        return f"{b/(1024.0*1024.0):5.1f}M"
    return f"{b/1024.0:5.0f}K"

header = (
    f"{'Workload':<16} | {'Pebble ops/s':>12} {'lat':>8} {'RSS':>6} {'Disk':>6} | "
    f"{'tampdb ops/s':>12} {'lat':>8} {'RSS':>6} {'Disk':>6} | {'Speed':>6}"
)
print(header)
print("-" * len(header))

for wl in workloads:
    peb_ns, tamp_ns = [], []
    peb_rss, tamp_rss = [], []
    peb_disk, tamp_disk = [], []
    ops = 0
    for r in range(runs):
        if r % 2 == 0:
            ops, pns, prss, pdisk = run_one(pebble_bin, wl, f"peb_{r}")
            _, tns, trss, tdisk = run_one(tamp_bin, wl, f"tamp_{r}")
        else:
            ops, tns, trss, tdisk = run_one(tamp_bin, wl, f"tamp_{r}")
            _, pns, prss, pdisk = run_one(pebble_bin, wl, f"peb_{r}")
        peb_ns.append(pns); tamp_ns.append(tns)
        peb_rss.append(prss); tamp_rss.append(trss)
        peb_disk.append(pdisk); tamp_disk.append(tdisk)

    p_med = statistics.median(peb_ns)
    t_med = statistics.median(tamp_ns)
    p_rss = statistics.median(peb_rss)
    t_rss = statistics.median(tamp_rss)
    p_dsk = statistics.median(peb_disk)
    t_dsk = statistics.median(tamp_disk)
    ratio = p_med / t_med
    print(
        f"{wl:<16} | {fmt_ops(ops, p_med):>12} {fmt_lat(ops, p_med):>8} {fmt_mb(p_rss):>6} {fmt_disk(p_dsk):>6} | "
        f"{fmt_ops(ops, t_med):>12} {fmt_lat(ops, t_med):>8} {fmt_mb(t_rss):>6} {fmt_disk(t_dsk):>6} | {ratio:>5.2f}x"
    )
PY
