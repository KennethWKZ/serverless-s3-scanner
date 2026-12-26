#!/usr/bin/env bash
# Promotes the image staging runs to the tag prod deploys, without building anything.
#
# Production never builds an image: it reuses the one staging built and tested. The release bumps package.json's version after staging built its image, so the tag serverless.mjs asks for
# (aarch64-nodejs<.node-version>-<package.json version>) may not exist yet. This script takes the digest the staging
# Lambda runs and adds that tag to it (ECR put-image with the same manifest), so the digest never changes. It then
# writes <repo>@<digest> to .image-ref; pass that to serverless.mjs as SCANNER_IMAGE_URI, so prod
# deploys exactly this digest even if a later build reuses the version tag.
#
#   tag missing                       -> add it to staging's image (needs the image-input check below to pass)
#   tag already on staging's image    -> deploy it if the image-input check passes; unreleased code on staging -> fail, prod keeps its image
#   tag on a different image          -> fail, never overwrite
#   staging image not found           -> fail with the next step
#   staging's definitions out of date -> fail (labels s3-scanner.clamav.*; no label only warns)
#
# Image-input check: build.pipeline.sh labels each image with its commit (org.opencontainers.image.revision). Before
# prod gets an image, the commit being deployed must have the same image inputs (Dockerfile, src, config, lockfile, build
# config, package.json apart from its version) as the commit staging's image came from.
#
# Usage: scripts/promote-image.sh [--dry-run]
#   --dry-run  read everything, change nothing in ECR, write no .image-ref
# Environment (all optional):
#   AWS_REGION                    defaults to the CLI's configured region
#   STG_FUNCTION_NAME             staging scanner Lambda (default s3-scanner-stg-event)
#   ECR_REPOSITORY                default s3-scanner
#   IMAGE_REF_FILE                default .image-ref
#   PROMOTE_ALLOW_INPUT_MISMATCH  true: promote even when the image-input check fails or can't run (logged)
#   CLAMAV_DEFINITIONS_MAX_BEHIND_HOURS  how long ClamAV may have had newer definitions than staging's image (default 24)
#   CLAMAV_DEFINITIONS_BUCKET, CLAMAV_DEFINITIONS_PREFIX  as in fetch-definitions.sh
set -euo pipefail

readonly REVISION_LABEL=org.opencontainers.image.revision
readonly DEFINITIONS_LABEL=s3-scanner.clamav
# Everything the Dockerfile copies or the bundle is built from. package.json is compared without its version.
readonly IMAGE_INPUTS=(src config esbuild.config.mjs pnpm-lock.yaml pnpm-workspace.yaml .npmrc .node-version
	.dockerignore build.pipeline.sh scripts/fetch-definitions.sh)
# shellcheck source=scripts/lib/definitions-freshness.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/definitions-freshness.sh"

DRY_RUN=false
for arg in "$@"; do
	case "$arg" in
	--dry-run) DRY_RUN=true ;;
	-h | --help)
		sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'
		exit 0
		;;
	*)
		echo "Unknown argument: $arg (try --help)" >&2
		exit 2
		;;
	esac
done

STG_FUNCTION_NAME=${STG_FUNCTION_NAME:-s3-scanner-stg-event}
ECR_REPOSITORY=${ECR_REPOSITORY:-s3-scanner}
IMAGE_REF_FILE=${IMAGE_REF_FILE:-.image-ref}
ALLOW_MISMATCH=${PROMOTE_ALLOW_INPUT_MISMATCH:-false}

log() { printf '[promote] %s\n' "$*"; }
warn() { printf '[promote] WARNING: %s\n' "$*" >&2; }
fail() {
	printf '[promote] FAILED: %s\n' "$1" >&2
	[ -n "${2:-}" ] && printf '[promote] Next step: %s\n' "$2" >&2
	exit 1
}

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

for cmd in aws jq git node; do
	command -v "$cmd" >/dev/null || fail "$cmd is not installed in this image"
done

# --- What prod asks for: the same tag serverless.mjs builds --------------------------------------------------------
NODE_VERSION=$(tr -d '[:space:]' <.node-version)
VERSION=$(jq -r .version package.json)
[[ "$NODE_VERSION" =~ ^[0-9]+$ ]] || fail ".node-version holds '$NODE_VERSION', expected a major version such as 24"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?$ ]] || fail "package.json version '$VERSION' is not semver"
TARGET_TAG="aarch64-nodejs${NODE_VERSION}-${VERSION}"
HEAD_COMMIT=$(git rev-parse HEAD)

AWS_REGION=${AWS_REGION:-$(aws configure get region || true)}
[ -n "$AWS_REGION" ] || fail "no AWS region" "set AWS_REGION"
export AWS_REGION
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
REPO_URI="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com/${ECR_REPOSITORY}"

log "commit:      $HEAD_COMMIT"
log "target tag:  ${REPO_URI}:${TARGET_TAG}"
$DRY_RUN && log "dry run: nothing in ECR changes and no ${IMAGE_REF_FILE} is written"

MUTABILITY=$(aws ecr describe-repositories --repository-names "$ECR_REPOSITORY" \
	--query 'repositories[0].imageTagMutability' --output text)
log "repo tags:   $MUTABILITY"
if [ "$MUTABILITY" = MUTABLE ]; then
	log "             (a later build can move this tag; prod deploys the digest in ${IMAGE_REF_FILE}, not the tag)"
fi

# --- What staging runs ----------------------------------------------------------------------------------------------
if ! STG_IMAGE=$(aws lambda get-function --function-name "$STG_FUNCTION_NAME" \
	--query 'Code.ResolvedImageUri || Code.ImageUri' --output text 2>"$WORK_DIR/lambda.err"); then
	cat "$WORK_DIR/lambda.err" >&2
	fail "could not read the staging function $STG_FUNCTION_NAME" \
		"check STG_FUNCTION_NAME and that staging is deployed"
fi
case "$STG_IMAGE" in
"${REPO_URI}@sha256:"*) SOURCE_DIGEST=${STG_IMAGE#"${REPO_URI}@"} ;;
*) fail "staging runs '$STG_IMAGE', not an image of ${REPO_URI} pinned by digest" \
	"deploy staging, then re-run this step" ;;
esac
[[ "$SOURCE_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "unexpected digest '$SOURCE_DIGEST' on $STG_FUNCTION_NAME"
log "staging:     $STG_FUNCTION_NAME runs $SOURCE_DIGEST"

# The manifest exactly as ECR stores it, so put-image keeps the digest.
if ! aws ecr batch-get-image --repository-name "$ECR_REPOSITORY" --image-ids imageDigest="$SOURCE_DIGEST" \
	--accepted-media-types application/vnd.docker.distribution.manifest.v2+json \
	application/vnd.oci.image.manifest.v1+json --output json >"$WORK_DIR/source.json"; then
	fail "could not read $SOURCE_DIGEST from ECR"
fi
# ECR returns one entry per tag on the digest, all with the same manifest.
if [ "$(jq '.images | length' "$WORK_DIR/source.json")" -lt 1 ]; then
	jq -c '.failures' "$WORK_DIR/source.json" >&2
	fail "staging's image $SOURCE_DIGEST is no longer in ${ECR_REPOSITORY} (a lifecycle rule may have expired it)" \
		"deploy staging, then re-run this step"
fi
jq -j '.images[0].imageManifest' "$WORK_DIR/source.json" >"$WORK_DIR/manifest.json"
MEDIA_TYPE=$(jq -r '.images[0].imageManifestMediaType' "$WORK_DIR/source.json")
MANIFEST_DIGEST=sha256:$(node -e 'process.stdout.write(require("crypto").createHash("sha256").update(require("fs").readFileSync(process.argv[1])).digest("hex"))' "$WORK_DIR/manifest.json")
[ "$MANIFEST_DIGEST" = "$SOURCE_DIGEST" ] ||
	fail "the manifest read from ECR hashes to $MANIFEST_DIGEST, not $SOURCE_DIGEST; tagging it would make a new image"

# --- Image-input check ----------------------------------------------------------------------------------------------
# Sets INPUT_CHECK (match | mismatch | unknown), INPUT_DETAIL and SOURCE_COMMIT.
INPUT_CHECK=unknown
INPUT_DETAIL=
SOURCE_COMMIT=

package_json_without_version() { jq -S 'del(.version)'; }

check_image_inputs() {
	local config_digest url
	config_digest=$(jq -r '.config.digest // empty' "$WORK_DIR/manifest.json")
	if [ -z "$config_digest" ]; then
		INPUT_DETAIL="the manifest has no config blob"
		return
	fi
	if ! url=$(aws ecr get-download-url-for-layer --repository-name "$ECR_REPOSITORY" --layer-digest "$config_digest" \
		--query downloadUrl --output text 2>/dev/null); then
		INPUT_DETAIL="could not get the image config from ECR"
		return
	fi
	# Node is always here; curl may not be in a CI image.
	if ! node -e 'fetch(process.argv[1]).then(async (r) => { if (!r.ok) process.exit(1); process.stdout.write(await r.text()); }).catch(() => process.exit(1))' \
		"$url" >"$WORK_DIR/config.json"; then
		INPUT_DETAIL="could not download the image config"
		return
	fi
	SOURCE_COMMIT=$(jq -r --arg l "$REVISION_LABEL" '.config.Labels[$l] // empty' "$WORK_DIR/config.json")
	if ! [[ "$SOURCE_COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
		SOURCE_COMMIT=
		INPUT_DETAIL="staging's image has no $REVISION_LABEL label (built before build.pipeline.sh added it)"
		return
	fi
	if [ "$SOURCE_COMMIT" = "$HEAD_COMMIT" ]; then
		INPUT_CHECK=match
		INPUT_DETAIL="staging's image was built from this commit"
		return
	fi
	if ! git cat-file -e "${SOURCE_COMMIT}^{commit}" 2>/dev/null; then
		# CI clones are often shallow and single-branch.
		git fetch --quiet --no-tags --depth=200 origin "$SOURCE_COMMIT" 2>/dev/null ||
			git fetch --quiet --no-tags --depth=200 origin '+refs/heads/*:refs/remotes/origin/*' 2>/dev/null ||
			true
	fi
	if ! git cat-file -e "${SOURCE_COMMIT}^{commit}" 2>/dev/null; then
		INPUT_DETAIL="commit $SOURCE_COMMIT is not in this clone"
		return
	fi
	local changed
	changed=$(git diff --name-only "$SOURCE_COMMIT" HEAD -- "${IMAGE_INPUTS[@]}")
	if ! diff -q <(git show "${SOURCE_COMMIT}:package.json" | package_json_without_version) \
		<(git show HEAD:package.json | package_json_without_version) >/dev/null; then
		changed=$(printf '%s\npackage.json (apart from version)' "$changed")
	fi
	changed=$(printf '%s' "$changed" | sed '/^$/d')
	if [ -z "$changed" ]; then
		INPUT_CHECK=match
		INPUT_DETAIL="built from $SOURCE_COMMIT, same image inputs as this commit"
	else
		INPUT_CHECK=mismatch
		INPUT_DETAIL="built from $SOURCE_COMMIT; image inputs that differ from this commit: $(printf '%s' "$changed" | paste -sd, - | sed 's/,/, /g')"
	fi
}

check_image_inputs
log "inputs:      $INPUT_CHECK ($INPUT_DETAIL)"

# --- How current the ClamAV definitions staging's image carries are --------------------------------------------------
DEFS_BUILT=
DEFS_VERSIONS=()
if [ -s "$WORK_DIR/config.json" ]; then
	DEFS_BUILT=$(jq -r --arg l "$DEFINITIONS_LABEL.daily.built" '.config.Labels[$l] // empty' "$WORK_DIR/config.json")
	for db in main daily bytecode; do
		DEFS_VERSIONS+=("$db=$(jq -r --arg l "$DEFINITIONS_LABEL.$db" '.config.Labels[$l] // empty' "$WORK_DIR/config.json")")
	done
fi
if [ -z "$DEFS_BUILT" ]; then
	warn "staging's image has no $DEFINITIONS_LABEL.daily.built label (built before definitions came from S3, or its config could not be read); definitions not checked"
else
	DEFS_FRESHNESS=$(definitions_freshness "${CLAMAV_DEFINITIONS_BUCKET:-s3-scanner-clamav-definitions-${ACCOUNT_ID}}" \
		"${CLAMAV_DEFINITIONS_PREFIX:-clamav}" "${DEFS_VERSIONS[@]}") ||
		fail "staging's image carries ClamAV definitions not known to be current: $DEFS_FRESHNESS" \
			"rebuild staging; if that build fails on its definitions too, check the job s3-scanner-prod-clamav-definitions and its alarms"
	log "definitions: daily.cvd built $DEFS_BUILT; $DEFS_FRESHNESS"
fi

require_matching_inputs() {
	[ "$INPUT_CHECK" = match ] && return
	if [ "$ALLOW_MISMATCH" = true ]; then
		warn "image-input check: $INPUT_CHECK ($INPUT_DETAIL); promoting anyway because PROMOTE_ALLOW_INPUT_MISMATCH=true"
		return
	fi
	fail "staging's image may not hold this commit's code: $INPUT_CHECK ($INPUT_DETAIL). Production keeps the image it runs." "$1"
}

# --- Decide ---------------------------------------------------------------------------------------------------------
target_digest() {
	aws ecr describe-images --repository-name "$ECR_REPOSITORY" --image-ids imageTag="$TARGET_TAG" \
		--query 'imageDetails[0].imageDigest' --output text 2>"$WORK_DIR/describe.err" && return 0
	grep -q ImageNotFoundException "$WORK_DIR/describe.err" && return 0
	cat "$WORK_DIR/describe.err" >&2
	return 1
}

EXISTING_DIGEST=$(target_digest) || fail "could not look up ${TARGET_TAG} in ${ECR_REPOSITORY}"

if [ "$EXISTING_DIGEST" = "$SOURCE_DIGEST" ]; then
	require_matching_inputs "release what staging runs, or deploy this commit's code to staging, then re-run this step; until then prod's ClamAV definitions stay as they are. To deploy staging's image anyway, set PROMOTE_ALLOW_INPUT_MISMATCH=true"
	RESULT="tag already on staging's image, nothing to change"
elif [ -n "$EXISTING_DIGEST" ]; then
	fail "${TARGET_TAG} already points at ${EXISTING_DIGEST}, but staging runs ${SOURCE_DIGEST}. Not overwriting it." \
		"if ${EXISTING_DIGEST} is a newer build, deploy it to staging, check staging, then re-run this step; otherwise find out what pushed ${TARGET_TAG}"
else
	require_matching_inputs "deploy this code to staging first, then re-run this step; to promote staging's image anyway, set PROMOTE_ALLOW_INPUT_MISMATCH=true"
	if $DRY_RUN; then
		RESULT="would add ${TARGET_TAG} to ${SOURCE_DIGEST} (dry run)"
	else
		if ! aws ecr put-image --repository-name "$ECR_REPOSITORY" --image-tag "$TARGET_TAG" \
			--image-manifest "file://$WORK_DIR/manifest.json" --image-manifest-media-type "$MEDIA_TYPE" \
			--image-digest "$SOURCE_DIGEST" --output json >/dev/null 2>"$WORK_DIR/put.err"; then
			# ImageAlreadyExistsException: the same tag and manifest are already there (a concurrent run).
			grep -q ImageAlreadyExistsException "$WORK_DIR/put.err" || {
				cat "$WORK_DIR/put.err" >&2
				fail "put-image failed"
			}
		fi
		AFTER=$(target_digest) || fail "could not re-read ${TARGET_TAG} after tagging"
		[ "$AFTER" = "$SOURCE_DIGEST" ] || fail "${TARGET_TAG} points at '${AFTER}' after tagging, expected ${SOURCE_DIGEST}"
		RESULT="added ${TARGET_TAG} to ${SOURCE_DIGEST}"
	fi
fi

IMAGE_REF="${REPO_URI}@${SOURCE_DIGEST}"
if ! $DRY_RUN; then
	printf '%s\n' "$IMAGE_REF" >"$IMAGE_REF_FILE"
fi

log "---"
log "source digest: $SOURCE_DIGEST${SOURCE_COMMIT:+ (built from $SOURCE_COMMIT)}"
log "target tag:    $TARGET_TAG"
log "result:        $RESULT"
log "prod deploys:  $IMAGE_REF"
