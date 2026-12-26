#!/usr/bin/env bash
# Tests scripts/fetch-definitions.sh against a stub aws CLI that serves a fake definitions set from a folder.
# No AWS access needed. Run: pnpm run test:fetch-definitions
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/fetch-definitions.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# The stub aws CLI: s3api get-object copies $STUB_BUCKET_DIR/<key> to the output file.
mkdir -p "$TMP/bin"
cat >"$TMP/bin/aws" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[ "$1 $2" = "s3api get-object" ] || { echo "stub aws: unexpected call: $*" >&2; exit 99; }
shift 2
key=
while [ $# -gt 1 ]; do
	case "$1" in
	--key) key=$2; shift 2 ;;
	--bucket | --version-id) shift 2 ;;
	*) echo "stub aws: unexpected argument $1" >&2; exit 99 ;;
	esac
done
[ -f "$STUB_BUCKET_DIR/$key" ] || { echo "An error occurred (NoSuchKey)" >&2; exit 254; }
cp "$STUB_BUCKET_DIR/$key" "$1"
STUB
chmod +x "$TMP/bin/aws"

if command -v sha256sum >/dev/null; then
	sha256() { sha256sum "$1" | cut -d' ' -f1; }
else
	sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
fi

# make_set <dir> <main version> <daily version> <bytecode version> <daily build time, unix seconds>
# Writes a .cvd per database (a 512-byte header and a body), its .sign file and manifest.json under <dir>/clamav/current/.
make_set() {
	local dir=$1/clamav/current db version sign stime files='{}' databases='{}'
	mkdir -p "$dir"
	for db in main daily bytecode; do
		case $db in
		main) version=$2 ;;
		daily) version=$3 ;;
		bytecode) version=$4 ;;
		esac
		stime=$5
		# The script never ties the .sign name to the header version, so a tampered set keeps a valid-looking name.
		sign="$db-${version//[^0-9]/}.cvd.sign"
		printf '%-512s' "ClamAV-VDB:01 Dec 2026 00-00 +0000:${version}:1:90:0:0:test:${stime}" | head -c 512 >"$dir/$db.cvd"
		printf 'body of %s\n' "$db" >>"$dir/$db.cvd"
		printf 'signature of %s\n' "$db" >"$dir/$sign"
		for name in "$db.cvd" "$sign"; do
			files=$(jq -c --arg n "$name" --arg sha "$(sha256 "$dir/$name")" --argjson size "$(wc -c <"$dir/$name" | tr -d ' ')" \
				'. + {($n): {key: ("clamav/current/" + $n), version_id: "v1", sha256: $sha, size: $size}}' <<<"$files")
		done
		databases=$(jq -c --arg db "$db" --arg v "$version" --arg sign "$sign" \
			'. + {($db): {file: ($db + ".cvd"), sign: $sign, version: $v}}' <<<"$databases")
	done
	jq -n --argjson f "$files" --argjson d "$databases" \
		'{schema: 1, updated_at: "2026-12-01T00:00:00Z", databases: $d, files: $f}' >"$dir/manifest.json"
}

PASS=0
FAILED=0
ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAILED=$((FAILED + 1)); printf 'FAIL %s\n' "$1"; }

# run <name> <expected exit> <bucket dir>; runs in a fresh working folder, output in $TMP/out
run() {
	local name=$1 want=$2 bucket=$3 work got=0
	work=$(mktemp -d "$TMP/work.XXXX")
	(cd "$work" && PATH="$TMP/bin:$PATH" STUB_BUCKET_DIR="$bucket" CLAMAV_DEFINITIONS_BUCKET=test-bucket \
		bash "$SCRIPT" >"$TMP/out" 2>&1) || got=$?
	LAST_WORK=$work
	if [ "$got" = "$want" ]; then ok "$name (exit $got)"; else bad "$name: exit $got, want $want"; sed 's/^/     /' "$TMP/out"; fi
}

NOW=$(date +%s)
iso() { jq -rn --argjson t "$((NOW - $1 * 3600))" '$t | todate'; }
# add_status <dir> <hours since the job's last check> <latest daily version> <hours since the job first saw it>
add_status() {
	jq -n --arg checked "$(iso "$2")" --argjson daily "$3" --arg seen "$(iso "$4")" --arg old "$(iso 200)" '{schema: 1, checked_at: $checked, seen: {
		main: [{version: 62, first_seen: $old}], bytecode: [{version: 339, first_seen: $old}],
		daily: ([{version: 27840, first_seen: $old}, {version: $daily, first_seen: $seen}] | unique_by(.version))}}' >"$1/clamav/current/status.json"
}

make_set "$TMP/good" 62 27840 339 "$((NOW - 3600))"
add_status "$TMP/good" 3 27840 4
run "a complete, fresh set" 0 "$TMP/good"
if grep -qx 'CLAMAV_DAILY=27840' "$LAST_WORK/.definitions/versions"; then ok "versions file holds the daily version"; else bad "versions file holds the daily version"; fi

make_set "$TMP/unchecked" 62 27840 339 "$((NOW - 3600))"
run "no status.json, though the set was built an hour ago" 1 "$TMP/unchecked"
if grep -q "status.json could not be read" "$TMP/out"; then ok "the failure names status.json"; else bad "the failure names status.json"; fi

make_set "$TMP/quiet" 62 27840 339 "$((NOW - 192 * 3600))"
add_status "$TMP/quiet" 3 27840 200
run "ClamAV published nothing newer for 8 days: the build still goes ahead" 0 "$TMP/quiet"

make_set "$TMP/newer" 62 27840 339 "$((NOW - 30 * 3600))"
add_status "$TMP/newer" 3 27843 5
run "a newer daily came out 5 hours ago" 0 "$TMP/newer"
add_status "$TMP/newer" 3 27841 25
run "a newer daily came out 25 hours ago" 1 "$TMP/newer"

make_set "$TMP/stopped" 62 27840 339 "$((NOW - 30 * 3600))"
add_status "$TMP/stopped" 25 27840 200
run "the job last checked ClamAV 25 hours ago" 1 "$TMP/stopped"

make_set "$TMP/garbled" 62 27840 339 "$((NOW - 3600))"
echo '{"schema": 2}' >"$TMP/garbled/clamav/current/status.json"
run "a status.json this script can't read" 1 "$TMP/garbled"

# No spaces: cvd_field strips them, and an attacker who can write the header can write a matching manifest too.
# shellcheck disable=SC2016 # the payloads are literal on purpose
for version in '1;id' '1$(id)' '1`id`' '1;touch${IFS}x'; do
	make_set "$TMP/inject" 62 "$version" 339 "$((NOW - 3600))"
	run "a header version holding shell code: $version" 1 "$TMP/inject"
	if [ -e "$LAST_WORK/.definitions/versions" ]; then bad "no versions file is written for $version"; else ok "no versions file is written for $version"; fi
	rm -rf "$TMP/inject"
done

printf '\n%d passed, %d failed\n' "$PASS" "$FAILED"
[ "$FAILED" -eq 0 ]
