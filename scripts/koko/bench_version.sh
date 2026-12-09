#!/usr/bin/env bash
set -Eeuo pipefail

id="${1:-}"
mode="${2:-}"
if [[ ! "$id" =~ ^[A-Za-z0-9_.-]+$ || "$id" == . || "$id" == .. ]] ||
   ! { [[ "$mode" == --git && $# == 3 ]] || [[ "$mode" == --worktree && $# == 2 ]]; }; then
  printf 'Usage: %s ID (--git REV | --worktree)\n' "${0##*/}" >&2
  exit 2
fi
project="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
remote="${HORUS_REMOTE:-koko}"
if [[ ! "$remote" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  printf 'Invalid HORUS_REMOTE: %s\n' "$remote" >&2
  exit 2
fi
source_dir="$(mktemp -d)"
stage=''
cleanup() {
  rm -rf -- "$source_dir"
  if [[ -n "$stage" ]]; then
    ssh -T "$remote" rm -rf -- "$stage" || true
  fi
}
trap cleanup EXIT
if [[ "$mode" == --git ]]; then
  rev="$(git -C "$project" rev-parse --verify --end-of-options "$3^{commit}")"
  sha="$(printf '' | sha256sum)"
else
  rev="$(git -C "$project" rev-parse --verify HEAD)"
  sha="$(git -C "$project" diff --no-ext-diff --binary "$rev" -- | sha256sum)"
fi
printf '{"id":"%s","git_rev":"%s","diff_sha256":"%s"}\n' "$id" "$rev" "${sha%% *}" >"$source_dir/VERSION_SOURCE.json"

candidate="$(ssh -T "$remote" bash -s -- "$id" <<'REMOTE'
set -eu
if [[ ! "$HOME" =~ ^/home/[A-Za-z0-9_.-]+$ ]]; then
  printf 'Version exports require HOME under /home/<user>.\n' >&2
  exit 1
fi
mkdir -p -- "$HOME/horus-bench-v"
mktemp -d -- "$HOME/horus-bench-v/.$1.XXXXXXXX"
REMOTE
)"
if [[ ! "$candidate" =~ ^/home/[A-Za-z0-9_.-]+/horus-bench-v/\.[A-Za-z0-9_.-]+\.[A-Za-z0-9]{8}$ ]]; then
  printf 'Invalid remote staging path: %s\n' "$candidate" >&2
  exit 1
fi
stage="$candidate"
if [[ "$mode" == --git ]]; then
  git -C "$project" archive "$rev" | ssh -T "$remote" tar -xf - -C "$stage"
else
  rsync --archive --compress \
    --exclude='/.git' --exclude='/models' --exclude='/data' --exclude='/runs' \
    --exclude='/.venv' --exclude='/.venv-host' --exclude='/.pytest_cache' --exclude='__pycache__' \
    --exclude='/sim/run' --exclude='/sim/logs' --exclude='/sim/generated' \
    --exclude='/VERSION_SOURCE.json' --exclude='/BENCH_SOURCE.json' --exclude='/bench_source.diff' \
    "$project/" "$remote:$stage/"
fi
rsync --archive --compress "$source_dir/VERSION_SOURCE.json" "$remote:$stage/"
ssh -T "$remote" bash -s -- "$stage" "$id" <<'REMOTE'
set -eu
stage="$1"
tree="$HOME/horus-bench-v/$2"
mkdir -p -- "$stage/sim/logs" "$stage/sim/run" "$stage/models" "$stage/data"
if [[ -e "$tree" || -L "$tree" ]]; then
  if [[ -L "$tree" || ! -d "$tree" || ! -f "$tree/VERSION_SOURCE.json" ]]; then
    printf 'Refusing to replace unmanaged version tree %s.\n' "$tree" >&2
    exit 1
  fi
  backup="$(mktemp -d -- "$HOME/horus-bench-v/.$2.old.XXXXXXXX")"
  mv -T -- "$tree" "$backup/tree"
  if ! mv -T -- "$stage" "$tree"; then
    mv -T -- "$backup/tree" "$tree"
    rmdir -- "$backup"
    exit 1
  fi
  rm -rf -- "$backup"
else
  mv -T -- "$stage" "$tree"
fi
REMOTE
stage=''
printf 'Synced version %s (%s) to %s:~/horus-bench-v/%s.\n' "$id" "$rev" "$remote" "$id"
