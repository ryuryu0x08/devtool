#!/bin/bash
# Puts the tested build in the S3 bucket the app updates from: the zip under its commit, then
# latest.json naming it (last, so the app never sees a manifest for a zip not there yet).
# Needs AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY (the repository's secrets), S3_ENDPOINT, S3_BUCKET.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${AWS_ACCESS_KEY_ID:?set the QB_S3_ACCESS_KEY secret}" "${AWS_SECRET_ACCESS_KEY:?set the QB_S3_SECRET_KEY secret}"
: "${S3_ENDPOINT:?}" "${S3_BUCKET:?}"
s3() { aws --endpoint-url "$S3_ENDPOINT" "$@"; }

SHA="$(git rev-parse HEAD)"
ZIP="QuotaBar-$SHA.zip"
BUILT="$(/usr/libexec/PlistBuddy -c 'Print :QBBuilt' build/QuotaBar.app/Contents/Info.plist)"
SUM="$(shasum -a 256 build/QuotaBar.zip | cut -d' ' -f1)"
SUBJECT="$(git log -1 --format=%s -- .)"

s3 s3api head-bucket --bucket "$S3_BUCKET" 2>/dev/null || s3 s3api create-bucket --bucket "$S3_BUCKET"
# The app reads without a key: anyone may get the objects (not list or write them).
POLICY='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":"*","Action":["s3:GetObject"],"Resource":["arn:aws:s3:::'"$S3_BUCKET"'/*"]}]}'
s3 s3api put-bucket-policy --bucket "$S3_BUCKET" --policy "$POLICY" || echo "bucket policy not set (the server may not take one): allow anonymous reads of $S3_BUCKET there"

s3 s3 cp build/QuotaBar.zip "s3://$S3_BUCKET/$ZIP" --content-type application/zip
python3 - "$SHA" "$BUILT" "$SUBJECT" "$ZIP" "$SUM" > build/latest.json <<'PY'
import json, sys
c, b, s, z, h = sys.argv[1:]
print(json.dumps({"commit": c, "built": b, "subject": s, "zip": z, "sha256": h}, ensure_ascii=False))
PY
s3 s3 cp build/latest.json "s3://$S3_BUCKET/latest.json" --content-type application/json --cache-control no-cache
cat build/latest.json
# Readable without a key, as the app reads it.
curl -fsS -m 20 "$S3_ENDPOINT/$S3_BUCKET/latest.json" >/dev/null || echo "::warning::$S3_ENDPOINT/$S3_BUCKET/latest.json is not readable without a key: the app can't update from it"
