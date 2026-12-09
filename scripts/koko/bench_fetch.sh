#!/usr/bin/env bash
set -Eeuo pipefail

campaign="${1:-}"
if (( $# != 1 )) || [[ ! "$campaign" =~ ^[A-Za-z0-9_-][A-Za-z0-9_.-]*$ ]]; then
  printf 'Usage: %s <campaign> (one directory name)\n' "${0##*/}" >&2
  exit 2
fi
remote="${HORUS_REMOTE:-koko}"
if [[ ! "$remote" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  printf 'Invalid HORUS_REMOTE: %s\n' "$remote" >&2
  exit 2
fi
out="$HOME/horus-bench-results/$campaign"
mkdir -p -- "$out"
rsync --archive --compress "$remote:horus-bench/sim/logs/horus-bench/$campaign/" "$out/"
printf 'Fetched %s to %s.\n' "$campaign" "$out"
