#!/usr/bin/env bash
# Publish the installer: push to GitHub and copy it to R2 as https://dl.hostomega.com/n8n.sh
# Needs secrets/r2.env (R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, R2_ENDPOINT, R2_BUCKET, R2_PUBLIC_URL).
set -euo pipefail
cd "$(dirname "$0")"
bash -n n8n-cpanel.sh
set -a; . secrets/r2.env; set +a
git push
curl -fsS -o /dev/null --aws-sigv4 "aws:amz:auto:s3" --user "$R2_ACCESS_KEY_ID:$R2_SECRET_ACCESS_KEY" \
  -H "x-amz-content-sha256: UNSIGNED-PAYLOAD" -H "Content-Type: text/plain; charset=utf-8" -H "Cache-Control: no-cache" \
  -T n8n-cpanel.sh "$R2_ENDPOINT/$R2_BUCKET/n8n.sh"
want=$(shasum -a 256 n8n-cpanel.sh | cut -c1-64)
got=$(curl -fsSL "$R2_PUBLIC_URL/n8n.sh" | shasum -a 256 | cut -c1-64)
[ "$want" = "$got" ] && echo "Published: $R2_PUBLIC_URL/n8n.sh ($want)" || { echo "public copy differs"; exit 1; }
