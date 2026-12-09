#!/usr/bin/env bash
# Build one bench spot's tiles and heights into data/maps/gta/spots/<spot>, on the laptop: it
# needs the tile source cache data/maps/gta/source (scripts/maps/build_gta_tiles.py) and the
# map-builder environment (msgpack, lz4, cryptography, pyyaml). The survey is the mod's whole-map
# run, fetched with `scripts/koko/gta_survey.sh fetch --output b4_whole DIR`. Copy the result to
# Koko's bench checkout afterwards (rsync leaves out /data):
#   rsync -a data/maps/gta/spots/ koko:horus-bench/data/maps/gta/spots/
set -Eeuo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
if (( $# != 2 )); then
  printf 'usage: %s <spot> <survey-dir>\n' "$0" >&2
  exit 2
fi
spot="$1"
survey="$2"
python="${PYTHON:-python3}"
origin="$("${python}" - "${spot}" <<'PY'
import sys
from horus.bench.catalog import load_spots

spot = load_spots().get(sys.argv[1])
if spot is None:
    sys.exit(f'unknown GTA spot: {sys.argv[1]}')
print(f'{spot.x},{spot.y},{spot.heading_deg}')
PY
)"
out="data/maps/gta/spots/${spot}"
"${python}" scripts/maps/build_gta_heights.py "${survey}" --origin="${origin}" --out "${out}/heights"
"${python}" scripts/maps/build_gta_tiles.py --origin="${origin}" --out "${out}/tiles" --source data/maps/gta/source
