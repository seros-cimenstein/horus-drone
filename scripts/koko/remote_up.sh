#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd -- "${SCRIPT_DIR}/../.." && pwd)"
source "${SCRIPT_DIR}/common.sh"
source "${PROJECT_DIR}/sim/scripts/procedural_world.sh"
horus_koko_init
horus_koko_require_remote

for required in ssh rsync docker python3 ip getent; do
  if ! command -v "${required}" >/dev/null 2>&1; then
    printf '%s is required for remote deployment.\n' "${required}" >&2
    exit 1
  fi
done
horus_koko_resolve_ips

remote_container="${HORUS_REMOTE_SIM_CONTAINER_NAME}"
if [[ ! "${remote_container}" =~ ^[A-Za-z0-9_.-]+$ ]]; then
  printf 'HORUS_REMOTE_SIM_CONTAINER_NAME contains unsupported characters.\n' >&2
  exit 2
fi
if [[ ! "${HORUS_REMOTE_SIM_IMAGE}" =~ ^[A-Za-z0-9/:._-]+$ ]]; then
  printf 'HORUS_REMOTE_SIM_IMAGE contains unsupported characters.\n' >&2
  exit 2
fi
if [[ ! "${HORUS_REMOTE_SIM_GPU}" =~ ^(auto|amd|mesa|off|on)$ ]]; then
  printf 'HORUS_REMOTE_SIM_GPU must be auto, amd, mesa, off, or on.\n' >&2
  exit 2
fi
# Default stays the indoor demo; a procedural world passes an absolute container SDF path
# (its bundle must already exist locally so the rsync below ships it to the remote).
remote_world="${1:-${HORUS_REMOTE_WORLD:-horus_indoor.sdf}}"
if [[ ! "${remote_world}" =~ ^[A-Za-z0-9/_.-]+$ ]]; then
  printf 'Remote world must be a simple world name or container SDF path (got %s).\n' "${remote_world}" >&2
  exit 2
fi
# The executor config and SITL parameter files follow the world (sim/scripts/world_profiles.py);
# worlds without a profile get the indoor one. Explicit overrides still win.
world_profile="$(horus_world_profile "${remote_world}")"
if [[ -z "${world_profile}" ]]; then
  world_profile="$(horus_world_profile horus_indoor)"
fi
read -r remote_config_default sitl_param_default <<< "${world_profile}"
remote_config="${HORUS_REMOTE_CONFIG:-${remote_config_default}}"
if [[ ! "${remote_config}" =~ ^[A-Za-z0-9/_.-]+$ ]]; then
  printf 'HORUS_REMOTE_CONFIG must be a simple container path (got %s).\n' "${remote_config}" >&2
  exit 2
fi
sitl_param_file="${HORUS_SITL_PARAM_FILE:-${sitl_param_default}}"
if [[ ! "${sitl_param_file}" =~ ^[A-Za-z0-9_./:-]+$ ]]; then
  printf 'HORUS_SITL_PARAM_FILE must be a simple container path or colon-separated list.\n' >&2
  exit 2
fi

state_dir="${HORUS_REMOTE_STATE_DIR}"
local_mcp_port="${HORUS_MCP_LOCAL_PORT}"
control_socket="${state_dir}/ssh-control"
token_file="${state_dir}/mcp-token"
started_file="${state_dir}/started"
# Koko's clock at session start; remote_down.sh keeps it so remote_fetch_logs.sh can select this
# session's logs and runs after the stack is stopped. The next remote_up.sh replaces it.
session_start_file="${state_dir}/session-start"
tunnel_log="${state_dir}/tunnel.log"
if [[ -e "${started_file}" || -S "${control_socket}" ]]; then
  printf 'A managed %s session already exists; run scripts/koko/remote_down.sh first.\n' \
    "${HORUS_REMOTE}" >&2
  exit 1
fi
mkdir -p -- "${state_dir}"
chmod 700 "${state_dir}"
rm -f -- "${session_start_file}"

if python3 -c 'import socket, sys; s=socket.socket(); s.settimeout(0.2); r=s.connect_ex(("127.0.0.1", int(sys.argv[1]))); s.close(); sys.exit(r != 0)' "${local_mcp_port}"; then
  printf 'Local 127.0.0.1:%s is already in use; choose another HORUS_MCP_LOCAL_PORT before opening the Koko tunnel.\n' \
    "${local_mcp_port}" >&2
  exit 1
fi

if [[ -z "${HORUS_MCP_TOKEN:-}" ]]; then
  HORUS_MCP_TOKEN="$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')"
fi
if [[ "${HORUS_MCP_TOKEN}" == *$'\n'* || -z "${HORUS_MCP_TOKEN}" ]]; then
  printf 'HORUS_MCP_TOKEN must be a single non-empty line.\n' >&2
  exit 2
fi
export HORUS_MCP_TOKEN
# Optional: the crew roles' tokens (horus/mcp_server/roles.py), in this order: planner, pilot,
# spotter, safety officer. Unset or empty means the drone board has no such role; a pilot token
# makes the pilot the only AI flight writer. Each must be one line and differ from every other.
crew_token_vars=(
  HORUS_MCP_PLANNER_TOKEN HORUS_MCP_PILOT_TOKEN
  HORUS_MCP_SPOTTER_TOKEN HORUS_MCP_SAFETY_OFFICER_TOKEN
)
seen_tokens=("${HORUS_MCP_TOKEN}")
for crew_token_var in "${crew_token_vars[@]}"; do
  crew_token="${!crew_token_var:-}"
  if [[ "${crew_token}" == *$'\n'* ]]; then
    printf '%s must be a single line.\n' "${crew_token_var}" >&2
    exit 2
  fi
  if [[ -z "${crew_token}" ]]; then
    continue
  fi
  for other in "${seen_tokens[@]}"; do
    if [[ "${crew_token}" == "${other}" ]]; then
      printf '%s must differ from every other drone board token.\n' "${crew_token_var}" >&2
      exit 2
    fi
  done
  seen_tokens+=("${crew_token}")
done
umask 077
printf '%s\n' "${HORUS_MCP_TOKEN}" > "${token_file}"
chmod 600 "${token_file}"

remote_started=0
tunnel_started=0
complete=0
close_tunnel() {
  if (( tunnel_started == 1 )); then
    ssh -S "${control_socket}" -O exit "${HORUS_REMOTE}" >/dev/null 2>&1 || true
    tunnel_started=0
  fi
}
stop_remote_stack() {
  local status=0
  horus_koko_remote_script "${remote_container}" <<'REMOTE_STOP' || status=$?
set -Eeuo pipefail
container="$1"
if docker container inspect "${container}" >/dev/null 2>&1; then
  cd -- "${project_dir}"
  HORUS_SIM_CONTAINER_NAME="${container}" ./sim/run.sh stop
fi
REMOTE_STOP
  if (( status == 0 )); then
    rm -f -- "${started_file}" "${token_file}"
  fi
  return "${status}"
}
cleanup() {
  local status=$?
  trap - EXIT INT TERM
  if (( complete == 0 )); then
    close_tunnel
    if (( remote_started == 1 )); then
      if stop_remote_stack; then
        remote_started=0
      else
        printf 'Remote stack cleanup failed; state remains in %s for retry.\n' \
          "${state_dir}" >&2
      fi
    else
      rm -f -- "${token_file}"
    fi
    if (( tunnel_started == 0 )); then
      rm -f -- "${tunnel_log}"
    fi
  fi
  exit "${status}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if ! ssh -T "${HORUS_REMOTE}" \
  'command -v docker >/dev/null && command -v rsync >/dev/null && docker info >/dev/null'; then
  printf 'Remote Docker/rsync preflight failed on %s (Docker must work without sudo).\n' \
    "${HORUS_REMOTE}" >&2
  exit 1
fi
if ssh -T "${HORUS_REMOTE}" docker container inspect "${remote_container}" >/dev/null 2>&1; then
  printf 'Remote container %s already exists on %s; refusing to replace it.\n' \
    "${remote_container}" "${HORUS_REMOTE}" >&2
  exit 1
fi
ssh -T "${HORUS_REMOTE}" date +%s > "${session_start_file}"

rsync --archive --compress --delete \
  --exclude='/.git/***' \
  --exclude='/.venv/***' \
  --exclude='/.venv-host/***' \
  --exclude='/.pytest_cache/***' \
  --exclude='/**/__pycache__/***' \
  --exclude='/**/.cache/***' \
  --exclude='/runs/***' \
  --exclude='/sim/logs/***' \
  --exclude='/sim/run/***' \
  --exclude='/models/***' \
  --exclude='/data/***' \
  "${PROJECT_DIR}/" "${HORUS_REMOTE}:${HORUS_REMOTE_DIR}/"

remote_arch="$(ssh -T "${HORUS_REMOTE}" uname -m)"
case "${remote_arch}" in
  x86_64|amd64) remote_arch=amd64 ;;
  aarch64|arm64) remote_arch=arm64 ;;
esac
remote_image_arch="$(ssh -T "${HORUS_REMOTE}" docker image inspect \
  --format '{{.Architecture}}' "${HORUS_REMOTE_SIM_IMAGE}" 2>/dev/null || true)"
remote_image_id="$(ssh -T "${HORUS_REMOTE}" docker image inspect \
  --format '{{.Id}}' "${HORUS_REMOTE_SIM_IMAGE}" 2>/dev/null || true)"
local_image_arch="$(docker image inspect --format '{{.Architecture}}' \
  "${HORUS_REMOTE_SIM_IMAGE}" 2>/dev/null || true)"
local_image_id="$(docker image inspect --format '{{.Id}}' \
  "${HORUS_REMOTE_SIM_IMAGE}" 2>/dev/null || true)"
if [[ "${remote_image_arch}" != "${remote_arch}" \
  || -z "${remote_image_id}" \
  || ( -n "${local_image_id}" && "${remote_image_id}" != "${local_image_id}" ) ]]; then
  if [[ -n "${local_image_id}" && "${local_image_arch}" == "${remote_arch}" ]]; then
    printf 'Transferring %s to %s over SSH.\n' \
      "${HORUS_REMOTE_SIM_IMAGE}" "${HORUS_REMOTE}"
    docker save "${HORUS_REMOTE_SIM_IMAGE}" | \
      ssh -T "${HORUS_REMOTE}" docker load
  else
    printf 'Building %s natively on %s; no matching local image is available.\n' \
      "${HORUS_REMOTE_SIM_IMAGE}" "${HORUS_REMOTE}"
    horus_koko_remote_script "${HORUS_REMOTE_SIM_IMAGE}" <<'REMOTE_BUILD'
set -Eeuo pipefail
cd -- "${project_dir}"
HORUS_SIM_IMAGE="$1" ./sim/run.sh build
REMOTE_BUILD
  fi
fi

printf 'Ensuring perception model cache on %s.\n' "${HORUS_REMOTE}"
horus_koko_remote_script <<'REMOTE_MODELS'
set -Eeuo pipefail
cd -- "${project_dir}"
if [[ ! -f models/yolov8n.onnx || ! -f models/osnet_x0_25_msmt17.onnx ]]; then
  model_tools_dir="$(mktemp -d "${TMPDIR:-/tmp}/horus-model-tools.XXXXXX")"
  trap 'rm -rf -- "${model_tools_dir}"' EXIT
  python3 -m venv "${model_tools_dir}/venv"
  "${model_tools_dir}/venv/bin/pip" install --disable-pip-version-check \
    --no-cache-dir 'onnx>=1.16,<2'
  HORUS_PYTHON="${model_tools_dir}/venv/bin/python" bash scripts/fetch_models.sh
fi
REMOTE_MODELS

printf 'Starting headless Gazebo/SITL on %s (%s).\n' "${HORUS_REMOTE}" "${remote_world}"
printf 'MCP config: %s (SITL params: %s)\n' "${remote_config}" "${sitl_param_file}"
remote_gz_override="${HORUS_REMOTE_GZ_IP:--}"
remote_relay="${HORUS_GZ_RELAY_REMOTE:--}"
horus_koko_remote_script \
  "${HORUS_LOCAL_IP}" "${remote_gz_override}" \
  "${HORUS_GZ_PARTITION}" "${remote_relay}" "${HORUS_REMOTE_SIM_IMAGE}" \
  "${remote_container}" "${HORUS_REMOTE_SIM_GPU}" "${sitl_param_file}" \
  "${HORUS_REMOTE_SIM_MEMORY_LIMIT:-8g}" "${HORUS_REMOTE_SIM_MEMORY_SWAP_LIMIT:-9g}" \
  "${remote_world}" <<'REMOTE_START'
set -Eeuo pipefail
local_ip="$1"
remote_gz_ip="$2"
partition="$3"
relay="$4"
image="$5"
container="$6"
gpu_mode="$7"
param_file="$8"
memory_limit="$9"
memory_swap_limit="${10}"
world="${11}"
if [[ "${remote_gz_ip}" == - ]]; then
  route="$(ip -4 -o route get "${local_ip}")"
  read -r -a route_fields <<< "${route}"
  remote_gz_ip=""
  for ((index = 0; index + 1 < ${#route_fields[@]}; index++)); do
    if [[ "${route_fields[index]}" == src ]]; then
      remote_gz_ip="${route_fields[index + 1]}"
      break
    fi
  done
fi
if [[ -z "${remote_gz_ip}" || "${remote_gz_ip}" == 127.* ]]; then
  printf 'Could not determine Koko Ethernet GZ_IP; set HORUS_REMOTE_GZ_IP.\n' >&2
  exit 1
fi
cd -- "${project_dir}"
export GZ_IP="${remote_gz_ip}"
export GZ_PARTITION="${partition}"
if [[ "${relay}" == - ]]; then
  unset GZ_RELAY
else
  export GZ_RELAY="${relay}"
fi
export HORUS_SIM_IMAGE="${image}"
export HORUS_SIM_CONTAINER_NAME="${container}"
export HORUS_SIM_GPU="${gpu_mode}"
export HORUS_SITL_PARAM_FILE="${param_file}"
export HORUS_SIM_MEMORY_LIMIT="${memory_limit}"
export HORUS_SIM_MEMORY_SWAP_LIMIT="${memory_swap_limit}"
./sim/run.sh start "${world}"
REMOTE_START
remote_started=1
printf '%s\n' "${remote_container}" > "${started_file}"

# start_sim.sh already started the optional grounder; wait for its health check before MCP.
printf 'Checking optional text grounder on %s before MCP startup.\n' "${HORUS_REMOTE}"
ssh -T "${HORUS_REMOTE}" bash -s -- "${remote_container}" <<'REMOTE_GROUNDER'
set -Eeuo pipefail
container="$1"
if ! docker exec "${container}" test -x /horus/models/grounder-venv/bin/python; then
  printf '%s\n' 'Optional grounder venv is absent; continuing without text grounding.'
  exit 0
fi
for ((attempt = 0; attempt < 120; attempt++)); do
  if docker exec "${container}" /opt/horus-venv/bin/python -c \
    'import urllib.request; urllib.request.urlopen("http://127.0.0.1:8100/health", timeout=0.4)' \
    >/dev/null 2>&1; then
    printf '%s\n' 'Grounder health check passed on 127.0.0.1:8100.'
    exit 0
  fi
  sleep 1
done
printf '%s\n' 'Optional grounder did not become healthy within 120 seconds; starting MCP without it.' >&2
REMOTE_GROUNDER
# Remote commands start in the remote $HOME, so a relative HORUS_REMOTE_DIR resolves there
# (as for rsync above). The tokens travel on stdin, never on a command line: main first, then the
# crew roles in start_mcp.sh's order (planner, pilot, spotter, safety officer), empty allowed.
printf '%s\n%s\n%s\n%s\n%s\n' "${HORUS_MCP_TOKEN}" "${HORUS_MCP_PLANNER_TOKEN:-}" \
  "${HORUS_MCP_PILOT_TOKEN:-}" "${HORUS_MCP_SPOTTER_TOKEN:-}" \
  "${HORUS_MCP_SAFETY_OFFICER_TOKEN:-}" | ssh -T "${HORUS_REMOTE}" \
  bash "${HORUS_REMOTE_DIR}/scripts/koko/start_mcp.sh" "${remote_container}" \
  "${remote_config}" "${HORUS_LOG_LEVEL:-INFO}"

ssh -T "${HORUS_REMOTE}" bash -s -- "${remote_container}" <<'REMOTE_READY'
set -Eeuo pipefail
container="$1"
# MCP binds 8000 only after SITL's first heartbeat; generated 1.2 km worlds allow up to 180 s
# (flight.heartbeat_timeout_s), so wait a little longer than that.
for ((attempt = 0; attempt < 420; attempt++)); do
  if [[ "$(docker inspect --format '{{.State.Running}}' "${container}" 2>/dev/null || true)" != true ]]; then
    printf 'Remote simulation container stopped while MCP was starting.\n' >&2
    exit 1
  fi
  if docker exec "${container}" python3 -c \
    'import socket,sys; s=socket.socket(); s.settimeout(0.25); r=s.connect_ex(("127.0.0.1",8000)); s.close(); sys.exit(r)'; then
    exit 0
  fi
  sleep 0.5
done
printf 'Timed out waiting for remote loopback MCP on 127.0.0.1:8000.\n' >&2
exit 1
REMOTE_READY
# SITL (and so Gazebo's lockstep world) only runs once MCP has connected on 5760, so the camera
# renders frames only after this point.
printf 'Enabling Koko camera RTP.\n'
horus_koko_remote_script "${remote_container}" <<'REMOTE_CAMERA'
set -Eeuo pipefail
"${project_dir}/sim/scripts/enable_camera_stream.sh" "$1"
REMOTE_CAMERA

nohup ssh -M -S "${control_socket}" -N -T \
  -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
  -L "127.0.0.1:${local_mcp_port}:127.0.0.1:8000" "${HORUS_REMOTE}" \
  </dev/null >"${tunnel_log}" 2>&1 &
tunnel_pid=$!
tunnel_started=1
for ((attempt = 0; attempt < 60; attempt++)); do
  if python3 -c 'import socket,sys; s=socket.socket(); s.settimeout(0.25); r=s.connect_ex(("127.0.0.1",int(sys.argv[1]))); s.close(); sys.exit(r)' "${local_mcp_port}" \
    >/dev/null 2>&1; then
    break
  fi
  if ! kill -0 "${tunnel_pid}" 2>/dev/null; then
    printf 'SSH MCP tunnel exited; inspect %s.\n' "${tunnel_log}" >&2
    exit 1
  fi
  sleep 0.25
done
if ! python3 -c 'import socket,sys; s=socket.socket(); s.settimeout(0.25); r=s.connect_ex(("127.0.0.1",int(sys.argv[1]))); s.close(); sys.exit(r)' "${local_mcp_port}" \
  >/dev/null 2>&1; then
  printf 'Timed out waiting for local MCP tunnel at 127.0.0.1:%s.\n' "${local_mcp_port}" >&2
  exit 1
fi
complete=1
printf 'Remote stack is ready. MCP is loopback-only at http://127.0.0.1:%s/mcp.\n' "${local_mcp_port}"
printf 'GZ partition %s; local %s -> remote %s.\n' \
  "${HORUS_GZ_PARTITION}" "${HORUS_LOCAL_GZ_IP}" \
  "${HORUS_REMOTE_GZ_IP:-route-selected}"
printf 'MCP token stored with mode 0600 at %s.\n' "${token_file}"
