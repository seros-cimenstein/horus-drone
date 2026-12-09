#!/bin/bash
# One-time setup on Koko: sudo bash ~/horus-bench/scripts/koko/netem/install.sh
set -euo pipefail
PATH=/usr/sbin:/usr/bin:/sbin:/bin

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
user="${SUDO_USER:-}"
if [[ $EUID != 0 || ! $user =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ || $user == root ]]; then
    printf 'Run from your own account using sudo: sudo bash %s/install.sh\n' "$here" >&2
    exit 1
fi
id "$user" >/dev/null

command=/usr/local/sbin/horus-netem
rule="$(mktemp)"
trap 'rm -f -- "$rule"' EXIT
printf '%s ALL=(root) NOPASSWD: %s port-up *, %s port-cut *, %s port-restore *, %s port-down, %s port-show\n' \
    "$user" "$command" "$command" "$command" "$command" "$command" >"$rule"
visudo -cqf "$rule"
install -o root -g root -m 0755 "$here/../../netem.sh" "$command"
install -o root -g root -m 0440 "$rule" /etc/sudoers.d/horus-netem
printf 'Installed %s; %s may run its loopback port mode with sudo -n.\n' "$command" "$user"
