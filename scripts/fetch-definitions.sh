#!/usr/bin/env bash
# Copies the current ClamAV definitions from S3 into .definitions/ for the scanner image build.
#
# The prod stack's clamavDefinitions job keeps s3://<bucket>/clamav/current/ up to date. This script reads its
# manifest.json, downloads each listed file by its S3 version id (one consistent set even while the job writes),
# checks sha256 and size against the manifest and each .cvd's header version, and fails when the set is missing,
# incomplete or too far behind ClamAV's current versions (lib/definitions-freshness.sh). The Dockerfile then checks the
# signatures with sigtool.
# It writes .definitions/versions (CLAMAV_MAIN, CLAMAV_DAILY, CLAMAV_BYTECODE, CLAMAV_DAILY_BUILT_AT) for labels.
#
# Needs the AWS CLI signed in to the account (a CI role, or your own AWS login locally), jq and sha256sum or
# shasum. Environment (all optional):
#   CLAMAV_DEFINITIONS_BUCKET         default s3-scanner-clamav-definitions-<account>
#   CLAMAV_DEFINITIONS_PREFIX         default clamav
#   CLAMAV_DEFINITIONS_DIR            default .definitions
#   CLAMAV_DEFINITIONS_MAX_BEHIND_HOURS  default 24
set -euo pipefail

readonly DATABASES=(main daily bytecode)
PREFIX=${CLAMAV_DEFINITIONS_PREFIX:-clamav}
OUT=${CLAMAV_DEFINITIONS_DIR:-.definitions}
# shellcheck source=scripts/lib/definitions-freshness.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/definitions-freshness.sh"

log() { printf '[definitions] %s\n' "$*"; }
fail() {
	printf '[definitions] FAILED: %s\n' "$1" >&2
	[ -n "${2:-}" ] && printf '[definitions] Next step: %s\n' "$2" >&2
	exit 1
}

for cmd in aws jq; do
	command -v "$cmd" >/dev/null || fail "$cmd is not installed"
done
if command -v sha256sum >/dev/null; then
	sha256() { sha256sum "$1" | cut -d' ' -f1; }
else
	sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
fi
file_size() { wc -c <"$1" | tr -d ' '; }
# A CVD header is ClamAV-VDB:<time>:<version>:<sigs>:<flevel>:<md5>:<dsig>:<builder>:<build time, unix seconds>
cvd_field() { head -c 512 "$1" | tr -d '\0' | cut -d: -f"$2" | tr -d ' '; }

if [ -z "${CLAMAV_DEFINITIONS_BUCKET:-}" ]; then
	ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text) ||
		fail "the AWS CLI is not signed in" "sign in to AWS (locally: your own AWS login), then re-run"
	CLAMAV_DEFINITIONS_BUCKET="s3-scanner-clamav-definitions-${ACCOUNT_ID}"
fi
BUCKET=$CLAMAV_DEFINITIONS_BUCKET
SOURCE="s3://${BUCKET}/${PREFIX}/current/"

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
rm -rf "$OUT"
mkdir -p "$OUT"

if ! aws s3api get-object --bucket "$BUCKET" --key "${PREFIX}/current/manifest.json" "$WORK_DIR/manifest.json" \
	>/dev/null 2>"$WORK_DIR/err"; then
	cat "$WORK_DIR/err" >&2
	fail "could not read ${SOURCE}manifest.json" \
		"check you can read the bucket (IMAGE_BUILD_ROLE in CI, or your own AWS login), that the prod stack is deployed and that its job s3-scanner-prod-clamav-definitions has run"
fi
MANIFEST="$WORK_DIR/manifest.json"
[ "$(jq -r '.schema' "$MANIFEST")" = 1 ] || fail "manifest schema $(jq -r '.schema' "$MANIFEST") is not the one this script reads (1)"

# Exactly one .cvd and one .sign per database, with names this script expects (the names become paths).
expected=$(for db in "${DATABASES[@]}"; do jq -r --arg db "$db" '.databases[$db] | (.file, .sign) // empty' "$MANIFEST"; done | sort)
listed=$(jq -r '.files | keys[]' "$MANIFEST" | sort)
if [ "$(printf '%s\n' "$expected" | wc -l | tr -d ' ')" -ne 6 ] || [ "$expected" != "$listed" ]; then
	fail "the manifest does not list exactly main, daily and bytecode with their .sign files: $(printf '%s' "$listed" | paste -sd' ' -)"
fi
while IFS= read -r name; do
	[[ "$name" =~ ^(main|daily|bytecode)(\.cvd|-[0-9]+\.cvd\.sign)$ ]] || fail "unexpected file name in the manifest: $name"
done <<<"$listed"

while IFS=$'\t' read -r name key version_id want_sha want_size; do
	aws s3api get-object --bucket "$BUCKET" --key "$key" --version-id "$version_id" "$OUT/$name" >/dev/null 2>"$WORK_DIR/err" || {
		cat "$WORK_DIR/err" >&2
		fail "could not download $key (version $version_id)"
	}
	[ "$(file_size "$OUT/$name")" = "$want_size" ] || fail "$name is $(file_size "$OUT/$name") bytes, the manifest says $want_size"
	[ "$(sha256 "$OUT/$name")" = "$want_sha" ] || fail "$name does not match the manifest's sha256"
done < <(jq -r '.files | to_entries[] | [.key, .value.key, .value.version_id, .value.sha256, (.value.size | tostring)] | @tsv' "$MANIFEST")

for db in "${DATABASES[@]}"; do
	file=$(jq -r --arg db "$db" '.databases[$db].file' "$MANIFEST")
	want=$(jq -r --arg db "$db" '.databases[$db].version' "$MANIFEST")
	[ "$(cvd_field "$OUT/$file" 1)" = ClamAV-VDB ] || fail "$file has no CVD header"
	got=$(cvd_field "$OUT/$file" 3)
	[ "$got" = "$want" ] || fail "$file is version $got, the manifest says $want"
done

# Bash 3.2 (macOS's /bin/bash) has no associative arrays.
MAIN_VERSION=$(cvd_field "$OUT/main.cvd" 3)
DAILY_VERSION=$(cvd_field "$OUT/daily.cvd" 3)
BYTECODE_VERSION=$(cvd_field "$OUT/bytecode.cvd" 3)
BUILT_AT=$(cvd_field "$OUT/daily.cvd" 9)
for v in "$MAIN_VERSION" "$DAILY_VERSION" "$BYTECODE_VERSION"; do
	[[ "$v" =~ ^[0-9]+$ ]] || fail "a .cvd header version is not a number: $(printf '%q' "$v")"
done
[[ "$BUILT_AT" =~ ^[0-9]+$ ]] || fail "daily.cvd's header has no build time"
AGE_HOURS=$((($(date +%s) - BUILT_AT) / 3600))
BUILT_AT_UTC=$(jq -rn --argjson t "$BUILT_AT" '$t | todate')
FRESHNESS=$(definitions_freshness "$BUCKET" "$PREFIX" "main=$MAIN_VERSION" "daily=$DAILY_VERSION" "bytecode=$BYTECODE_VERSION") ||
	fail "the definitions are not known to be current: $FRESHNESS" \
		"check the job s3-scanner-prod-clamav-definitions (its logs, and the alarms s3-scanner-prod-clamav-definitions-stale and -job)"

cat >"$OUT/versions" <<EOF
CLAMAV_MAIN=${MAIN_VERSION}
CLAMAV_DAILY=${DAILY_VERSION}
CLAMAV_BYTECODE=${BYTECODE_VERSION}
CLAMAV_DAILY_BUILT_AT=${BUILT_AT_UTC}
EOF
log "from ${SOURCE} (manifest updated $(jq -r '.updated_at' "$MANIFEST"))"
log "$FRESHNESS"
log "main ${MAIN_VERSION}, daily ${DAILY_VERSION} (built ${BUILT_AT_UTC}, ${AGE_HOURS} h ago), bytecode ${BYTECODE_VERSION}"
