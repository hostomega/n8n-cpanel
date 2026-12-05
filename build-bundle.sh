#!/usr/bin/env bash
# Build a ready-to-run n8n bundle for CloudLinux/cPanel (glibc 2.34, x86_64) and upload it to R2.
# The build happens in an AlmaLinux 9 x86_64 container, so native modules link against the same
# glibc as the cPanel servers. Runs on:
#   - a Linux build server as root (work dir /root/n8n-build, credentials in r2.env there)
#   - a Mac with podman (work dir ./build next to this script, credentials in ./secrets/r2.env).
#     On Apple Silicon the container is emulated, so the build is slower.
#
# Usage:
#   bash build-bundle.sh [n8n version or dist-tag, default: stable]
#   NO_UPLOAD=1 bash build-bundle.sh ...     build only, keep the files in the out/ folder
#
# Uploads to the bucket:
#   bundles/n8n-<version>-node<major>-linux-x64-glibc2.34.tar.gz (+ .sha256)
#   python/task-runner-python-<version>.tar.gz   (source of n8n's Python runner)
#   versions/<version>.json, and latest.json when building the "stable" tag
set -euo pipefail
SPEC="${1:-stable}"
HERE="$(cd "$(dirname "$0")" && pwd)"
IMAGE=docker.io/library/almalinux:9
if [ "$(uname -s)" = Darwin ]; then
  WORK="$HERE/build"; R2_ENV="$HERE/secrets/r2.env"; VOL_OPT=""
  command -v podman >/dev/null || { echo "install podman first: brew install podman && podman machine init && podman machine start"; exit 1; }
  podman info >/dev/null 2>&1 || podman machine start
else
  WORK=/root/n8n-build; R2_ENV="$WORK/r2.env"; VOL_OPT=":Z"
  command -v podman >/dev/null || { apt-get update -qq && apt-get install -y -qq podman >/dev/null; }
fi
[ "${NO_UPLOAD:-0}" = 1 ] || . "$R2_ENV"

VERSION=$(curl -fsSL "https://registry.npmjs.org/n8n/$SPEC" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p' | head -1)
[ -n "$VERSION" ] || { echo "cannot resolve n8n@$SPEC"; exit 1; }
NODE_MAJOR=$(curl -fsSL "https://registry.npmjs.org/n8n/$VERSION" | grep -oE '"node":"[^"]*"' | grep -oE '[0-9]+' | head -1)
NODE_MAJOR=${NODE_MAJOR:-24}
NAME="n8n-$VERSION-node$NODE_MAJOR-linux-x64-glibc2.34"
echo "Building $NAME"

OUT="$WORK/out"; mkdir -p "$OUT"
podman run --rm --platform linux/amd64 -v "$OUT:/out$VOL_OPT" -e VERSION="$VERSION" -e NODE_MAJOR="$NODE_MAJOR" -e NAME="$NAME" "$IMAGE" bash -euo pipefail -c '
  dnf install -y -q gcc-c++ make python3 tar gzip xz findutils >/dev/null
  NODE_URL=$(curl -fsSL https://nodejs.org/dist/index.json | grep -oE "\"version\":\"v$NODE_MAJOR\.[0-9]+\.[0-9]+\"" | head -1 | cut -d\" -f4)
  curl -fsSL "https://nodejs.org/dist/$NODE_URL/node-$NODE_URL-linux-x64.tar.xz" | tar -xJ -C /opt
  export PATH=/opt/node-$NODE_URL-linux-x64/bin:$PATH
  echo "node $(node -v), glibc $(ldd --version | head -1 | grep -oE "[0-9.]+$")"
  mkdir -p /build/n8n && cd /build/n8n
  printf "{ \"name\": \"n8n-cpanel\", \"private\": true, \"dependencies\": { \"n8n\": \"%s\" } }\n" "$VERSION" > package.json
  npm install --omit=dev --no-audit --no-fund --loglevel=error
  # smaller bundle: drop caches and source maps that n8n does not need at runtime
  find node_modules -name "*.map" -type f -delete
  rm -rf node_modules/.cache
  node -e "console.log(\"n8n\", require(\"./node_modules/n8n/package.json\").version)"
  printf "%s\n" "$NODE_MAJOR" > .node-major
  tar -C /build -czf "/out/$NAME.tar.gz" n8n
  sha256sum "/out/$NAME.tar.gz" | cut -d" " -f1 > "/out/$NAME.tar.gz.sha256"
'
ls -la "$OUT/$NAME.tar.gz"

if [ "${NO_UPLOAD:-0}" = 1 ]; then put() { echo "  (NO_UPLOAD) would upload $2"; }; R2_PUBLIC_URL="${R2_PUBLIC_URL:-https://dl.hostomega.com}"; else
put() { # put <local file> <key> <content-type>
  curl -fsS -o /dev/null --aws-sigv4 "aws:amz:auto:s3" --user "$R2_ACCESS_KEY_ID:$R2_SECRET_ACCESS_KEY" \
    -H "x-amz-content-sha256: UNSIGNED-PAYLOAD" -H "Content-Type: $3" -T "$1" "$R2_ENDPOINT/$R2_BUCKET/$2"
}
fi
put "$OUT/$NAME.tar.gz" "bundles/$NAME.tar.gz" application/gzip

# Python runner for the Code node: it is in the n8n repository, not in the npm package.
# The installer builds a venv for it on the server. Missing it only disables Python, so do not fail.
PYT="$OUT/task-runner-python-$VERSION.tar.gz"; PYS=$(mktemp -d)
TAR_WILD=""; tar --version 2>/dev/null | grep -q GNU && TAR_WILD="--wildcards"   # bsdtar (macOS) matches patterns by default
if curl -fsSL "https://codeload.github.com/n8n-io/n8n/tar.gz/refs/tags/n8n@$VERSION" |
     tar -xz -C "$PYS" --strip-components=3 $TAR_WILD \
       '*/packages/@n8n/task-runner-python/src' '*/packages/@n8n/task-runner-python/pyproject.toml' &&
   [ -f "$PYS/task-runner-python/src/main.py" ]; then
  COPYFILE_DISABLE=1 tar -C "$PYS" -czf "$PYT" task-runner-python
  put "$PYT" "python/task-runner-python-$VERSION.tar.gz" application/gzip
  echo "Python runner packaged for $VERSION"
else
  echo "WARNING: could not fetch the Python runner source for $VERSION (Python Code nodes will be off)"
fi
rm -rf "$PYS"
put "$OUT/$NAME.tar.gz.sha256" "bundles/$NAME.tar.gz.sha256" text/plain
SHA=$(cat "$OUT/$NAME.tar.gz.sha256")
printf '{ "version": "%s", "node_major": %s, "url": "%s/bundles/%s.tar.gz", "sha256": "%s" }\n' \
  "$VERSION" "$NODE_MAJOR" "$R2_PUBLIC_URL" "$NAME" "$SHA" > "$OUT/$VERSION.json"
put "$OUT/$VERSION.json" "versions/$VERSION.json" application/json
[ "$SPEC" = stable ] && put "$OUT/$VERSION.json" "latest.json" application/json
if [ "${NO_UPLOAD:-0}" = 1 ]; then echo "Built (not uploaded): $OUT/$NAME.tar.gz"; else echo "Uploaded: $R2_PUBLIC_URL/bundles/$NAME.tar.gz"; fi
cat "$OUT/$VERSION.json"
# keep only the newest 3 local builds
ls -1t "$OUT"/*.tar.gz 2>/dev/null | tail -n +4 | while read -r f; do rm -f "$f" "$f.sha256"; done
