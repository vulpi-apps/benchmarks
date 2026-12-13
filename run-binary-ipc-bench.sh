#!/usr/bin/env bash
# Build and run the Vulpi Binary IPC vs JSON+base64 and 1 GiB streaming benchmark.
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
vulpi_dir="${VULPI_DIR:-$repo_dir/../vulpi}"
output="${OUTPUT:-/tmp/vulpi-binary-ipc.json}"
binary="${BINARY_IPC_BENCH_BIN:-/tmp/vulpi-binary-ipc-bench}"

if [[ ! -f "$vulpi_dir/ipc/binary.v" || ! -f "$vulpi_dir/webview/protocol.v" ]]; then
  echo "run-binary-ipc-bench: vulpi checkout not found at $vulpi_dir (set VULPI_DIR)" >&2
  exit 1
fi
vulpi_parent="$(cd "$vulpi_dir/.." && pwd)"

v_cmd=(
  env VJOBS=1 v -no-parallel -cc gcc -prod -cflags -fno-lto
  -path "$vulpi_parent|@vlib|@vmodules"
  -o "$binary" "$repo_dir/binary-ipc-bench/"
)

if [[ "${CI:-}" != "true" && "${NO_SYSTEMD_RUN:-0}" != "1" ]] \
  && command -v systemd-run >/dev/null 2>&1 \
  && systemd-run --user --scope --quiet true >/dev/null 2>&1; then
  while pgrep -x v >/dev/null 2>&1; do
    echo "run-binary-ipc-bench: waiting for another V process to finish..." >&2
    sleep 2
  done
  systemd-run --user --scope -p MemoryMax=2G -p MemorySwapMax=0 -p CPUQuota=150% "${v_cmd[@]}"
else
  "${v_cmd[@]}"
fi

mkdir -p "$(dirname "$output")"
"$binary" --output "$output"
echo "run-binary-ipc-bench: wrote $output"
