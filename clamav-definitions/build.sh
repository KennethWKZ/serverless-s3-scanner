#!/usr/bin/env bash
# Builds the definitions job's Lambda zip (.build-definitions/clamav-definitions.zip): handler.py plus cvdupdate and its
# dependencies, as hash-pinned wheels for Lambda's Python 3.13 on arm64. Any Python 3 with venv can run it.
set -euo pipefail

cd "$(dirname "$0")/.."
OUT=.build-definitions
PACKAGE="$OUT/package"

rm -rf "$OUT"
mkdir -p "$PACKAGE"
VENV=$(mktemp -d)
trap 'rm -rf "$VENV"' EXIT

python3 -m venv "$VENV"
"$VENV/bin/pip" install --quiet --disable-pip-version-check --no-cache-dir \
	--require-hashes --no-deps --only-binary=:all: \
	--platform manylinux_2_28_aarch64 --platform manylinux2014_aarch64 --implementation cp --python-version 3.13 \
	--target "$PACKAGE" -r clamav-definitions/requirements.txt
rm -rf "${PACKAGE:?}/bin"
cp clamav-definitions/handler.py "$PACKAGE/"

(cd "$PACKAGE" && python3 -m zipfile -c ../clamav-definitions.zip ./*)
rm -rf "$PACKAGE"
echo "Built $OUT/clamav-definitions.zip ($(du -h "$OUT/clamav-definitions.zip" | cut -f1))"
