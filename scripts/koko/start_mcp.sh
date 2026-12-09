#!/usr/bin/env bash
set -Eeuo pipefail

container="${1:-}"
if (( $# > 5 )) || [[ ! "${container}" =~ ^[A-Za-z0-9_.-]+$ ]]; then
  printf 'Usage: %s CONTAINER_NAME [CONFIG [LOG_LEVEL [RUN_DIR [HORUS_TREE]]]] (MCP token, then optionally the planner, pilot, spotter and safety officer tokens, one per stdin line).\n' "${0##*/}" >&2
  exit 2
fi
tree="${5:-}"
if [[ -n "$tree" ]]; then
  if [[ ! "$tree" =~ ^/home/[A-Za-z0-9_.-]+/horus-bench-v/[A-Za-z0-9_.-]+$ ||
        "$tree/" == *"/../"* || "$tree/" == *"/./"* || ! -d "$tree" ]]; then
    printf 'HORUS_TREE must be an existing /home/<user>/horus-bench-v/<version> directory.\n' >&2
    exit 2
  fi
fi
run_env_args=()
if [[ -n "${4:-}" ]]; then
  if [[ ! "$4" =~ ^/horus/sim/logs/horus-bench/[A-Za-z0-9_./-]+$ || "$4/" == *"/../"* ]]; then
    printf 'HORUS run directory must be under /horus/sim/logs/horus-bench.\n' >&2
    exit 2
  fi
  export HORUS_RUN_DIR="$4"
  run_env_args=(--env HORUS_RUN_DIR)
fi
if ! IFS= read -r HORUS_MCP_TOKEN || [[ -z "${HORUS_MCP_TOKEN}" ]]; then
  printf 'A non-empty MCP bearer token must be provided on stdin.\n' >&2
  exit 2
fi
export HORUS_MCP_TOKEN
# Optional stdin lines 2-5: the crew roles' tokens, in this order (horus/mcp_server/roles.py):
# planner, pilot, spotter, safety officer. Missing or empty: the drone board has no such role.
# The pilot token makes the pilot the only AI flight writer; without it the main token flies.
role_vars=(HORUS_MCP_PLANNER_TOKEN HORUS_MCP_PILOT_TOKEN HORUS_MCP_SPOTTER_TOKEN HORUS_MCP_SAFETY_OFFICER_TOKEN)
role_env_args=()
for role_var in "${role_vars[@]}"; do
  role_token=""
  IFS= read -r role_token || true
  if [[ -n "${role_token}" ]]; then
    export "${role_var}=${role_token}"
    role_env_args+=(--env "${role_var}")
  fi
done
# Optional second argument: container path of the HORUS config. Without it (or with ""), the
# container's own HORUS_CONFIG applies: the world profile `sim/run.sh start` set (horus_gta.yaml
# for --gta, the procedural profile for --procedural), else horus-mcp's config/horus.yaml.
config_env_args=()
if [[ -n "${2:-}" ]]; then
  if [[ ! "$2" =~ ^/horus/[A-Za-z0-9_./-]+\.yaml$ ]]; then
    printf 'HORUS config must be a YAML path under /horus.\n' >&2
    exit 2
  fi
  export HORUS_CONFIG="$2"
  config_env_args=(--env HORUS_CONFIG)
fi
# Optional third argument: Python log level for horus-mcp (default INFO; DEBUG logs every skill decision).
export HORUS_LOG_LEVEL="${3:-INFO}"
if [[ -n "$tree" ]]; then
  # An existing container's bind mounts cannot change. Use the same image and simulator
  # connection settings, but mount the pinned source into a dedicated board container.
  # The snapshot is read-only; shared trial artifacts stay on the harness bind.
  args_file="$(mktemp)"
  trap 'rm -f -- "$args_file"' EXIT
  docker inspect --type container "$container" |
    python3 -c '
import json
import os
import sys

container, = json.load(sys.stdin)
tree, config = sys.argv[1:]
host = container["HostConfig"]
args = ["--volume", f"{tree}:/horus:ro"]
mounts = container["Mounts"]
harness = next(m["Source"] for m in mounts if m["Destination"] == "/horus")
for mount in mounts:
    destination = mount["Destination"]
    if destination != "/horus" and mount["Type"] == "bind":
        mode = "rw" if mount["RW"] else "ro"
        source = mount["Source"]
        args += ["--volume", f"{source}:{destination}:{mode}"]
for relative, mode in (("sim/logs", "rw"), ("sim/run", "rw"), ("models", "ro"), ("data", "ro")):
    source = os.path.join(harness, relative)
    if os.path.isdir(source):
        args += ["--volume", f"{source}:/horus/{relative}:{mode}"]
if config and not config.startswith("/horus/sim/logs/"):
    source = os.path.join(harness, config.removeprefix("/horus/"))
    if os.path.isfile(source):
        args += ["--volume", f"{source}:{config}:ro"]
for device in host.get("Devices") or []:
    args += ["--device", ":".join(device[k] for k in ("PathOnHost", "PathInContainer", "CgroupPermissions"))]
for group in host.get("GroupAdd") or []:
    args += ["--group-add", str(group)]
if host.get("DeviceRequests"):
    args += ["--gpus", "all"]  # sim/run.sh only requests all NVIDIA devices.
for setting in container["Config"]["Env"]:
    key = setting.split("=", 1)[0]
    if key.startswith("HORUS_MCP_") or key in {"HORUS_RUN_DIR", "HORUS_LOG_LEVEL", "PYTHONPATH"}:
        continue  # Process-specific settings are supplied by the launcher below.
    args += ["--env", setting]
sys.stdout.buffer.write(b"\0".join(os.fsencode(v) for v in [container["Image"], *args]) + b"\0")
' "$tree" "${2:-}" >"$args_file"
  mapfile -d '' -t board_args <"$args_file"
  rm -f -- "$args_file"
  trap - EXIT
  image="${board_args[0]}"
  exec docker run --detach --rm --name "horus-board-${tree##*/}" \
    --network host --pid "container:${container}" --workdir /horus "${board_args[@]:1}" \
    --env PYTHONPATH=/horus --env PYTHONDONTWRITEBYTECODE=1 --env HORUS_MCP_TOKEN \
    "${role_env_args[@]}" "${config_env_args[@]}" --env HORUS_LOG_LEVEL "${run_env_args[@]}" \
    --entrypoint bash "$image" -lc \
    'exec /opt/horus-venv/bin/horus-mcp >>/horus/sim/logs/horus-mcp.log 2>&1'
fi
exec docker exec --detach --workdir /horus --env HORUS_MCP_TOKEN "${role_env_args[@]}" "${config_env_args[@]}" \
  --env HORUS_LOG_LEVEL "${run_env_args[@]}" \
  "${container}" bash -lc \
  'exec /opt/horus-venv/bin/horus-mcp >>/horus/sim/logs/horus-mcp.log 2>&1'
