#!/usr/bin/env bash
# Tests scripts/promote-image.sh against a stub aws CLI and a throwaway git repo. No AWS access needed.
# Run: pnpm run test:promote
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/promote-image.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

REGISTRY=123456789012.dkr.ecr.ap-southeast-1.amazonaws.com
REPO=s3-scanner

# An image manifest and its real digest, so the script's hash check passes.
printf '{"schemaVersion":2,"mediaType":"application/vnd.docker.distribution.manifest.v2+json","config":{"digest":"sha256:%064d"}}' 0 >"$TMP/manifest.json"
SOURCE_DIGEST=sha256:$(node -e 'process.stdout.write(require("crypto").createHash("sha256").update(require("fs").readFileSync(process.argv[1])).digest("hex"))' "$TMP/manifest.json")
OTHER_DIGEST=sha256:$(printf '%064d' 1)

# The stub aws CLI. Behaviour comes from STUB_* variables; every write is logged to $STUB_LOG.
mkdir -p "$TMP/bin"
cat >"$TMP/bin/aws" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >>"$STUB_LOG"
case "$1 $2" in
"configure get") echo ap-southeast-1 ;;
"sts get-caller-identity") echo 123456789012 ;;
"ecr describe-repositories") echo MUTABLE ;;
"lambda get-function")
	if [ "$STUB_STG_IMAGE" = error ]; then echo "ResourceNotFoundException: Function not found" >&2; exit 254; fi
	echo "$STUB_STG_IMAGE" ;;
"ecr batch-get-image")
	if [ "${STUB_SOURCE_GONE:-}" = true ]; then
		echo '{"images":[],"failures":[{"failureCode":"ImageNotFound"}]}'
	else
		jq -n --rawfile m "$STUB_MANIFEST" '{images:[{imageManifest:$m,imageManifestMediaType:"application/vnd.docker.distribution.manifest.v2+json"}],failures:[]}'
	fi ;;
"ecr get-download-url-for-layer")
	label=${STUB_LABEL:-}
	cfg=$(jq -cn --arg l "$label" --arg d "${STUB_DEFS_BUILT:-}" --arg v "${STUB_DEFS_DAILY:-28221}" '{config:{Labels:(
		(if $l == "" then {} else {"org.opencontainers.image.revision":$l} end)
		+ (if $d == "" then {} else {"s3-scanner.clamav.daily.built":$d,"s3-scanner.clamav.main":"63","s3-scanner.clamav.daily":$v,"s3-scanner.clamav.bytecode":"339"} end)
		| if . == {} then null else . end)}}')
	echo "data:application/json,$(node -e 'process.stdout.write(encodeURIComponent(process.argv[1]))' "$cfg")" ;;
"s3api get-object")
	[ -n "${STUB_STATUS:-}" ] || { echo "An error occurred (AccessDenied)" >&2; exit 254; }
	cp "$STUB_STATUS" "${@: -1}" ;;
"ecr describe-images")
	if [ -f "$STUB_STATE" ]; then cat "$STUB_STATE"
	elif [ -n "${STUB_TARGET_DIGEST:-}" ]; then echo "$STUB_TARGET_DIGEST"
	else echo "An error occurred (ImageNotFoundException) when calling the DescribeImages operation" >&2; exit 254; fi ;;
"ecr put-image")
	echo "PUT $*" >>"$STUB_LOG.writes"
	if [ "${STUB_PUT_EXISTS:-}" = true ]; then
		echo "An error occurred (ImageAlreadyExistsException) when calling the PutImage operation" >&2
		echo "$STUB_SOURCE_DIGEST" >"$STUB_STATE"; exit 254
	fi
	echo "$STUB_SOURCE_DIGEST" >"$STUB_STATE"; echo '{}' ;;
*) echo "stub aws: unexpected call: $*" >&2; exit 99 ;;
esac
STUB
chmod +x "$TMP/bin/aws"

# A repo with three commits: A (staging's source), B (release: version bump only), C (src changed after A).
REPO_DIR="$TMP/repo"
mkdir -p "$REPO_DIR/src"
git -C "$REPO_DIR" init -q
git -C "$REPO_DIR" config user.email test@example.com
git -C "$REPO_DIR" config user.name test
printf '24\n' >"$REPO_DIR/.node-version"
printf '{"name":"s3-scanner","version":"3.0.2","dependencies":{"a":"1"}}\n' >"$REPO_DIR/package.json"
echo 'export const x = 1;' >"$REPO_DIR/src/eventLambda.mjs"
git -C "$REPO_DIR" add -A && git -C "$REPO_DIR" commit -qm A
COMMIT_A=$(git -C "$REPO_DIR" rev-parse HEAD)
printf '{"name":"s3-scanner","version":"3.1.0","dependencies":{"a":"1"}}\n' >"$REPO_DIR/package.json"
echo '# changelog' >"$REPO_DIR/CHANGELOG.md"
git -C "$REPO_DIR" add -A && git -C "$REPO_DIR" commit -qm B
COMMIT_B=$(git -C "$REPO_DIR" rev-parse HEAD)
echo 'export const x = 2;' >"$REPO_DIR/src/eventLambda.mjs"
git -C "$REPO_DIR" add -A && git -C "$REPO_DIR" commit -qm C
COMMIT_C=$(git -C "$REPO_DIR" rev-parse HEAD)

PASS=0
FAILED=0
# run <name> <expected exit> <commit to check out> [VAR=value ...] [-- script args]
run() {
	local name=$1 want=$2 commit=$3
	shift 3
	local envs=() args=()
	while [ $# -gt 0 ]; do
		if [ "$1" = -- ]; then shift; args=("$@"); break; fi
		envs+=("$1"); shift
	done
	git -C "$REPO_DIR" checkout -q "$commit"
	rm -f "$REPO_DIR/.image-ref" "$TMP/state" "$TMP/log" "$TMP/log.writes"
	local got=0
	(cd "$REPO_DIR" && env PATH="$TMP/bin:$PATH" STUB_LOG="$TMP/log" STUB_STATE="$TMP/state" \
		STUB_MANIFEST="$TMP/manifest.json" STUB_SOURCE_DIGEST="$SOURCE_DIGEST" \
		STUB_STG_IMAGE="$REGISTRY/$REPO@$SOURCE_DIGEST" "${envs[@]+"${envs[@]}"}" \
		"$SCRIPT" "${args[@]+"${args[@]}"}") >"$TMP/out" 2>&1 || got=$?
	CASE_OUT=$(cat "$TMP/out")
	CASE_WRITES=$(cat "$TMP/log.writes" 2>/dev/null || true)
	CASE_REF=$(cat "$REPO_DIR/.image-ref" 2>/dev/null || true)
	CASE_NAME=$name
	if [ "$got" -ne "$want" ]; then
		bad "exit $got, expected $want"
		return 1
	fi
	return 0
}
bad() {
	FAILED=$((FAILED + 1))
	printf 'FAIL %s: %s\n--- output ---\n%s\n--------------\n' "$CASE_NAME" "$1" "$CASE_OUT"
}
ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$CASE_NAME"; }
expect_out() { grep -qF -- "$1" <<<"$CASE_OUT" || { bad "output lacks: $1"; return 1; }; }
expect_put() {
	if ! grep -qF -- "--image-tag aarch64-nodejs24-$1" <<<"$CASE_WRITES" ||
		! grep -qF -- "--image-digest $SOURCE_DIGEST" <<<"$CASE_WRITES"; then
		bad "no put-image of $1 on the source digest"
		return 1
	fi
}
expect_no_put() { [ -z "$CASE_WRITES" ] || { bad "unexpected write: $CASE_WRITES"; return 1; }; }
expect_ref() { [ "$CASE_REF" = "$REGISTRY/$REPO@$SOURCE_DIGEST" ] || { bad ".image-ref is '$CASE_REF'"; return 1; }; }
expect_no_ref() { [ -z "$CASE_REF" ] || { bad ".image-ref written: $CASE_REF"; return 1; }; }

run "release: tag missing, staging built from this commit" 0 "$COMMIT_B" STUB_LABEL="$COMMIT_B" &&
	expect_put 3.1.0 && expect_ref && expect_out "result:        added aarch64-nodejs24-3.1.0" && ok

run "release: tag missing, staging built from the commit before the version bump" 0 "$COMMIT_B" STUB_LABEL="$COMMIT_A" &&
	expect_put 3.1.0 && expect_ref && expect_out "same image inputs" && ok

run "release: src changed since staging's build -> refuse" 1 "$COMMIT_C" STUB_LABEL="$COMMIT_A" &&
	expect_no_put && expect_no_ref && expect_out "src/eventLambda.mjs" && ok

run "release: src changed, PROMOTE_ALLOW_INPUT_MISMATCH=true -> promote with warning" 0 "$COMMIT_C" \
	STUB_LABEL="$COMMIT_A" PROMOTE_ALLOW_INPUT_MISMATCH=true &&
	expect_put 3.1.0 && expect_ref && expect_out "promoting anyway" && ok

run "release: staging image has no commit label -> refuse" 1 "$COMMIT_B" &&
	expect_no_put && expect_no_ref && expect_out "has no org.opencontainers.image.revision label" && ok

run "release: staging commit not in the clone -> refuse" 1 "$COMMIT_B" STUB_LABEL="$(printf 'f%.0s' {1..40})" &&
	expect_no_put && expect_out "is not in this clone" && ok

FRESH_DEFS=$(jq -rn --argjson t "$(($(date +%s) - 3600))" '$t | todate')

# status <file> <hours since ClamAV's daily 28222 was first seen>
status() {
	jq -n --argjson now "$(date +%s)" --argjson h "$2" '($now - 200 * 3600 | todate) as $old | {schema: 1, checked_at: ($now - 3600 | todate), seen: {
		main: [{version: 63, first_seen: $old}], bytecode: [{version: 339, first_seen: $old}],
		daily: [{version: 28221, first_seen: $old}, {version: 28222, first_seen: ($now - $h * 3600 | todate)}]}}' >"$1"
}
status "$TMP/status-5h.json" 5
status "$TMP/status-25h.json" 25

run "release: staging has ClamAV's latest daily, built 8 days ago -> promote" 0 "$COMMIT_B" STUB_LABEL="$COMMIT_B" \
	STUB_DEFS_BUILT="$(jq -rn '(now - 192 * 3600) | floor | todate')" STUB_DEFS_DAILY=28222 STUB_STATUS="$TMP/status-25h.json" &&
	expect_put 3.1.0 && expect_ref && expect_out "ClamAV had nothing newer" && ok

run "release: a newer daily came out 5 hours ago -> promote" 0 "$COMMIT_B" STUB_LABEL="$COMMIT_B" \
	STUB_DEFS_BUILT="$FRESH_DEFS" STUB_STATUS="$TMP/status-5h.json" &&
	expect_put 3.1.0 && expect_ref && expect_out "definitions: daily.cvd built $FRESH_DEFS" && ok

run "release: a newer daily came out 25 hours ago -> refuse" 1 "$COMMIT_B" STUB_LABEL="$COMMIT_B" \
	STUB_DEFS_BUILT="$FRESH_DEFS" STUB_STATUS="$TMP/status-25h.json" &&
	expect_no_put && expect_no_ref && expect_out "daily 28221 is behind ClamAV's 28222" && ok

run "release: status.json can't be read, staging's definitions an hour old -> refuse" 1 "$COMMIT_B" STUB_LABEL="$COMMIT_B" STUB_DEFS_BUILT="$FRESH_DEFS" &&
	expect_no_put && expect_no_ref && expect_out "status.json could not be read" && expect_out "AccessDenied" && ok

run "release: staging's image has no definitions label -> warn and promote" 0 "$COMMIT_B" STUB_LABEL="$COMMIT_B" &&
	expect_put 3.1.0 && expect_ref && expect_out "definitions not checked" && ok

run "daily: tag already on staging's image -> nothing to do" 0 "$COMMIT_B" \
	STUB_LABEL="$COMMIT_A" STUB_TARGET_DIGEST="$SOURCE_DIGEST" &&
	expect_no_put && expect_ref && expect_out "nothing to change" && ok

run "daily: staging built from unreleased code -> refuse, prod keeps its image" 1 "$COMMIT_B" \
	STUB_LABEL="$COMMIT_C" STUB_TARGET_DIGEST="$SOURCE_DIGEST" &&
	expect_no_put && expect_no_ref && expect_out "src/eventLambda.mjs" && expect_out "Production keeps the image it runs" && ok

run "daily: staging built from unreleased code, PROMOTE_ALLOW_INPUT_MISMATCH=true -> deploy with warning" 0 "$COMMIT_B" \
	STUB_LABEL="$COMMIT_C" STUB_TARGET_DIGEST="$SOURCE_DIGEST" PROMOTE_ALLOW_INPUT_MISMATCH=true &&
	expect_no_put && expect_ref && expect_out "WARNING: image-input check: mismatch" && ok

run "daily: staging's image has no commit label -> refuse" 1 "$COMMIT_B" STUB_TARGET_DIGEST="$SOURCE_DIGEST" &&
	expect_no_put && expect_no_ref && expect_out "has no org.opencontainers.image.revision label" && ok

run "tag on a different image -> refuse, never overwrite" 1 "$COMMIT_B" \
	STUB_LABEL="$COMMIT_B" STUB_TARGET_DIGEST="$OTHER_DIGEST" &&
	expect_no_put && expect_no_ref && expect_out "Not overwriting it" && ok

run "staging function missing -> refuse with next step" 1 "$COMMIT_B" STUB_STG_IMAGE=error &&
	expect_no_put && expect_out "could not read the staging function" && expect_out "Next step:" && ok

run "staging runs an image from another repo -> refuse" 1 "$COMMIT_B" \
	STUB_STG_IMAGE="$REGISTRY/other/repo@$SOURCE_DIGEST" &&
	expect_no_put && expect_out "not an image of" && ok

run "staging's image expired from ECR -> refuse with next step" 1 "$COMMIT_B" STUB_SOURCE_GONE=true &&
	expect_no_put && expect_out "is no longer in" && ok

run "concurrent run already added the tag -> success" 0 "$COMMIT_B" STUB_LABEL="$COMMIT_B" STUB_PUT_EXISTS=true &&
	expect_ref && expect_out "added aarch64-nodejs24-3.1.0" && ok

run "dry run: tag missing -> no write, no .image-ref" 0 "$COMMIT_B" STUB_LABEL="$COMMIT_B" -- --dry-run &&
	expect_no_put && expect_no_ref && expect_out "would add aarch64-nodejs24-3.1.0" && ok

run "unknown argument -> usage error" 2 "$COMMIT_B" -- --bogus && ok

printf '\n%d passed, %d failed\n' "$PASS" "$FAILED"
[ "$FAILED" -eq 0 ]
