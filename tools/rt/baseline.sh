#!/usr/bin/env bash
# Latency baseline with cyclictest, idle and under load, on one CPU.
# Writes raw histograms plus a summary.json into an output folder.
#
# Usage: sudo tools/rt/baseline.sh [--cpu N] [--duration 10m] [--interval 1000] [--out DIR] [--no-load]
#   --cpu       core to measure (default: last CPU, the one you isolated)
#   --duration  per phase, cyclictest syntax (default 10m; use 30m+ for the M7 report)
#   --interval  wake-up period in us (default 1000 = a 1 kHz frame)
#   --no-load   skip the stress-ng phase
set -euo pipefail

CPU=$(( $(nproc --all) - 1 ))
DURATION=10m
INTERVAL=1000
OUT="rt_baseline_$(hostname)_$(date +%Y%m%d_%H%M%S)"
LOAD=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cpu) CPU="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    --interval) INTERVAL="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --no-load) LOAD=0; shift ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[[ $EUID -eq 0 ]] || { echo "run with sudo (cyclictest needs SCHED_FIFO and mlock)" >&2; exit 1; }
command -v cyclictest >/dev/null || { echo "install cyclictest: dnf install realtime-tests (Rocky/RHEL) or apt install rt-tests (Debian/Ubuntu)" >&2; exit 1; }
if [[ $LOAD -eq 1 ]] && ! command -v stress-ng >/dev/null; then
  echo "stress-ng missing (dnf/apt install stress-ng); running idle phase only" >&2; LOAD=0
fi

mkdir -p "$OUT"
HERE="$(cd "$(dirname "$0")" && pwd)"
"$HERE/check_rt.sh" "$CPU" > "$OUT/check_rt.txt" 2>&1 || true
{ uname -a; echo; cat /proc/cmdline; } > "$OUT/system.txt"

run_phase() {
  local name="$1"
  echo "==> $name: cyclictest on CPU $CPU for $DURATION at ${INTERVAL} us"
  cyclictest --mlockall --priority=95 --policy=fifo --interval="$INTERVAL" \
    --affinity="$CPU" --threads=1 --duration="$DURATION" \
    --histogram=1000 --histfile="$OUT/hist_$name.txt" --quiet > "$OUT/cyclictest_$name.txt"
}

run_phase idle
if [[ $LOAD -eq 1 ]]; then
  # Load every other core: CPU, memory, I/O, and scheduler churn.
  OTHERS=$(seq 0 $(( $(nproc --all) - 1 )) | grep -vx "$CPU" | paste -sd, -)
  NOTHER=$(echo "$OTHERS" | tr ',' '\n' | wc -l)
  echo "==> starting stress-ng on CPUs $OTHERS"
  taskset -c "$OTHERS" stress-ng --cpu "$NOTHER" --vm 2 --vm-bytes 25% --io 2 --hdd 1 \
      --switch 2 --timeout 0 --quiet &
  STRESS=$!
  trap 'kill $STRESS 2>/dev/null || true' EXIT
  sleep 5
  run_phase load
  kill "$STRESS" 2>/dev/null || true; wait "$STRESS" 2>/dev/null || true
  trap - EXIT
fi

python3 - "$OUT" "$INTERVAL" <<'PY'
import json, re, sys, pathlib
out, interval = pathlib.Path(sys.argv[1]), int(sys.argv[2])
summary = {"interval_us": interval, "phases": {}}
for hist in sorted(out.glob("hist_*.txt")):
    name = hist.stem[5:]
    counts, maxv, overflows = {}, None, 0
    for line in hist.read_text().splitlines():
        if re.match(r"^\d+\s+\d+", line):
            us, n = map(int, line.split()[:2])
            if n: counts[us] = n
        elif line.startswith("# Max Latencies"):
            maxv = int(line.split()[-1])
        elif line.startswith("# Histogram Overflows"):
            overflows = int(line.split()[-1])
    total = sum(counts.values()) + overflows
    def pct(p):
        k, acc = p * total, 0
        for us in sorted(counts):
            acc += counts[us]
            if acc >= k: return us
        return maxv
    avg = sum(us * n for us, n in counts.items()) / max(1, sum(counts.values()))
    summary["phases"][name] = {
        "samples": total, "avg_us": round(avg, 1), "p99_us": pct(0.99),
        "p99_99_us": pct(0.9999), "max_us": maxv, "over_1000us": overflows,
        "max_pct_of_frame": round(100 * (maxv or 0) / interval, 1)}
(out / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
print(json.dumps(summary, indent=2))
PY
echo "==> results in $OUT/ (attach summary.json and hist_*.txt to the M7 report)"
