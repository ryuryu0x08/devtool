#!/bin/bash
# Puts the tested build in the S3 bucket the app updates from: the zip under its commit, then
# latest.json naming it (last, so the app never sees a manifest for a zip not there yet).
# Needs AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY (the repository's secrets), S3_ENDPOINT, S3_BUCKET.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${AWS_ACCESS_KEY_ID:?set the QB_S3_ACCESS_KEY secret}" "${AWS_SECRET_ACCESS_KEY:?set the QB_S3_SECRET_KEY secret}"
: "${S3_ENDPOINT:?}" "${S3_BUCKET:?}"
s3() { aws --endpoint-url "$S3_ENDPOINT" "$@"; }
# One plain PUT per file (the CLI's `s3 cp` gives up on this server: "failure to meet throughput
# minimum"), tried again a few times.
put() {
  for wait in 2 5 10 0; do
    s3 s3api put-object --bucket "$S3_BUCKET" --key "$1" --body "$2" --content-type "$3" ${4:+--cache-control "$4"} >/dev/null && return 0
    [ "$wait" = 0 ] && return 1
    sleep "$wait"
  done
}

SHA="$(git rev-parse HEAD)"
ZIP="QuotaBar-$SHA.zip"
BUILT="$(/usr/libexec/PlistBuddy -c 'Print :QBBuilt' build/QuotaBar.app/Contents/Info.plist)"
SUM="$(shasum -a 256 build/QuotaBar.zip | cut -d' ' -f1)"
SUBJECT="$(git log -1 --format=%s -- .)"

s3 s3api head-bucket --bucket "$S3_BUCKET" 2>/dev/null || s3 s3api create-bucket --bucket "$S3_BUCKET"
# The app reads without a key: anyone may get the objects (not list or write them).
POLICY='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":"*","Action":["s3:GetObject"],"Resource":["arn:aws:s3:::'"$S3_BUCKET"'/*"]}]}'
s3 s3api put-bucket-policy --bucket "$S3_BUCKET" --policy "$POLICY" && echo "bucket policy set: anyone may get objects" || echo "bucket policy not set (the server may not take one): allow anonymous reads of $S3_BUCKET there"

put "$ZIP" build/QuotaBar.zip application/zip
# The zip must be there, whole, and readable as the app reads it (no key) before latest.json names it.
SIZE="$(stat -f%z build/QuotaBar.zip)"
echo "zip: $SIZE bytes; stored: $(s3 s3api head-object --bucket "$S3_BUCKET" --key "$ZIP" --query ContentLength --output text 2>&1)"
for wait in 2 5 10 0; do
  code="$(curl -sS -m 60 -o build/check.zip -w '%{http_code}' "$S3_ENDPOINT/$S3_BUCKET/$ZIP" || true)"
  got="$( [ -f build/check.zip ] && shasum -a 256 build/check.zip | cut -d' ' -f1 )"
  echo "zip without a key: HTTP $code"
  [ "$code" = 200 ] && [ "$got" = "$SUM" ] && break
  [ "$wait" = 0 ] && { echo "::error::$S3_ENDPOINT/$S3_BUCKET/$ZIP is not readable whole without a key (HTTP $code); latest.json left as it was"; exit 1; }
  sleep "$wait"
  put "$ZIP" build/QuotaBar.zip application/zip || true
done
python3 - "$SHA" "$BUILT" "$SUBJECT" "$ZIP" "$SUM" > build/latest.json <<'PY'
import json, sys
c, b, s, z, h = sys.argv[1:]
print(json.dumps({"commit": c, "built": b, "subject": s, "zip": z, "sha256": h}, ensure_ascii=False))
PY
put latest.json build/latest.json application/json no-cache
cat build/latest.json
# Readable without a key, as the app reads it.
code="$(curl -sS -m 20 -o /dev/null -w '%{http_code}' "$S3_ENDPOINT/$S3_BUCKET/latest.json" || true)"
echo "latest.json without a key: HTTP $code"
[ "$code" = 200 ] || echo "::warning::$S3_ENDPOINT/$S3_BUCKET/latest.json is not readable without a key: the app can't update from it"
