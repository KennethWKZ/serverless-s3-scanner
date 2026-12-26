#!/bin/bash -e

# Builds the scanner image for local runs (pnpm test:upload). The ClamAV definitions come from the
# definitions bucket in S3, so it needs your AWS login.

NODE_VERSION=${1:-$(cat .node-version)}
NODEJS_TAG=nodejs${NODE_VERSION}
DOCKER_IMAGE_TAG=local-${NODEJS_TAG}

export DOCKER_BUILDKIT=1

echo "s3-scanner:${DOCKER_IMAGE_TAG}"

pnpm build
./scripts/fetch-definitions.sh

docker build \
    --platform linux/arm64 \
    -t "s3-scanner:${DOCKER_IMAGE_TAG}" \
    -f "src/Dockerfile.${NODEJS_TAG}" .
