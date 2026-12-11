#!/usr/bin/env bash
# Verify a stock Jellyfin Tizen WGT built by scripts/build-stock-jellyfin.sh.
# Offline checks only; never talks to a TV.
#
# Usage: scripts/verify-stock-jellyfin.sh <app.wgt>
# Environment:
#   REFERENCE_WGT  WGT whose config.xml must match byte for byte
#                  (default: artifacts/Jellyfin-Farmhouse.wgt, skipped if absent)
#
# Checks:
#   1. config.xml id/package/version are the stock identity
#   2. config.xml is identical to REFERENCE_WGT's config.xml
#   3. the bundle contains the keycode 19 'Pause' KeyNames entry
#   4. the author leaf certificate SHA-256 is EXPECTED_AUTHOR_SHA256
#   5. author-signature.xml and signature1.xml validate (xmlsec1), every
#      packaged file is covered by both, and both certificate chains lead to
#      the Tizen SDK developer/distributor CAs shipped in TIZEN_IMAGE
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source-path=SCRIPTDIR source=stock-jellyfin.pins
source "${repo_root}/scripts/stock-jellyfin.pins"

wgt="$(cd "$(dirname "${1:?WGT path is required}")" && pwd)/$(basename "$1")"
reference="${REFERENCE_WGT:-${repo_root}/artifacts/Jellyfin-Farmhouse.wgt}"

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
mkdir "${tmp}/app" "${tmp}/certs"
unzip -q "${wgt}" -d "${tmp}/app"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

# 1. Identity.
config="${tmp}/app/config.xml"
app_id="$(sed -n 's/.*<tizen:application id="\([^"]*\)".*/\1/p' "${config}")"
package="$(sed -n 's/.*<tizen:application [^>]*package="\([^"]*\)".*/\1/p' "${config}")"
version="$(sed -n 's/.*<widget [^>]*version="\([^"]*\)".*/\1/p' "${config}")"
[[ "${app_id}" == "${EXPECTED_APP_ID}" ]] || fail "application id ${app_id} != ${EXPECTED_APP_ID}"
[[ "${package}" == "${EXPECTED_PACKAGE}" ]] || fail "package ${package} != ${EXPECTED_PACKAGE}"
[[ "${version}" == "${EXPECTED_VERSION}" ]] || fail "version ${version} != ${EXPECTED_VERSION}"
pass "identity id=${app_id} package=${package} version=${version}"

# 2. config.xml against the reference build.
if [[ -f "${reference}" ]]; then
    unzip -p "${reference}" config.xml > "${tmp}/reference-config.xml"
    diff -u "${tmp}/reference-config.xml" "${config}" || fail "config.xml differs from ${reference}"
    pass "config.xml identical to $(basename "${reference}")"
    diff <(unzip -Z1 "${reference}" | grep -v '/$' | sort) \
         <(unzip -Z1 "${wgt}" | grep -v '/$' | sort) \
         > "${tmp}/filelist.diff" || true
    echo "INFO: file-list differences vs $(basename "${reference}") (< reference, > new):"
    grep -vE '^[<>] www/' "${tmp}/filelist.diff" | grep -E '^[<>]' || echo "      (none outside www/)"
    echo "      www/ entries: $(unzip -Z1 "${reference}" | grep -c '^www/.*[^/]$') -> $(unzip -Z1 "${wgt}" | grep -c '^www/.*[^/]$')"
else
    echo "SKIP: reference WGT ${reference} not found; config.xml comparison skipped"
fi

# 3. The Pause fix is in the shipped JavaScript. Match the keyboardNavigation
# KeyNames literal (followed by the arrow keys), not the KeyboardEvent.key
# polyfill tables, which also map 19 to "Pause" (they continue 33:"PageUp").
keynames_re='13:"Enter",19:"Pause",27:"Escape",(32:"Space",)?37:"ArrowLeft"'
grep -qE "${keynames_re}" "${tmp}"/app/www/*.js \
    || fail "no 19:\"Pause\" KeyNames entry in www/*.js"
grep -oE ".{0,40}${keynames_re}" "${tmp}"/app/www/*.js | sed "s|^${tmp}/app/|      |"
pass "bundle contains KeyNames 19:\"Pause\""

# Certificates from the signatures: the first X509Certificate is the leaf.
extract_certs() {
    awk -v out="$2" '
        /<X509Certificate>/ { n++; inside = 1; sub(/.*<X509Certificate>/, "") }
        inside {
            line = $0; done = sub(/<\/X509Certificate>.*/, "", line)
            gsub(/[ \t\r]/, "", line)
            if (line != "") buf[n] = buf[n] line "\n"
            if (done) inside = 0
        }
        END {
            for (i = 1; i <= n; i++) {
                f = out "-" i ".pem"
                printf "-----BEGIN CERTIFICATE-----\n%s-----END CERTIFICATE-----\n", buf[i] > f
            }
        }' "$1"
}
extract_certs "${tmp}/app/author-signature.xml" "${tmp}/certs/author"
extract_certs "${tmp}/app/signature1.xml" "${tmp}/certs/distributor"

# 4. Author leaf fingerprint.
leaf_fp="$(openssl x509 -in "${tmp}/certs/author-1.pem" -noout -fingerprint -sha256 | cut -d= -f2)"
openssl x509 -in "${tmp}/certs/author-1.pem" -noout -subject -issuer -dates | sed 's/^/      /'
[[ "${leaf_fp}" == "${EXPECTED_AUTHOR_SHA256}" ]] || fail "author leaf SHA-256 ${leaf_fp} != ${EXPECTED_AUTHOR_SHA256}"
pass "author leaf SHA-256 ${leaf_fp}"
dist_fp="$(openssl x509 -in "${tmp}/certs/distributor-1.pem" -noout -fingerprint -sha256 | cut -d= -f2)"
openssl x509 -in "${tmp}/certs/distributor-1.pem" -noout -subject -issuer | sed 's/^/      /'
echo "INFO: distributor leaf SHA-256 ${dist_fp}"

# 5a. Chains to the SDK CAs. The sample author cert expired in 2021, so check
# at its own issue time rather than now (the TV's acceptance is a separate,
# untested question; see docs/stock-jellyfin-update.md).
docker run --rm --entrypoint cat "${TIZEN_IMAGE}" \
    /tizen-studio/tools/certificate-generator/certificates/developer/tizen-developer-ca.cer \
    > "${tmp}/certs/developer-ca.cer"
docker run --rm --entrypoint cat "${TIZEN_IMAGE}" \
    /tizen-studio/tools/certificate-generator/certificates/distributor/tizen-distributor-ca.cer \
    > "${tmp}/certs/distributor-ca.cer"
chain_check() {
    local label="$1" prefix="$2" ca="$3" leaf at
    leaf="${prefix}-1.pem"
    at="$(date -d "$(openssl x509 -in "${leaf}" -noout -startdate | cut -d= -f2)" +%s)"
    at=$((at + 86400))
    cat "${ca}" > "${tmp}/certs/trust.pem"
    for c in "${prefix}"-*.pem; do
        [[ "${c}" == "${leaf}" ]] || cat "${c}" >> "${tmp}/certs/trust.pem"
    done
    openssl verify -attime "${at}" -partial_chain -CAfile "${tmp}/certs/trust.pem" "${leaf}" >/dev/null \
        || fail "${label} certificate chain does not verify against $(basename "${ca}")"
    pass "${label} chain verifies to $(openssl x509 -in "${ca}" -noout -subject | sed 's/^subject=//')"
}
chain_check author "${tmp}/certs/author" "${tmp}/certs/developer-ca.cer"
chain_check distributor "${tmp}/certs/distributor" "${tmp}/certs/distributor-ca.cer"

# 5b. Every packaged file is referenced by both signatures.
(cd "${tmp}/app" && find . -type f ! -name 'author-signature.xml' ! -name 'signature*.xml' | sed 's|^\./||' | sort) \
    > "${tmp}/files.txt"
for sig in author-signature.xml signature1.xml; do
    grep -o 'Reference URI="[^"#][^"]*"' "${tmp}/app/${sig}" | sed 's/^Reference URI="//; s/"$//' \
        | grep -v '^http' | python3 -c 'import sys, urllib.parse; [print(urllib.parse.unquote(l.rstrip("\n"))) for l in sys.stdin]' \
        | sort > "${tmp}/refs.txt"
    expected="${tmp}/files.txt"
    if [[ "${sig}" == signature1.xml ]]; then
        sort "${tmp}/files.txt" <(echo author-signature.xml) > "${tmp}/files-dist.txt"
        expected="${tmp}/files-dist.txt"
    fi
    diff "${expected}" "${tmp}/refs.txt" >/dev/null || fail "${sig} does not reference exactly the packaged files"
done
pass "both signatures cover all $(wc -l < "${tmp}/files.txt") packaged files"

# 5c. Cryptographic validation of both signatures (digests + RSA signature).
# --insecure skips xmlsec's own chain/time check, which 5a performs instead.
# The app is mounted read-only; the container (root, for apt) writes nothing back.
docker run --rm -v "${tmp}/app:/w:ro" -w /w \
    --entrypoint bash "${NODE_IMAGE}" -euo pipefail -c '
        apt-get update -qq >/dev/null
        apt-get install -y -qq --no-install-recommends xmlsec1 >/dev/null 2>&1
        for sig in author-signature.xml signature1.xml; do
            out="$(xmlsec1 --verify --insecure --enabled-key-data x509 --id-attr:Id Object "${sig}" 2>&1)" || {
                echo "${out}" | tail -5; echo "xmlsec1 rejected ${sig}" >&2; exit 1; }
            echo "PASS: xmlsec1 ${sig}: $(echo "${out}" | grep "SignedInfo References")"
        done
    '

echo "PASS: all checks for $(basename "${wgt}")"
sha256sum "${wgt}"
