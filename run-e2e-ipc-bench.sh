#!/usr/bin/env bash
# Build and run the real WebKitGTK / OS-webview E2E IPC RTT benchmark.
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
vulpi_dir="${VULPI_DIR:-$repo_dir/../vulpi}"
batches="${BATCHES:-50}"
batch_size="${BATCH_SIZE:-100}"
warmup="${WARMUP:-100}"
output="${OUTPUT:-/tmp/vulpi-e2e-ipc.json}"
binary="${E2E_IPC_BENCH_BINARY:-/tmp/vulpi-e2e-ipc-bench}"

if [[ ! -f "$vulpi_dir/webview/webview.v" || ! -f "$vulpi_dir/runtime/webview_backend.v" ]]; then
  echo "run-e2e-ipc-bench: vulpi checkout not found at $vulpi_dir (set VULPI_DIR)" >&2
  exit 1
fi
vulpi_parent="$(cd "$vulpi_dir/.." && pwd)"

v_cmd=(
  env VJOBS=1 v -no-parallel -cc gcc -prod -cflags -fno-lto
  -path "$vulpi_parent|@vlib|@vmodules"
  -o "$binary" "$repo_dir/e2e-ipc-bench/"
)

if [[ "${CI:-}" != "true" && "${NO_SYSTEMD_RUN:-0}" != "1" ]] \
  && command -v systemd-run >/dev/null 2>&1 \
  && systemd-run --user --scope --quiet true >/dev/null 2>&1; then
  while pgrep -x v >/dev/null 2>&1; do
    echo "run-e2e-ipc-bench: waiting for another V process to finish..." >&2
    sleep 2
  done
  systemd-run --user --scope -p MemoryMax=2G -p MemorySwapMax=0 -p CPUQuota=150% "${v_cmd[@]}"
else
  "${v_cmd[@]}"
fi

mkdir -p "$(dirname "$output")"
"$binary" --batches "$batches" --batch-size "$batch_size" --warmup "$warmup" --output "$output"
echo "run-e2e-ipc-bench: wrote $output"
