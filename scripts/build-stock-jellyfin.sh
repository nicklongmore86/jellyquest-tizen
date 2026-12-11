#!/usr/bin/env bash
# Build and sign the STOCK Jellyfin Tizen app (AprZAARz4r.Jellyfin 0.1.0) from
# pinned upstream sources, with jellyfin-web 12.x carrying the remote Pause-key
# fix (jellyfin-web PR #8859). Builds and signs only: it never talks to a TV.
#
# Usage: scripts/build-stock-jellyfin.sh [output.wgt]
#   default output: artifacts/Jellyfin-PauseFix.wgt (gitignored)
# Environment:
#   WORK_DIR      parent directory for the build (default: $TMPDIR or /tmp).
#                 The build always runs in a fresh mktemp subdirectory of it,
#                 and only that subdirectory is removed on exit.
#   KEEP_WORK=1   keep the build subdirectory after the build
#   REFERENCE_WGT optional: the stock WGT currently installed on the TV,
#                 passed to the verifier (see scripts/verify-stock-jellyfin.sh)
#
# Signing uses the 'dev' profile that is already configured inside the pinned
# Tizen image (vitalets sample author.p12 + SDK distributor cert). No password
# is passed, printed or stored by this script.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source-path=SCRIPTDIR source=stock-jellyfin.pins
source "${repo_root}/scripts/stock-jellyfin.pins"

output="${1:-${repo_root}/artifacts/Jellyfin-PauseFix.wgt}"
mkdir -p "$(dirname "${output}")"
output="$(cd "$(dirname "${output}")" && pwd)/$(basename "${output}")"

work_parent="${WORK_DIR:-${TMPDIR:-/tmp}}"
mkdir -p "${work_parent}"
# Owned scratch dir: never the caller's WORK_DIR itself.
work="$(mktemp -d "${work_parent%/}/stock-jellyfin-build.XXXXXX")"
cleanup() {
    if [[ "${KEEP_WORK:-0}" != 1 ]]; then
        # Containers write as the calling user, so a plain rm suffices.
        rm -rf "${work}"
    else
        echo "Kept build directory: ${work}" >&2
    fi
}
trap cleanup EXIT

log() { printf '\n==> %s\n' "$*"; }

fetch_commit() {
    local url="$1" commit="$2" dir="$3"
    rm -rf "${dir}"
    git init -q "${dir}"
    git -C "${dir}" fetch -q --depth 1 "${url}" "${commit}"
    git -C "${dir}" checkout -q --detach FETCH_HEAD
    [[ "$(git -C "${dir}" rev-parse HEAD)" == "${commit}" ]] || {
        echo "Checked-out commit in ${dir} does not match ${commit}" >&2
        exit 1
    }
}

node_run() {
    # $1: working directory inside /work; rest: shell command.
    local dir="$1"; shift
    docker run --rm \
        --user "$(id -u):$(id -g)" \
        -e HOME=/work/.home -e npm_config_cache=/work/.home/.npm \
        -e USE_SYSTEM_FONTS=1 \
        -v "${work}:/work" -w "/work/${dir}" \
        "${NODE_IMAGE}" bash -euo pipefail -c "$*"
}

log "Fetching pinned sources into ${work}"
fetch_commit "${JELLYFIN_WEB_REPO}" "${JELLYFIN_WEB_COMMIT}" "${work}/jellyfin-web"
fetch_commit "${JELLYFIN_TIZEN_REPO}" "${JELLYFIN_TIZEN_COMMIT}" "${work}/jellyfin-tizen"
mkdir -p "${work}/.home"

grep -q "19: 'Pause'" "${work}/jellyfin-web/src/scripts/keyboardNavigation.js" || {
    echo "jellyfin-web ${JELLYFIN_WEB_COMMIT} lacks the keycode 19 'Pause' mapping" >&2
    exit 1
}

log "Building jellyfin-web (production) with ${NODE_IMAGE}"
node_run jellyfin-web 'node --version; npm --version; npm ci --no-audit --no-fund; npm run build:production'

log "Building jellyfin-tizen against jellyfin-web/dist"
node_run jellyfin-tizen 'JELLYFIN_WEB_DIR=../jellyfin-web/dist npm ci --no-audit --no-fund'

log "Checking the built bundle for the keycode 19 'Pause' mapping"
# Minified KeyNames is e.g. {13:"Enter",19:"Pause",27:"Escape",37:"ArrowLeft",...}.
# Anchor on the arrow keys: the KeyboardEvent.key polyfill tables also map
# 19 to "Pause" (continuing 32:"Space",33:"PageUp") with or without the fix.
keynames_re='13:"Enter",19:"Pause",27:"Escape",(32:"Space",)?37:"ArrowLeft"'
hits=()
while IFS= read -r f; do
    hits+=("${f}")
done < <(grep -lE "${keynames_re}" "${work}"/jellyfin-tizen/www/*.js || true)
(( ${#hits[@]} > 0 )) || {
    echo "Built www/ does not contain the 19:\"Pause\" KeyNames entry" >&2
    exit 1
}
for f in "${hits[@]}"; do
    echo "${f#"${work}/"}:"
    grep -oE ".{0,40}${keynames_re}.{0,40}" "${f}" | head -1
done

log "Packaging and signing with profile '${TIZEN_PROFILE}' in ${TIZEN_IMAGE}"
# Upstream jellyfin-tizen build-web/package steps (README "Build WGT").
# The image keeps its signing profile under /home/developer and runs as root,
# so chown the outputs back to the caller afterwards.
docker run --rm \
    -v "${work}/jellyfin-tizen:/src" -w /src \
    --entrypoint bash "${TIZEN_IMAGE}" -euo pipefail -c "
        tizen version
        tizen build-web -e '.*' -e gulpfile.babel.js -e README.md -e 'node_modules/*' -e 'package*.json' -e 'yarn.lock'
        tizen package -t wgt -s '${TIZEN_PROFILE}' -o /src/out -- .buildResult
        chown -R $(id -u):$(id -g) /src/out /src/.buildResult
    " | grep -viE 'password'

built="$(ls "${work}"/jellyfin-tizen/out/*.wgt)"
cp "${built}" "${output}"

log "Verifying ${output}"
REFERENCE_WGT="${REFERENCE_WGT:-}" \
    "${repo_root}/scripts/verify-stock-jellyfin.sh" "${output}"

log "Done"
sha256sum "${output}"
