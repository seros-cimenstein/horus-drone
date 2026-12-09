#!/usr/bin/env bash
set -Eeuo pipefail

if (( $# )); then
  printf 'Usage: %s\n' "${0##*/}" >&2
  exit 2
fi
project="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
remote="${HORUS_REMOTE:-koko}"
if [[ ! "$remote" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  printf 'Invalid HORUS_REMOTE: %s\n' "$remote" >&2
  exit 2
fi

source_dir="$(mktemp -d)"
trap 'rm -rf -- "$source_dir"' EXIT
head="$(git -C "$project" rev-parse HEAD)"
git -C "$project" diff --no-ext-diff --binary "$head" -- >"$source_dir/bench_source.diff"
read -r sha _ < <(sha256sum "$source_dir/bench_source.diff")
printf '{"git_head":"%s","git_diff_sha256":"%s"}\n' "$head" "$sha" >"$source_dir/BENCH_SOURCE.json"

ssh -T "$remote" bash -s <<'REMOTE'
set -eu
bench="$HOME/horus-bench"
mkdir -p -- "$bench"
# A copy, not a symlink: the simulator container mounts only the checkout, so a link to
# ~/horus-loop/models would dangle inside it (the ReID/YOLO ONNX files are ~14 MB).
if [[ -L "$bench/models" ]]; then
  rm -- "$bench/models"
fi
rsync --archive --delete -- "$HOME/horus-loop/models/" "$bench/models/"
REMOTE

rsync --archive --compress \
  --exclude='/.git' --exclude='/models' --exclude='/data' --exclude='/runs' \
  --exclude='/.venv' --exclude='/.venv-host' --exclude='.pytest_cache' --exclude='__pycache__' \
  --exclude='/sim/run' --exclude='/sim/logs' --exclude='/sim/generated' \
  --exclude='/BENCH_SOURCE.json' --exclude='/bench_source.diff' \
  "$project/" "$remote:horus-bench/"
rsync --archive --compress "$source_dir/" "$remote:horus-bench/"
printf 'Synced the bench checkout to %s:~/horus-bench (HEAD %s).\n' "$remote" "$head"
