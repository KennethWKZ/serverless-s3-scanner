#!/bin/bash -e

AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query "Account" --output text)
AWS_REGION=${AWS_REGION:-$(aws configure get region)}
AWS_ECR_URL=${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com
IMAGE_NAME=${ECR_REPOSITORY:-s3-scanner}
ECR_REPO_URL=${AWS_ECR_URL}/${IMAGE_NAME}
# The tag serverless.mjs asks for says aarch64; macOS calls the same architecture arm64.
ARCH=$(uname -m | sed 's/^arm64$/aarch64/')
NODE_VERSION=${1:-$(cat .node-version)}
NODEJS_TAG=nodejs${NODE_VERSION}
VERSION_TAG=$(pnpm --silent run version)
DOCKER_IMAGE_TAG=${ARCH}-${NODEJS_TAG}-${VERSION_TAG}

export DOCKER_BUILDKIT=1

echo ${AWS_ACCOUNT_ID}
echo ${AWS_REGION}
echo ${ARCH}
echo ${DOCKER_IMAGE_TAG}

# The ClamAV definitions baked into the image, from S3 (fails on a missing, incomplete or stale set).
./scripts/fetch-definitions.sh
# shellcheck source=/dev/null
. .definitions/versions

aws ecr get-login-password --region ${AWS_REGION} | docker login --username AWS --password-stdin "${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"

docker build \
    --target builder \
    --cache-from "${ECR_REPO_URL}:builder-${ARCH}-${NODEJS_TAG}-latest" \
    -t "${ECR_REPO_URL}:builder-${DOCKER_IMAGE_TAG}" \
    -f "src/Dockerfile.${NODEJS_TAG}" \
    --build-arg BUILDKIT_INLINE_CACHE=1 .
docker tag ${ECR_REPO_URL}:builder-${DOCKER_IMAGE_TAG} ${ECR_REPO_URL}:builder-${ARCH}-${NODEJS_TAG}-latest

# The commit label lets scripts/promote-image.sh check that the image prod gets holds the code being released; the
# clamav labels say which signatures it carries.
docker build \
    --cache-from "${ECR_REPO_URL}:builder-${ARCH}-${NODEJS_TAG}-latest" \
    --cache-from "${ECR_REPO_URL}:${ARCH}-${NODEJS_TAG}-latest" \
    --label "org.opencontainers.image.revision=$(git rev-parse HEAD)" \
    --label "s3-scanner.clamav.main=${CLAMAV_MAIN}" \
    --label "s3-scanner.clamav.daily=${CLAMAV_DAILY}" \
    --label "s3-scanner.clamav.daily.built=${CLAMAV_DAILY_BUILT_AT}" \
    --label "s3-scanner.clamav.bytecode=${CLAMAV_BYTECODE}" \
    -t "${ECR_REPO_URL}:${DOCKER_IMAGE_TAG}" \
    -f "src/Dockerfile.${NODEJS_TAG}" \
    --build-arg BUILDKIT_INLINE_CACHE=1 .
docker tag ${ECR_REPO_URL}:${DOCKER_IMAGE_TAG} ${ECR_REPO_URL}:${ARCH}-${NODEJS_TAG}-latest

docker push ${ECR_REPO_URL}:builder-${DOCKER_IMAGE_TAG}
docker push ${ECR_REPO_URL}:builder-${ARCH}-${NODEJS_TAG}-latest
docker push ${ECR_REPO_URL}:${DOCKER_IMAGE_TAG}
docker push ${ECR_REPO_URL}:${ARCH}-${NODEJS_TAG}-latest
