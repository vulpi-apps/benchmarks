#!/usr/bin/env bash
# Build and run the Vulpi IPC dispatch benchmark, writing results JSON.
#
# Follows this repo's existing convention: the vulpi core repo is the
# sibling checkout ../vulpi (see README.md Quick start). Override with
# VULPI_DIR=/path/to/vulpi. No new dependency mechanism is introduced:
# V's standard -path lookup is pointed at the sibling's parent dir so
# `import vulpi.ipc` / `import vulpi.runtime` resolve to that checkout.
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
vulpi_dir="${VULPI_DIR:-$repo_dir/../vulpi}"
iterations="${ITERATIONS:-50000}"
warmup="${WARMUP:-5000}"
output="${OUTPUT:-$repo_dir/results/vulpi-ipc.json}"
binary="${IPC_BENCH_BINARY:-/tmp/vulpi-ipc-bench}"

if [[ ! -f "$vulpi_dir/ipc/ipc.v" || ! -f "$vulpi_dir/runtime/runtime.v" ]]; then
  echo "run-ipc-bench: vulpi checkout not found at $vulpi_dir (set VULPI_DIR)" >&2
  exit 1
fi
vulpi_parent="$(cd "$vulpi_dir/.." && pwd)"
vulpi_dir="$(cd "$vulpi_dir" && pwd)"

v_cmd=(
  env VJOBS=1 v -no-parallel -path "$vulpi_parent|@vlib|@vmodules"
  -o "$binary" "$repo_dir/ipc-bench/"
)

if [[ "${CI:-}" != "true" && "${NO_SYSTEMD_RUN:-0}" != "1" ]] \
  && command -v systemd-run >/dev/null 2>&1 \
  && systemd-run --user --scope --quiet true >/dev/null 2>&1; then
  # Workstation V rule: one V invocation at a time, 2 GiB cap, VJOBS=1.
  while pgrep -x v >/dev/null 2>&1; do
    echo "run-ipc-bench: waiting for another V process to finish..." >&2
    sleep 2
  done
  systemd-run --user --scope -p MemoryMax=2G -p MemorySwapMax=0 "${v_cmd[@]}"
else
  "${v_cmd[@]}"
fi

mkdir -p "$(dirname "$output")"
"$binary" --iterations "$iterations" --warmup "$warmup" --output "$output"
echo "run-ipc-bench: wrote $output"
