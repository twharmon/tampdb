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

def run_one(bin_path, workload, tag):
    d = os.path.join(tmp_root, f"{workload}_{tag}")
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d, exist_ok=True)
    out = subprocess.check_output([bin_path, workload, d], text=True).strip()
    shutil.rmtree(d, ignore_errors=True)
    for line in out.splitlines():
        if line.startswith("RESULT "):
            parts = line.split()
            return int(parts[2]), int(parts[3])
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
        return f"{per/1e6:6.2f} ms"
    if per >= 1e3:
        return f"{per/1e3:6.2f} us"
    return f"{per:6.0f} ns"

header = f"{'Workload':<18} | {'Pebble (ops/s)':>14} {'(lat/op)':>10} | {'tampdb (ops/s)':>14} {'(lat/op)':>10} | {'Ratio (tamp/peb)':>16}"
print(header)
print("-" * len(header))

for wl in workloads:
    peb_ns = []
    tamp_ns = []
    ops = 0
    for r in range(runs):
        # Alternate run order each trial to avoid warm-cache bias.
        if r % 2 == 0:
            ops, pns = run_one(pebble_bin, wl, f"peb_{r}")
            _, tns = run_one(tamp_bin, wl, f"tamp_{r}")
        else:
            ops, tns = run_one(tamp_bin, wl, f"tamp_{r}")
            _, pns = run_one(pebble_bin, wl, f"peb_{r}")
        peb_ns.append(pns)
        tamp_ns.append(tns)

    p_med = statistics.median(peb_ns)
    t_med = statistics.median(tamp_ns)
    ratio = p_med / t_med  # >1.0 means tampdb is faster
    print(
        f"{wl:<18} | {fmt_ops(ops, p_med):>14} {fmt_lat(ops, p_med):>10} | "
        f"{fmt_ops(ops, t_med):>14} {fmt_lat(ops, t_med):>10} | {ratio:>15.2f}x"
    )
PY
