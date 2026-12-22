#!/bin/bash

source "$(dirname -- "${BASH_SOURCE[0]}")/base-test.sh"
source "$ROOT/Packaging/identity.conf"

require_command python3

PUBLISHER="$ROOT/scripts/publish-channels"
[[ -f $PUBLISHER ]] || fail "publish-channels exists"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

BUCKET_DIR="$WORK/bucket"
# Everything the publisher owns lives under the stream path; the bucket root
# holds the MX Mac feeds, which it must never touch.
STREAM_DIR="$BUCKET_DIR/$INSTALLER_STREAM_PATH"
BIN_DIR="$WORK/bin"
CALLS="$WORK/calls.log"
mkdir -p "$BUCKET_DIR" "$BIN_DIR"
: >"$CALLS"

# A bucket-backed aws shim: object keys become paths, so a test can assert both
# what was written and which flags were used.
cat >"$BIN_DIR/aws" <<'SHIM'
#!/bin/bash
printf 'aws %s\n' "$*" >>"$CALLS"
bucket_root=$BUCKET_DIR
if [[ $1 == "s3api" && $2 == "head-object" ]]; then
  key=""
  while (( $# > 0 )); do
    [[ $1 == "--key" ]] && key=$2
    shift
  done
  [[ -f $bucket_root/$key ]] || exit 254
  wc -c <"$bucket_root/$key" | tr -d ' '
  exit 0
fi
if [[ $1 == "s3" && $2 == "cp" ]]; then
  source_path=$3
  destination=$4
  key=${destination#s3://*/}
  mkdir -p "$bucket_root/$(dirname "$key")"
  cp "$source_path" "$bucket_root/$key"
  exit 0
fi
if [[ $1 == "s3" && $2 == "ls" ]]; then
  prefix=${3#s3://*/}
  ( cd "$bucket_root" && find "${prefix:-.}" -type f 2>/dev/null | sed -e "s|^\./||" -e "s|//*|/|g" ) | while read -r rel; do
    printf "2026-09-05 00:00:00 %10d %s\n" "$(wc -c <"$bucket_root/$rel" | tr -d " ")" "$rel"
  done
  exit 0
fi
if [[ $1 == "s3api" && $2 == "get-object-lock-configuration" ]]; then
  if [[ -f $BUCKET_LOCKED ]]; then
    echo '{"ObjectLockConfiguration":{"ObjectLockEnabled":"Enabled"}}'
    exit 0
  fi
  echo "An error occurred (ObjectLockConfigurationNotFoundError) when calling the GetObjectLockConfiguration operation" >&2
  exit 1
fi
if [[ $1 == "s3" && $2 == "rm" ]]; then
  prefix=${3#s3://*/}
  if [[ -f $BUCKET_LOCKED && $prefix == releases/* ]]; then
    echo "delete failed: s3://x/$prefix An error occurred (ObjectLockedByBucketPolicy) when calling the DeleteObject operation: The object is locked by the bucket policy." >&2
    exit 1
  fi
  rm -rf "${bucket_root:?}/${prefix%/}"
  exit 0
fi
exit 0
SHIM

# curl serves the same fake bucket, so a publish is verified back through the
# public path exactly as it would be in production.
cat >"$BIN_DIR/curl" <<'SHIM'
#!/bin/bash
printf 'curl %s\n' "$*" >>"$CALLS"
output=""
head_only=0
write_out=""
url=""
while (( $# > 0 )); do
  case $1 in
    -o) output=$2; shift 2 ;;
    -w) write_out=$2; shift 2 ;;
    -H) shift 2 ;;
    -fsSLI) head_only=1; shift ;;
    -fsSL) shift ;;
    http*) url=$1; shift ;;
    *) shift ;;
  esac
done
path=${url#*://*/}
file=$BUCKET_DIR/$path
if [[ -n ${CURL_TRUNCATED:-} && $path == *$CURL_TRUNCATED && -f $file ]]; then
  # A 200 whose body is cut short, as on a reset connection.
  [[ -n $output ]] && head -c 100 "$file" >"$output"
  [[ -n $write_out ]] && printf '200'
  exit 18
fi
if [[ -n ${CURL_UNAVAILABLE:-} && $path == *$CURL_UNAVAILABLE ]]; then
  [[ -n $write_out ]] && printf '503'
  exit 22
fi
if [[ ! -f $file ]]; then
  [[ -n $write_out ]] && printf '404'
  exit 22
fi
if (( head_only )); then
  printf 'HTTP/2 200\r\ncontent-length: %s\r\n\r\n' "$(wc -c <"$file" | tr -d ' ')"
  exit 0
fi
if [[ -n $output ]]; then
  cp "$file" "$output"
else
  cat "$file"
fi
[[ -n $write_out ]] && printf '200'
exit 0
SHIM

cat >"$BIN_DIR/codesign" <<'SHIM'
#!/bin/bash
printf 'codesign %s\n' "$*" >>"$CALLS"
[[ -f $CODESIGN_FAILS ]] && exit 1
exit 0
SHIM

# ditto -x -k ZIP DEST, portably.
cat >"$BIN_DIR/ditto" <<'SHIM'
#!/bin/bash
printf 'ditto %s\n' "$*" >>"$CALLS"
[[ $1 == -x && $2 == -k ]] || exit 64
python3 - "$3" "$4" <<'PY'
import os, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as archive:
    for entry in archive.infolist():
        path = archive.extract(entry, sys.argv[2])
        mode = entry.external_attr >> 16
        if mode:
            os.chmod(path, mode & 0o7777)
PY
SHIM

cat >"$BIN_DIR/xcrun" <<'SHIM'
#!/bin/bash
printf 'xcrun %s\n' "$*" >>"$CALLS"
if [[ $1 == "stapler" ]]; then
  [[ -f $STAPLE_FAILS ]] && exit 1
  exit 0
fi
exit 0
SHIM

# The publisher is a macOS tool and digests with shasum. Provide it where only
# coreutils is present, so this stays runnable on the Linux test hosts.
if ! command -v shasum >/dev/null; then
  require_command sha256sum
  cat >"$BIN_DIR/shasum" <<'SHIM'
#!/bin/bash
[[ ${1:-} == -a && ${2:-} == 256 ]] || exit 64
shift 2
exec sha256sum -- "$@"
SHIM
fi

chmod +x "$BIN_DIR"/*
export PATH="$BIN_DIR:$PATH"
export BUCKET_DIR CALLS
export STAPLE_FAILS="$WORK/staple-fails"
export CODESIGN_FAILS="$WORK/codesign-fails"
export BUCKET_LOCKED="$WORK/bucket-locked"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test
export AURORA_R2_BUCKET=test-bucket
export AURORA_R2_ENDPOINT=https://example.r2.cloudflarestorage.com
export AURORA_PUBLIC_BASE=https://downloads.example.test
export AURORA_TRUST_ROOT="$WORK/trust-root.pub"
export AURORA_CATALOG_SIGNING_TOOL="$BIN_DIR/signing-tool"

# A stand-in for the Ed25519 tool: a signature is the catalog digest, which is
# enough to prove the publisher refuses content whose signature does not match.
cat >"$BIN_DIR/signing-tool" <<'SHIM'
#!/bin/bash
if [[ $1 == "verify" ]]; then
  expected=$(shasum -a 256 "$3" | cut -d' ' -f1)
  actual=$(cat "$4")
  [[ $expected == "$actual" ]] || exit 1
  echo "catalog_signature=passed"
  exit 0
fi
exit 64
SHIM
chmod +x "$BIN_DIR/signing-tool"
printf 'trust root' >"$AURORA_TRUST_ROOT"

sign_catalog() {
  # 64 hexadecimal characters, which is also the 64 bytes the envelope
  # builder requires.
  shasum -a 256 "$1" | cut -d' ' -f1 | tr -d '\n' >"$2"
}

# Every supported Mac, as a real catalog lists them.
write_catalog() {
  local output=$1 sequence=$2 payload_url=$3 payload_size=$4
  python3 - "$output" "$sequence" "$payload_url" "$payload_size" "$ROOT/scripts/supported-models.json" <<'PY'
import json
import sys

output, sequence, payload_url, payload_size, manifest = sys.argv[1:6]
catalog = {
    "schemaVersion": 5,
    "sequence": int(sequence),
    "issuedAt": "2026-09-04T00:00:00Z",
    "models": [
        {
            "deviceIdentifier": identifier,
            "status": "enabled",
            "payloadArtifact": {
                "sourceURL": payload_url,
                "fileName": "payload.zip",
                "sizeBytes": int(payload_size),
            },
        }
        for identifier in json.load(open(manifest))["supported"]
    ],
}
with open(output, "w", encoding="utf-8") as stream:
    json.dump(catalog, stream, indent=2)
PY
}

# publish_candidate TAG SEQUENCE URL SIZE [CHANNELS] [FILE]
# Stages one signed catalog per channel, each declaring its channel, as
# catalog.<channel>.signed.json: a set bound for stable and rc by default.
# FILE stages a single channel's catalog under that name instead, and the
# channel "undeclared" stages catalog.signed.json with no channel at all, as
# catalogs from before the channel field were.
publish_candidate() {
  local tag=$1 sequence=$2 payload_url=$3 payload_size=$4 channels=${5:-stable rc} file=${6:-}
  local channel catalog signature name
  mkdir -p "$STREAM_DIR/releases/$tag"
  for channel in $channels; do
    catalog="$WORK/$tag.$channel.catalog" signature="$WORK/$tag.$channel.sig"
    write_catalog "$catalog" "$sequence" "$payload_url" "$payload_size"
    name=${file:-catalog.$channel.signed.json}
    if [[ $channel == "undeclared" ]]; then
      name=${file:-catalog.signed.json}
    else
      python3 - "$catalog" "$channel" <<'PYCHANNEL'
import json, sys
from pathlib import Path
p = Path(sys.argv[1]); value = json.loads(p.read_text()); value['channel'] = sys.argv[2]
p.write_text(json.dumps(value))
PYCHANNEL
    fi
    sign_catalog "$catalog" "$signature"
    "$PUBLISHER" envelope --catalog "$catalog" --signature "$signature" \
      --output "$STREAM_DIR/releases/$tag/$name" >/dev/null
  done
}

stage_payload() {
  local tag=$1 size=$2
  mkdir -p "$STREAM_DIR/releases/$tag"
  head -c "$size" /dev/zero >"$STREAM_DIR/releases/$tag/payload.zip"
}

BASE="https://downloads.example.test/$INSTALLER_STREAM_PATH"

# The MX Mac feeds at the bucket root, as live today: a channel, its release
# set and the MX installer download. Nothing below may change them.
mx_tag=os-v4.0.4-mac.1.20260924-rc
# The stream path is "installer", so excluding its whole subtree would
# also exclude both MX installer directories. Snapshot the four roots we seed.
mx_dirs=(
  "$BUCKET_DIR/channels/stable" "$BUCKET_DIR/releases/$mx_tag"
  "$BUCKET_DIR/installer/stable" "$BUCKET_DIR/installer/2.0.10"
)
mkdir -p "${mx_dirs[@]}"
printf 'mx stable catalog' >"$BUCKET_DIR/channels/stable/catalog.signed.json"
printf '{"schema_version":1,"channel":"stable","os_tag":"%s"}\n' "$mx_tag" >"$BUCKET_DIR/channels/stable/channel.json"
head -c 64 /dev/zero >"$BUCKET_DIR/releases/$mx_tag/payload.zip"
printf '{"version":"2.0.10"}\n' >"$BUCKET_DIR/installer/stable/installer.json"
head -c 64 /dev/zero >"$BUCKET_DIR/installer/2.0.10/$INSTALLER_FILE_STEM-2.0.10.pkg"

# Include names and contents. A failed pipeline must never compare two empty strings.
object_digest() {
  local -n result=$1
  shift
  local line
  line=$(
    set -o pipefail
    find "$@" -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256
  ) || fail "hash every protected object"
  result=${line%% *}
  [[ $result =~ ^[0-9a-f]{64}$ ]] || fail "object snapshot has a SHA-256 digest"
}

# Exercise stdin and multiple operands. Only the first file changes.
declare before after MX_ROOT_DIGEST
printf a >"$WORK/first object"
printf b >"$WORK/last object"
object_digest before "$WORK/first object" "$WORK/last object"
printf c >"$WORK/first object"
object_digest after "$WORK/first object" "$WORK/last object"
[[ $before != "$after" ]] || fail "a changed first object changes the snapshot"

object_digest MX_ROOT_DIGEST "${mx_dirs[@]}"

# --- the envelope carries the catalog and its signature together ------------
stage_payload "os-v4.0.2-mac.1.20260902" 128
publish_candidate "os-v4.0.2-mac.1.20260902" 100 "$BASE/releases/os-v4.0.2-mac.1.20260902/payload.zip" 128
[[ -f $STREAM_DIR/releases/os-v4.0.2-mac.1.20260902/catalog.stable.signed.json ]] ||
  fail "envelope is written"
python3 -c '
import base64, json, sys
d = json.load(open(sys.argv[1]))
assert set(d) == {"schema_version", "catalog", "signature"}, d.keys()
assert d["schema_version"] == 1
json.loads(base64.b64decode(d["catalog"]))
' "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260902/catalog.stable.signed.json" ||
  fail "envelope decodes to a catalog and a signature"
pass "an envelope holds the catalog and its signature in one object"

# --- a catalog that offers Macs offers every supported Mac -------------------
refused_envelope() {
  local name=$1 edit=$2 expected=$3
  write_catalog "$WORK/$name.catalog" 100 "$BASE/releases/x/payload.zip" 128
  python3 -c "
import json, sys
path = sys.argv[1]
catalog = json.load(open(path))
models = catalog['models']
$edit
json.dump(catalog, open(path, 'w'))
" "$WORK/$name.catalog" || fail "$name catalog is written"
  sign_catalog "$WORK/$name.catalog" "$WORK/$name.sig"
  if "$PUBLISHER" envelope --catalog "$WORK/$name.catalog" --signature "$WORK/$name.sig" \
    --output "$WORK/$name.envelope" >"$WORK/$name.log" 2>&1; then
    fail "envelope refuses a catalog with $name"
  fi
  grep -q -- "$expected" "$WORK/$name.log" || fail "the $name refusal says $expected" "$(cat "$WORK/$name.log")"
  [[ ! -e $WORK/$name.envelope ]] || fail "no envelope is written for a catalog with $name"
}
refused_envelope "a-missing-m3-mac" "catalog['models'] = [m for m in models if m['deviceIdentifier'] != 'apple,j613']" "missing apple,j613"
refused_envelope "a-disabled-m3-mac" "next(m for m in models if m['deviceIdentifier'] == 'apple,j516m')['status'] = 'disabled'" "apple,j516m is listed but disabled"
refused_envelope "a-missing-neo" "catalog['models'] = [m for m in models if m['deviceIdentifier'] != 'apple,j700']" "missing apple,j700"
refused_envelope "only-m1-and-m2" "catalog['models'] = models[:23]" "missing apple,j433"
refused_envelope "a-missing-m3-ultra" "catalog['models'] = [m for m in models if m['deviceIdentifier'] != 'apple,j575d']" "missing apple,j575d"
refused_envelope "a-missing-j614s" "catalog['models'] = [m for m in models if m['deviceIdentifier'] != 'apple,j614s']" "missing apple,j614s"
refused_envelope "an-unknown-mac" "models.append(dict(models[0], deviceIdentifier='apple,j999'))" "apple,j999 is not in scripts/supported-models.json"
pass "envelope refuses a catalog missing, disabling or overreaching any supported Mac"

# --- promotion writes both channel objects and verifies them back -----------
AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260902 "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260902 --to stable \
  >"$WORK/promote.log" 2>&1 || fail "first promotion succeeds" "$(cat "$WORK/promote.log")"
[[ -f $STREAM_DIR/channels/stable/catalog.signed.json ]] ||
  fail "the stable catalog is published"
[[ -f $STREAM_DIR/channels/stable/channel.json ]] ||
  fail "the stable channel pointer is published"
grep -q "channel_sequence=100" "$WORK/promote.log" ||
  fail "promotion reports the sequence" "$(cat "$WORK/promote.log")"
pass "promotion publishes the channel and reads it back"

grep -q -- "--cache-control no-cache, max-age=0, must-revalidate" "$CALLS" ||
  fail "channel objects are uploaded with no-cache" "$(grep '^aws s3 cp' "$CALLS")"
pass "channel objects carry a no-cache header"

# --- re-promoting identical bytes changes nothing ---------------------------
: >"$CALLS"
AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260902 "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260902 --to stable \
  >"$WORK/repromote.log" 2>&1 || fail "re-promotion succeeds"
grep -q "already serves these exact bytes" "$WORK/repromote.log" ||
  fail "an identical promotion is a no-op" "$(cat "$WORK/repromote.log")"
grep -q "^aws s3 cp" "$CALLS" && fail "an identical promotion uploads nothing"
pass "promoting the same bytes twice uploads nothing"

# --- a lower sequence is refused -------------------------------------------
stage_payload "os-v4.0.2-mac.1.20260901" 128
publish_candidate "os-v4.0.2-mac.1.20260901" 50 "$BASE/releases/os-v4.0.2-mac.1.20260901/payload.zip" 128
if AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260901 "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260901 --to stable \
  >"$WORK/older.log" 2>&1; then
  fail "a lower sequence is refused"
fi
grep -q "does not exceed the live stable sequence" "$WORK/older.log" ||
  fail "the refusal names the sequence conflict" "$(cat "$WORK/older.log")"
pass "a catalog older than the live channel is refused"

# --- a sequence below an explicit floor is refused --------------------------
if AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260902 "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260902 --to rc \
  --minimum-sequence 500 >"$WORK/floor.log" 2>&1; then
  fail "a sequence below the floor is refused"
fi
grep -q "required floor 500" "$WORK/floor.log" ||
  fail "the refusal names the floor" "$(cat "$WORK/floor.log")"
pass "a catalog below the required sequence floor is refused"

# --- a broken signature is refused -----------------------------------------
stage_payload "os-v4.0.2-mac.1.20260903" 128
write_catalog "$WORK/bad.catalog" 200 "$BASE/releases/os-v4.0.2-mac.1.20260903/payload.zip" 128
printf 'not the digest' >"$WORK/bad.sig"
python3 - "$WORK/bad.catalog" "$WORK/bad.sig" \
  "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260903/catalog.signed.json" <<'PY'
import base64, json, sys
catalog, signature, output = sys.argv[1:4]
json.dump(
    {
        "schema_version": 1,
        "catalog": base64.b64encode(open(catalog, "rb").read()).decode(),
        "signature": base64.b64encode(open(signature, "rb").read()).decode(),
    },
    open(output, "w"),
)
PY
if AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260903 "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260903 --to stable \
  >"$WORK/badsig.log" 2>&1; then
  fail "a catalog whose signature does not verify is refused"
fi
grep -q "does not verify" "$WORK/badsig.log" ||
  fail "the refusal names the signature" "$(cat "$WORK/badsig.log")"
pass "a catalog whose signature does not verify is refused"

# --- an artifact belonging to another tag is refused ------------------------
stage_payload "os-v4.0.2-mac.1.20260904" 128
publish_candidate "os-v4.0.2-mac.1.20260904" 300 "$BASE/releases/os-v4.0.2-mac.1.20260902/payload.zip" 128
if AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260904 "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260904 --to stable \
  >"$WORK/foreign.log" 2>&1; then
  fail "an artifact outside the tag is refused"
fi
grep -q "outside releases/os-v4.0.2-mac.1.20260904" "$WORK/foreign.log" ||
  fail "the refusal names the foreign artifact" "$(cat "$WORK/foreign.log")"
pass "a catalog naming another tag's artifacts is refused"

# --- an artifact whose size disagrees is refused ----------------------------
stage_payload "os-v4.0.2-mac.1.20260905" 64
publish_candidate "os-v4.0.2-mac.1.20260905" 400 "$BASE/releases/os-v4.0.2-mac.1.20260905/payload.zip" 128
if AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260905 "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260905 --to stable \
  >"$WORK/size.log" 2>&1; then
  fail "a size mismatch is refused"
fi
grep -q "catalog claims 128" "$WORK/size.log" ||
  fail "the refusal names the size conflict" "$(cat "$WORK/size.log")"
pass "a catalog whose artifact size disagrees is refused"

# --- an unpublished artifact is refused -------------------------------------
publish_candidate "os-v4.0.2-mac.1.20260906" 500 "$BASE/releases/os-v4.0.2-mac.1.20260906/missing.zip" 128
if AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260906 "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260906 --to stable \
  >"$WORK/missing.log" 2>&1; then
  fail "an unpublished artifact is refused"
fi
grep -q "not published" "$WORK/missing.log" ||
  fail "the refusal names the missing artifact" "$(cat "$WORK/missing.log")"
pass "a catalog naming an unpublished artifact is refused"

# --- the rc channel is independent of stable ------------------------------
stage_payload "os-v4.0.2-mac.1.20260907" 128
publish_candidate "os-v4.0.2-mac.1.20260907" 600 "$BASE/releases/os-v4.0.2-mac.1.20260907/payload.zip" 128
AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260907 "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260907 --to rc \
  >"$WORK/rc.log" 2>&1 || fail "rc promotion succeeds" "$(cat "$WORK/rc.log")"
stable_sequence=$(python3 -c '
import base64, json, sys
d = json.load(open(sys.argv[1]))
print(json.loads(base64.b64decode(d["catalog"]))["sequence"])
' "$STREAM_DIR/channels/stable/catalog.signed.json")
[[ $stable_sequence == "100" ]] ||
  fail "promoting rc leaves stable alone" "stable is now $stable_sequence"
pass "promoting rc does not disturb stable"

# --- the app zip publishes to an immutable key and the channel -------------
# make_app_zip OUT [FILLER BYTES] [EXTRA TOP-LEVEL ENTRY] [VERSION] [BUILD] [DECLARES HELPER 1/0]
make_app_zip() {
  python3 - "$1" "$INSTALLER_APP_NAME.app" "${2:-4096}" "${3:-}" "${4:-2.0.0}" "${5:-1}" \
    "${6:-1}" "$INSTALLER_HELPER_IDENTIFIER" "$INSTALLER_APP_IDENTIFIER" "$INSTALLER_TEAM_ID" <<'PY'
import plistlib, sys, zipfile
out, app, filler, extra, version, build, declares, helper, app_id, team = sys.argv[1:11]
helper_req = f'anchor apple generic and identifier "{helper}" and certificate leaf[subject.OU] = "{team}"'
app_req = f'anchor apple generic and identifier "{app_id}" and certificate leaf[subject.OU] = "{team}"'
info = {"CFBundleShortVersionString": version, "CFBundleVersion": build}
if declares == "1":
    info["SMPrivilegedExecutables"] = {helper: helper_req}
helper_info = {"CFBundleIdentifier": helper, "CFBundleVersion": build, "SMAuthorizedClients": [app_req]}
job = {"Label": helper, "MachServices": {helper: True},
       "EnvironmentVariables": {"OMARCHY_CLIENT_CODE_SIGNING_REQUIREMENT": app_req}}
with zipfile.ZipFile(out, "w") as archive:
    archive.writestr(f"{app}/Contents/Info.plist", plistlib.dumps(info))
    archive.writestr(f"{app}/Contents/MacOS/app", b"\0" * int(filler))
    entry = zipfile.ZipInfo(f"{app}/Contents/Library/LaunchServices/{helper}")
    entry.external_attr = 0o100755 << 16
    archive.writestr(entry, b"\xcf\xfa\xed\xfe __TEXT __launchd_plist "
                     + plistlib.dumps(helper_info) + b"\0" + plistlib.dumps(job))
    if extra:
        archive.writestr(extra, "x")
PY
}
ZIP="$WORK/Installer.zip"
make_app_zip "$ZIP"
AURORA_PUBLISH_ASSUME_YES=installer-v2.0.0 "$PUBLISHER" app-publish \
  --zip "$ZIP" --version 2.0.0 >"$WORK/app.log" 2>&1 ||
  fail "app-publish succeeds" "$(cat "$WORK/app.log")"
[[ -f $STREAM_DIR/installer/2.0.0/$INSTALLER_FILE_STEM-2.0.0.zip ]] ||
  fail "the immutable zip is published"
[[ -f $STREAM_DIR/installer/stable/$INSTALLER_FILE_STEM.zip ]] ||
  fail "the stable zip is published"
[[ -f $STREAM_DIR/installer/stable/installer.json ]] ||
  fail "the installer pointer is published"
grep -q "\"source\": \".*/installer/2.0.0/$INSTALLER_FILE_STEM-2.0.0.zip\"" \
  "$STREAM_DIR/installer/stable/installer.json" ||
  fail "the pointer names the immutable zip" "$(cat "$STREAM_DIR/installer/stable/installer.json")"
grep -q "^xcrun stapler validate .*/unpacked/$INSTALLER_APP_NAME.app" "$CALLS" ||
  fail "the app inside the zip is checked for a stapled ticket" "$(grep stapler "$CALLS")"
grep -qF -- "-R=anchor apple generic and identifier \"$INSTALLER_APP_IDENTIFIER\" and certificate leaf[subject.OU] = \"$INSTALLER_TEAM_ID\"" "$CALLS" ||
  fail "the app is checked against the team's signing requirement" "$(grep codesign "$CALLS")"
grep -q '"build_number": 1' "$STREAM_DIR/installer/stable/installer.json" ||
  fail "the pointer records the build number" "$(cat "$STREAM_DIR/installer/stable/installer.json")"
pass "the installer zip publishes to both an immutable key and the channel"

grep -qF -- "--content-disposition attachment; filename=\"$INSTALLER_APP_NAME.zip\"" "$CALLS" ||
  fail "the download keeps its name" "$(grep 'content-disposition' "$CALLS")"
pass "the stable download is served under its readable name"

# --- the installer package is no longer published ---------------------------
: >"$CALLS"
if AURORA_PUBLISH_ASSUME_YES=installer-v2.0.1 "$PUBLISHER" app-publish \
  --pkg "$ZIP" --version 2.0.1 >"$WORK/pkg.log" 2>&1; then
  fail "publishing a package is refused"
fi
grep -q -- "--zip" "$WORK/pkg.log" || fail "the refusal points at --zip" "$(cat "$WORK/pkg.log")"
grep -q "^aws s3 cp" "$CALLS" && fail "a refused package uploads nothing"
pass "the installer package can no longer be published"

# --- a zip holding more than the app, or an unsigned or unstapled app, never
# --- reaches the bucket -----------------------------------------------------
make_app_zip "$WORK/Extra.zip" 4096 "README.txt"
for case in extra unsigned unstapled; do
  : >"$CALLS"
  zip=$ZIP
  [[ $case == extra ]] && zip=$WORK/Extra.zip
  [[ $case == unsigned ]] && touch "$CODESIGN_FAILS"
  [[ $case == unstapled ]] && touch "$STAPLE_FAILS"
  if AURORA_PUBLISH_ASSUME_YES=installer-v2.0.1 "$PUBLISHER" app-publish \
    --zip "$zip" --version 2.0.1 >"$WORK/$case.log" 2>&1; then
    fail "a $case zip is refused"
  fi
  grep -q "^aws s3 cp" "$CALLS" && fail "a $case zip uploads nothing"
  rm -f "$CODESIGN_FAILS" "$STAPLE_FAILS"
done
grep -q "only $INSTALLER_APP_NAME.app" "$WORK/extra.log" ||
  fail "the refusal names the app" "$(cat "$WORK/extra.log")"
grep -q "not validly signed" "$WORK/unsigned.log" ||
  fail "the refusal names the signature" "$(cat "$WORK/unsigned.log")"
grep -q "stapled notarization" "$WORK/unstapled.log" ||
  fail "the refusal names notarization" "$(cat "$WORK/unstapled.log")"
pass "only a zip of the signed, stapled app is uploaded"

# --- the zip must be this version, a newer build, and able to install its helper
make_app_zip "$WORK/WrongVersion.zip" 4096 "" 2.0.9 5
make_app_zip "$WORK/NoHelper.zip" 4096 "" 2.0.2 5 0
make_app_zip "$WORK/OldBuild.zip" 5000 "" 2.0.2 1
for case in WrongVersion:2.0.2 NoHelper:2.0.2 OldBuild:2.0.2; do
  : >"$CALLS"
  name=${case%%:*} version=${case#*:}
  if AURORA_PUBLISH_ASSUME_YES=installer-v$version "$PUBLISHER" app-publish \
    --zip "$WORK/$name.zip" --version "$version" >"$WORK/$name.log" 2>&1; then
    fail "a $name zip is refused"
  fi
  grep -q "^aws s3 cp" "$CALLS" && fail "a $name zip uploads nothing"
done
grep -q "version 2.0.9, not 2.0.2" "$WORK/WrongVersion.log" ||
  fail "the refusal names the version" "$(cat "$WORK/WrongVersion.log")"
grep -q "cannot start it" "$WORK/NoHelper.log" ||
  fail "the refusal names the helper" "$(cat "$WORK/NoHelper.log")"
grep -q "build 1 is not above build 1" "$WORK/OldBuild.log" ||
  fail "the refusal names the build" "$(cat "$WORK/OldBuild.log")"
pass "only this version, a newer build, with a helper it can install, is uploaded"

# --- the build check is never skipped: only a 404 means no earlier release
: >"$CALLS"
make_app_zip "$WORK/Next.zip" 6000 "" 2.0.3 9
if CURL_UNAVAILABLE=installer/stable/installer.json AURORA_PUBLISH_ASSUME_YES=installer-v2.0.3 \
  "$PUBLISHER" app-publish --zip "$WORK/Next.zip" --version 2.0.3 >"$WORK/unavailable.log" 2>&1; then
  fail "an unreadable channel refuses the publish"
fi
grep -q "HTTP 503" "$WORK/unavailable.log" || fail "the refusal names the failure" "$(cat "$WORK/unavailable.log")"
grep -q "^aws s3 cp" "$CALLS" && fail "an unreadable channel uploads nothing"
pass "a failed read of the channel never skips the build check"

# --- nor is the zip: a failed read of the live zip stops the publish
# Reproduces the review: the channel serves a newer zip whose installer.json was
# never updated, and the live zip can't be read; retrying the old zip must not
# overwrite the newer one.
: >"$CALLS"
cp "$WORK/Next.zip" "$STREAM_DIR/installer/stable/$INSTALLER_FILE_STEM.zip"
if CURL_UNAVAILABLE=installer/stable/$INSTALLER_FILE_STEM.zip AURORA_PUBLISH_ASSUME_YES=installer-v2.0.0 \
  "$PUBLISHER" app-publish --zip "$ZIP" --version 2.0.0 >"$WORK/zip-unavailable.log" 2>&1; then
  fail "an unreadable live zip refuses the retry"
fi
grep -q "current zip" "$WORK/zip-unavailable.log" ||
  fail "the refusal names the zip" "$(cat "$WORK/zip-unavailable.log")"
grep -q "^aws s3 cp" "$CALLS" && fail "an unreadable live zip uploads nothing"
# A 200 that is cut short is a failed read too, not a smaller zip.
: >"$CALLS"
if CURL_TRUNCATED=installer/stable/$INSTALLER_FILE_STEM.zip AURORA_PUBLISH_ASSUME_YES=installer-v2.0.0 \
  "$PUBLISHER" app-publish --zip "$ZIP" --version 2.0.0 >"$WORK/zip-truncated.log" 2>&1; then
  fail "a truncated live zip refuses the retry"
fi
grep -q "curl exit 18" "$WORK/zip-truncated.log" ||
  fail "the refusal names the cut-short transfer" "$(cat "$WORK/zip-truncated.log")"
grep -q "^aws s3 cp" "$CALLS" && fail "a truncated live zip uploads nothing"
cp "$ZIP" "$STREAM_DIR/installer/stable/$INSTALLER_FILE_STEM.zip"
pass "a failed or cut-short read of the live zip never permits a rollback"

# --- package-era metadata has no build number: build 27 is the floor
# Reproduces the review: build 1 replacing a published build 28 because the
# channel's installer.json carried no build_number.
mkdir -p "$STREAM_DIR/installer/rc"
printf '{"schema_version": 1, "version": "2.0.10", "sha256": "old"}\n' \
  >"$STREAM_DIR/installer/rc/installer.json"
rm -f "$STREAM_DIR/installer/rc/$INSTALLER_FILE_STEM.zip"
make_app_zip "$WORK/Low.zip" 6200 "" 2.0.7 20
: >"$CALLS"
if AURORA_PUBLISH_ASSUME_YES=installer-v2.0.7 "$PUBLISHER" app-publish \
  --zip "$WORK/Low.zip" --version 2.0.7 --to rc >"$WORK/floor.log" 2>&1; then
  fail "a build at or below the package era's 27 is refused"
fi
grep -q "build 20 is not above build 27" "$WORK/floor.log" ||
  fail "the refusal names the floor" "$(cat "$WORK/floor.log")"
grep -q "^aws s3 cp" "$CALLS" && fail "a build below the floor uploads nothing"
printf '{"schema_version": 1, "version": "2.0.10", "sha256": "old", "build_number": "x7"}\n' \
  >"$STREAM_DIR/installer/rc/installer.json"
if AURORA_PUBLISH_ASSUME_YES=installer-v2.0.7 "$PUBLISHER" app-publish \
  --zip "$WORK/Low.zip" --version 2.0.7 --to rc >"$WORK/malformed.log" 2>&1; then
  fail "a malformed build_number stops the publish"
fi
grep -q "malformed build_number" "$WORK/malformed.log" ||
  fail "the refusal names the malformed field" "$(cat "$WORK/malformed.log")"
rm -f "$STREAM_DIR/installer/rc/installer.json"
pass "missing build numbers count as 27, and malformed ones stop the publish"

# --- old metadata beside a newer zip lets no middle build through
make_app_zip "$WORK/Served40.zip" 6300 "" 2.0.8 40
cp "$WORK/Served40.zip" "$STREAM_DIR/installer/rc/$INSTALLER_FILE_STEM.zip"
printf '{"schema_version": 1, "version": "2.0.8", "sha256": "old", "build_number": 30}\n' \
  >"$STREAM_DIR/installer/rc/installer.json"
make_app_zip "$WORK/Middle.zip" 6400 "" 2.0.9 35
: >"$CALLS"
if AURORA_PUBLISH_ASSUME_YES=installer-v2.0.9 "$PUBLISHER" app-publish \
  --zip "$WORK/Middle.zip" --version 2.0.9 --to rc >"$WORK/middle.log" 2>&1; then
  fail "a build between stale metadata and the served zip is refused"
fi
grep -q "build 35 is not above build 40" "$WORK/middle.log" ||
  fail "the refusal names the served zip's build" "$(cat "$WORK/middle.log")"
grep -q "^aws s3 cp" "$CALLS" && fail "a middle build uploads nothing"
rm -f "$STREAM_DIR/installer/rc/installer.json" "$STREAM_DIR/installer/rc/$INSTALLER_FILE_STEM.zip"
pass "the zip a channel serves counts toward the build it must beat"

# --- a zip served without metadata still sets the build to beat
# Reproduces the review: build 35 replacing a served build 40 because the
# interrupted first publish never wrote installer.json.
cp "$WORK/Served40.zip" "$STREAM_DIR/installer/rc/$INSTALLER_FILE_STEM.zip"
: >"$CALLS"
if AURORA_PUBLISH_ASSUME_YES=installer-v2.0.9 "$PUBLISHER" app-publish \
  --zip "$WORK/Middle.zip" --version 2.0.9 --to rc >"$WORK/orphan.log" 2>&1; then
  fail "a build below a zip served without metadata is refused"
fi
grep -q "build 35 is not above build 40" "$WORK/orphan.log" ||
  fail "the refusal names the orphaned zip's build" "$(cat "$WORK/orphan.log")"
grep -q "^aws s3 cp" "$CALLS" && fail "a build below an orphaned zip uploads nothing"
pass "a zip served without metadata counts toward the build it must beat"

# --- an interrupted publish of this very zip may finish, but not past newer metadata
printf '{"schema_version": 1, "version": "2.0.7", "sha256": "old", "build_number": 30}\n' \
  >"$STREAM_DIR/installer/rc/installer.json"
AURORA_PUBLISH_ASSUME_YES=installer-v2.0.8 "$PUBLISHER" app-publish \
  --zip "$WORK/Served40.zip" --version 2.0.8 --to rc >"$WORK/resume.log" 2>&1 ||
  fail "the zip already served may finish publishing" "$(cat "$WORK/resume.log")"
grep -q '"build_number": 40' "$STREAM_DIR/installer/rc/installer.json" ||
  fail "the finished publish records the zip's build" "$(cat "$STREAM_DIR/installer/rc/installer.json")"
cp "$STREAM_DIR/installer/rc/installer.json" "$WORK/rc-installer.json" ||
  fail "save the published RC pointer"
printf '{"schema_version": 1, "version": "2.0.9", "sha256": "other", "build_number": 50}\n' \
  >"$STREAM_DIR/installer/rc/installer.json"
if AURORA_PUBLISH_ASSUME_YES=installer-v2.0.8 "$PUBLISHER" app-publish \
  --zip "$WORK/Served40.zip" --version 2.0.8 --to rc >"$WORK/stale-resume.log" 2>&1; then
  fail "the served zip can't finish over metadata recording a newer build"
fi
grep -q "build 40 is not above build 50" "$WORK/stale-resume.log" ||
  fail "the refusal names the recorded build" "$(cat "$WORK/stale-resume.log")"
pass "an interrupted publish finishes only if it still beats the metadata"

# --- republishing the identical zip still validates the metadata
printf '{"schema_version": 1, "version": "2.0.8", "sha256": "%s", "build_number": "x7"}\n' \
  "$(shasum -a 256 "$WORK/Served40.zip" | cut -d' ' -f1)" >"$STREAM_DIR/installer/rc/installer.json"
: >"$CALLS"
if AURORA_PUBLISH_ASSUME_YES=installer-v2.0.8 "$PUBLISHER" app-publish \
  --zip "$WORK/Served40.zip" --version 2.0.8 --to rc >"$WORK/same-malformed.log" 2>&1; then
  fail "an identical zip over malformed metadata is refused"
fi
grep -q "malformed build_number" "$WORK/same-malformed.log" ||
  fail "the refusal names the malformed field" "$(cat "$WORK/same-malformed.log")"
grep -q "^aws s3 cp" "$CALLS" && fail "malformed metadata uploads nothing"
# Restore the valid RC pointer beside the served zip for the prune checks.
cp "$WORK/rc-installer.json" "$STREAM_DIR/installer/rc/installer.json" ||
  fail "restore the published RC pointer"
pass "an identical zip never skips the metadata check"

# --- a build with a leading zero compares as decimal, not octal
# (on edge, so the stable and rc checks below are undisturbed)
make_app_zip "$WORK/Eight.zip" 6050 "" 2.0.4 8
AURORA_PUBLISH_ASSUME_YES=installer-v2.0.4 "$PUBLISHER" app-publish \
  --zip "$WORK/Eight.zip" --version 2.0.4 --to testing >"$WORK/eight.log" 2>&1 ||
  fail "build 8 publishes to edge" "$(cat "$WORK/eight.log")"
make_app_zip "$WORK/Octal.zip" 6100 "" 2.0.6 09
AURORA_PUBLISH_ASSUME_YES=installer-v2.0.6 "$PUBLISHER" app-publish \
  --zip "$WORK/Octal.zip" --version 2.0.6 --to testing >"$WORK/octal.log" 2>&1 ||
  fail "build 09 is compared as nine, above eight" "$(cat "$WORK/octal.log")"
pass "build numbers compare as decimal"

# --- the helper's pieces must be valid, not just present
python3 - "$WORK/BadHelper.zip" "$INSTALLER_APP_NAME.app" "$INSTALLER_HELPER_IDENTIFIER" "$INSTALLER_TEAM_ID" <<'PY'
import plistlib, sys, zipfile
out, app, helper, team = sys.argv[1:5]
req = f'anchor apple generic and identifier "{helper}" and certificate leaf[subject.OU] = "{team}"'
info = {"CFBundleShortVersionString": "2.0.5", "CFBundleVersion": "10",
        "SMPrivilegedExecutables": {helper: req}}
helper_info = {"CFBundleIdentifier": helper, "CFBundleVersion": "10",
               "SMAuthorizedClients": ['identifier "someone.else"']}
job = {"Label": helper, "MachServices": {helper: True}}
with zipfile.ZipFile(out, "w") as archive:
    archive.writestr(f"{app}/Contents/Info.plist", plistlib.dumps(info))
    entry = zipfile.ZipInfo(f"{app}/Contents/Library/LaunchServices/{helper}")
    entry.external_attr = 0o100755 << 16
    archive.writestr(entry, plistlib.dumps(helper_info) + plistlib.dumps(job))
PY
if AURORA_PUBLISH_ASSUME_YES=installer-v2.0.5 "$PUBLISHER" app-publish \
  --zip "$WORK/BadHelper.zip" --version 2.0.5 >"$WORK/badhelper.log" 2>&1; then
  fail "a helper that doesn't authorize the app is refused"
fi
grep -q "does not authorize this app" "$WORK/badhelper.log" ||
  fail "the refusal names the helper's client" "$(cat "$WORK/badhelper.log")"
pass "the helper's embedded plists must name this build and this app"

# --- republishing the same immutable version with different bytes is refused -
make_app_zip "$WORK/Different.zip" 8192 "" 2.0.0 99
if AURORA_PUBLISH_ASSUME_YES=installer-v2.0.0 "$PUBLISHER" app-publish \
  --zip "$WORK/Different.zip" --version 2.0.0 >"$WORK/clobber.log" 2>&1; then
  fail "rewriting an immutable version is refused"
fi
grep -q "publish a new version" "$WORK/clobber.log" ||
  fail "the refusal explains the immutable rule" "$(cat "$WORK/clobber.log")"
pass "an immutable installer version cannot be rewritten"

# --- a malformed OS tag never reaches the network ---------------------------
if "$PUBLISHER" os-promote --tag 4.0.2-mac.1 --to stable >"$WORK/badtag.log" 2>&1; then
  fail "a malformed OS tag is refused"
fi
grep -q "invalid OS release tag" "$WORK/badtag.log" ||
  fail "the refusal names the tag shape" "$(cat "$WORK/badtag.log")"
pass "a malformed OS release tag is refused"

# --- status reports both channels ------------------------------------------
"$PUBLISHER" channel-status --channel all >"$WORK/status.log" 2>&1 ||
  fail "channel-status succeeds" "$(cat "$WORK/status.log")"
grep -q "catalog_sequence=100" "$WORK/status.log" ||
  fail "status reports the stable sequence" "$(cat "$WORK/status.log")"
grep -q "catalog_sequence=600" "$WORK/status.log" ||
  fail "status reports the rc sequence" "$(cat "$WORK/status.log")"
grep -q "stable_equals_rc=no" "$WORK/status.log" ||
  fail "status compares the channels" "$(cat "$WORK/status.log")"
grep -q "installer_version=2.0.0" "$WORK/status.log" ||
  fail "status reports the installer version" "$(cat "$WORK/status.log")"
pass "channel-status reports both channels and whether they agree"

# --- promoting to stable prunes what it superseded ----------------------------
# Stable is on …20260902 (sequence 100). Promote …20260907 (600) to stable: the
# 20260902 set is what stable served just before, so it stays for rollback, and
# never-promoted sets go. Seed one such set first.
mkdir -p "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260801" && head -c 32 /dev/zero >"$STREAM_DIR/releases/os-v4.0.2-mac.1.20260801/payload.zip"
AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260907 "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260907 --to stable \
  >"$WORK/promote-prune.log" 2>&1 || fail "stable promotion with prune succeeds" "$(cat "$WORK/promote-prune.log")"
grep -q "Pruning release sets" "$WORK/promote-prune.log" || fail "a stable promotion prunes afterwards" "$(cat "$WORK/promote-prune.log")"
[[ ! -d $STREAM_DIR/releases/os-v4.0.2-mac.1.20260801 ]] || fail "the superseded older set is removed"
[[ -d $STREAM_DIR/releases/os-v4.0.2-mac.1.20260902 ]] || fail "the previous stable set is kept for rollback"
[[ -d $STREAM_DIR/releases/os-v4.0.2-mac.1.20260907 ]] || fail "the newly promoted set is kept"
python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d['previous_os_tag']=='os-v4.0.2-mac.1.20260902', d" \
  "$STREAM_DIR/channels/stable/channel.json" || fail "channel.json records what the promotion superseded"
pass "promoting to stable removes never-promoted sets and keeps what it superseded"

# --- a locked bucket does not turn a successful promotion into a failure ---
mkdir -p "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260701" && head -c 32 /dev/zero >"$STREAM_DIR/releases/os-v4.0.2-mac.1.20260701/payload.zip"
touch "$BUCKET_LOCKED"
stage_payload "os-v4.0.2-mac.1.20260908" 128
publish_candidate "os-v4.0.2-mac.1.20260908" 800 "$BASE/releases/os-v4.0.2-mac.1.20260908/payload.zip" 128
AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260908 "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260908 --to stable \
  >"$WORK/promote-locked.log" 2>&1 || fail "promotion succeeds even when pruning is refused" "$(cat "$WORK/promote-locked.log")"
grep -q "channel_sequence=800" "$WORK/promote-locked.log" || fail "the promotion completed" "$(cat "$WORK/promote-locked.log")"
grep -q "pruning was refused" "$WORK/promote-locked.log" || fail "the refused prune is reported" "$(cat "$WORK/promote-locked.log")"
[[ -d $STREAM_DIR/releases/os-v4.0.2-mac.1.20260701 ]] || fail "a locked prune deletes nothing"
rm -f "$BUCKET_LOCKED"
# Restore the fixture state the later prune cases expect: stable back on …20260902.
rm -rf "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260701" "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260908"
publish_candidate "os-v4.0.2-mac.1.20260902" 100 "$BASE/releases/os-v4.0.2-mac.1.20260902/payload.zip" 128
cp "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260902/catalog.stable.signed.json" "$STREAM_DIR/channels/stable/catalog.signed.json"
pass "a bucket lock is reported after promotion, never as a failed release"

# --- prune keeps what a channel can reach and the newest spare set ----------
# Live now: stable -> os-v…20260902 (sequence 100), rc -> os-v…20260907,
# installer/stable -> 2.0.0, installer/rc -> 2.0.8, installer/testing -> 2.0.6.
head -c 64 /dev/zero >"$WORK/old.pkg"
mkdir -p "$STREAM_DIR/installer/1.9.0" && cp "$WORK/old.pkg" "$STREAM_DIR/installer/1.9.0/$INSTALLER_FILE_STEM-1.9.0.pkg"
mkdir -p "$STREAM_DIR/releases/4.0.1.m.1" && cp "$WORK/old.pkg" "$STREAM_DIR/releases/4.0.1.m.1/other-lane.iso"
"$PUBLISHER" prune >"$WORK/prune-dry.log" 2>&1 || fail "prune dry run succeeds" "$(cat "$WORK/prune-dry.log")"
grep -q "Dry run" "$WORK/prune-dry.log" || fail "prune is a dry run by default" "$(cat "$WORK/prune-dry.log")"
for kept in releases/os-v4.0.2-mac.1.20260902 releases/os-v4.0.2-mac.1.20260907 installer/2.0.0; do
  awk "/^Kept/,/^Delete/" "$WORK/prune-dry.log" | grep -q "$kept" || fail "prune keeps $kept" "$(cat "$WORK/prune-dry.log")"
done
awk "/^Delete/,0" "$WORK/prune-dry.log" | grep -q "installer/1.9.0" || fail "prune would delete the unreferenced installer version"
awk "/^Delete/,0" "$WORK/prune-dry.log" | grep -q "4.0.1.m.1" && fail "prune must not touch another lane's folder"
[[ -d $STREAM_DIR/installer/1.9.0 ]] || fail "a dry run deletes nothing"
pass "prune plans around what the channels reference and leaves other lanes alone"

# --- a bucket lock stops prune with one clear message ----------------------
mkdir -p "$STREAM_DIR/releases/v4.0.2-mac.1.10.090226" && cp "$WORK/old.pkg" "$STREAM_DIR/releases/v4.0.2-mac.1.10.090226/payload.zip"
touch "$BUCKET_LOCKED"
if AURORA_PUBLISH_ASSUME_YES=prune "$PUBLISHER" prune --confirm >"$WORK/locked.log" 2>&1; then
  fail "prune stops when the bucket lock refuses"
fi
grep -q "protected by the bucket's lock rule" "$WORK/locked.log" || fail "prune explains the lock" "$(cat "$WORK/locked.log")"
(( $(grep -c "ObjectLockedByBucketPolicy" "$WORK/locked.log") <= 1 )) || fail "prune does not repeat the refusal per object"
[[ -f $STREAM_DIR/installer/1.9.0/$INSTALLER_FILE_STEM-1.9.0.pkg ]] || fail "a locked run deletes nothing else either"
rm -f "$BUCKET_LOCKED"
rm -rf "$STREAM_DIR/releases/v4.0.2-mac.1.10.090226"
pass "prune stops at a bucket lock with one message and no partial deletion"

prune_dirs=(
  "$STREAM_DIR/channels" "$STREAM_DIR/installer/stable"
  "$STREAM_DIR/installer/rc" "$STREAM_DIR/installer/testing"
)
object_digest before "${prune_dirs[@]}"
AURORA_PUBLISH_ASSUME_YES=prune "$PUBLISHER" prune --confirm >"$WORK/prune.log" 2>&1 ||
  fail "prune --confirm succeeds" "$(cat "$WORK/prune.log")"
[[ ! -d $STREAM_DIR/installer/1.9.0 ]] || fail "prune removes the unreferenced installer version"
[[ -d $STREAM_DIR/releases/os-v4.0.2-mac.1.20260902 ]] || fail "prune keeps the stable release set"
[[ -d $STREAM_DIR/releases/os-v4.0.2-mac.1.20260907 ]] || fail "prune keeps the rc release set"
[[ -d $STREAM_DIR/installer/2.0.0 ]] || fail "prune keeps the referenced installer version"
[[ -d $STREAM_DIR/releases/4.0.1.m.1 ]] || fail "prune leaves other lanes alone"
object_digest after "${prune_dirs[@]}"
[[ $before == "$after" ]] || fail "prune never touches channel or download objects"
pass "prune deletes only unreferenced immutable sets and never a channel object"

# --- Testing is development; Edge requires a separate qualified Alpha ---------
stage_payload "os-v4.0.2-mac.1.20260910" 128
publish_candidate "os-v4.0.2-mac.1.20260910" 900 "$BASE/releases/os-v4.0.2-mac.1.20260910/payload.zip" 128 testing catalog.signed.json
AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260910 "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260910 --to testing \
  >"$WORK/testing.log" 2>&1 || fail "testing promotion succeeds" "$(cat "$WORK/testing.log")"
[[ -f $STREAM_DIR/channels/testing/catalog.signed.json ]] || fail "the testing catalog is published"
if "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260910 --to stable >"$WORK/channel-mismatch.log" 2>&1; then
  fail "a typed Testing catalog cannot be copied into Stable"
fi
grep -q 'catalog is bound to testing' "$WORK/channel-mismatch.log" || fail "signed channel binding is enforced"
before_calls=$(wc -l <"$CALLS")
if "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260910 --to edge >"$WORK/edge-refused.log" 2>&1; then
  fail "an existing testing set cannot be promoted to Edge"
fi
grep -q 'separately qualified aurora-edge payload' "$WORK/edge-refused.log" || fail "Edge refusal explains qualification"
[[ $(wc -l <"$CALLS") == "$before_calls" ]] || fail "Edge refusal reaches no publication or download"
[[ ! -e $STREAM_DIR/channels/edge-alpha/catalog.signed.json ]] || fail "no first Edge Alpha was published"
if "$PUBLISHER" os-promote --tag os-v4.0.2-mac.1.20260910 --to rc-aurora >"$WORK/aurora.log" 2>&1; then
  fail "the retired rc-aurora channel is refused"
fi
grep -q "invalid channel: rc-aurora" "$WORK/aurora.log" || fail "the refusal names the channel"
"$PUBLISHER" channel-status --channel testing >"$WORK/testing-status.log" 2>&1 || fail "testing status succeeds"
grep -q "catalog_sequence=900" "$WORK/testing-status.log" || fail "status reads testing"
"$PUBLISHER" channel-status --channel edge >"$WORK/edge-status.log" 2>&1 || fail "empty Edge status succeeds"
grep -q "catalog=absent" "$WORK/edge-status.log" || fail "Edge does not alias testing"
pass "testing stays development and cannot be promoted or relabelled as Edge"

# --- a catalog that declares no channel is promoted nowhere -------------------
# Its signature would verify on every channel alike, so nothing binds it to
# the one it is served on.
stage_payload "os-v4.0.2-mac.1.20260914" 128
publish_candidate "os-v4.0.2-mac.1.20260914" 950 "$BASE/releases/os-v4.0.2-mac.1.20260914/payload.zip" 128 undeclared
before_calls=$(grep -c '^aws ' "$CALLS" || true)
object_digest before "$STREAM_DIR/channels"
for target in stable rc testing; do
  if AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260914 "$PUBLISHER" os-promote \
    --tag os-v4.0.2-mac.1.20260914 --to "$target" >"$WORK/undeclared-$target.log" 2>&1; then
    fail "an undeclared catalog is not promoted to $target"
  fi
  grep -q "catalog declares no channel" "$WORK/undeclared-$target.log" ||
    fail "the $target refusal names the missing channel" "$(cat "$WORK/undeclared-$target.log")"
done
[[ $(grep -c '^aws ' "$CALLS" || true) == "$before_calls" ]] || fail "an undeclared catalog reaches no publication"
object_digest after "$STREAM_DIR/channels"
[[ $before == "$after" ]] || fail "an undeclared catalog changes no channel"
rm -rf "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260914"
pass "a catalog that declares no channel is refused on stable, rc and testing"

# --- only a 404 for catalog.<channel>.signed.json falls back -----------------
# A set staging both files, where the single catalog.signed.json also declares
# the channel: an error reading the channel's own file must stop the promotion,
# not quietly promote the other one.
fallback_tag=os-v4.0.2-mac.1.20260915
stage_payload "$fallback_tag" 128
publish_candidate "$fallback_tag" 960 "$BASE/releases/$fallback_tag/payload.zip" 128 testing
publish_candidate "$fallback_tag" 960 "$BASE/releases/$fallback_tag/payload.zip" 128 testing catalog.signed.json
object_digest before "$STREAM_DIR/channels"
for failure in CURL_UNAVAILABLE CURL_TRUNCATED; do
  if env "$failure=releases/$fallback_tag/catalog.testing.signed.json" \
    AURORA_PUBLISH_ASSUME_YES=$fallback_tag "$PUBLISHER" os-promote \
    --tag "$fallback_tag" --to testing --no-prune >"$WORK/fallback-$failure.log" 2>&1; then
    fail "a $failure read of the channel's catalog stops the promotion" "$(cat "$WORK/fallback-$failure.log")"
  fi
  grep -q "could not read releases/$fallback_tag/catalog.testing.signed.json" "$WORK/fallback-$failure.log" ||
    fail "the $failure refusal names the channel's catalog" "$(cat "$WORK/fallback-$failure.log")"
  grep -q "Reading releases/$fallback_tag/catalog.signed.json" "$WORK/fallback-$failure.log" &&
    fail "a $failure read never falls back to catalog.signed.json" "$(cat "$WORK/fallback-$failure.log")"
done
object_digest after "$STREAM_DIR/channels"
[[ $before == "$after" ]] || fail "a failed read of the channel's catalog changes no channel"
rm "$STREAM_DIR/releases/$fallback_tag/catalog.testing.signed.json"
AURORA_PUBLISH_ASSUME_YES=$fallback_tag "$PUBLISHER" os-promote \
  --tag "$fallback_tag" --to testing --no-prune >"$WORK/fallback-404.log" 2>&1 ||
  fail "a 404 for the channel's catalog falls back to catalog.signed.json" "$(cat "$WORK/fallback-404.log")"
grep -q "Reading releases/$fallback_tag/catalog.signed.json" "$WORK/fallback-404.log" ||
  fail "the 404 fallback reads catalog.signed.json" "$(cat "$WORK/fallback-404.log")"
cmp -s "$STREAM_DIR/channels/testing/catalog.signed.json" "$STREAM_DIR/releases/$fallback_tag/catalog.signed.json" ||
  fail "testing serves the fallback catalog"
pass "only a 404 for the channel's own catalog falls back to catalog.signed.json"

# --- a set bound for two channels stages one signed catalog for each ----------
# The stable and rc catalogs of …20260907 are different signed bytes; neither
# channel was ever handed the other's.
for target in stable rc; do
  python3 -c '
import base64, json, sys
catalog = json.loads(base64.b64decode(json.load(open(sys.argv[1]))["catalog"]))
assert catalog["channel"] == sys.argv[2], catalog.get("channel")
' "$STREAM_DIR/channels/$target/catalog.signed.json" "$target" ||
    fail "the $target channel serves a catalog declaring $target"
done
"$PUBLISHER" channel-status --channel stable >"$WORK/declared-status.log" 2>&1 || fail "stable status succeeds"
grep -q "catalog_channel=stable" "$WORK/declared-status.log" ||
  fail "status reports the declared channel" "$(cat "$WORK/declared-status.log")"
pass "every promoted channel serves a catalog declaring that channel"

# --- a channel with no Mac release serves a signed empty catalog --------------
"$PUBLISHER" empty-catalog --channel stable --sequence 1000 --output "$WORK/empty.catalog" >"$WORK/empty.log" 2>&1 ||
  fail "empty-catalog succeeds" "$(cat "$WORK/empty.log")"
python3 -c '
import json, sys
catalog = json.load(open(sys.argv[1]))
assert set(catalog) == {"schemaVersion", "channel", "sequence", "issuedAt", "models"}, catalog
assert catalog["schemaVersion"] == 5 and catalog["sequence"] == 1000 and catalog["models"] == []
assert catalog["channel"] == "stable", catalog
' "$WORK/empty.catalog" || fail "the empty catalog is a schema-5 catalog without models that declares its channel"
grep -q "^catalog_channel=stable$" "$WORK/empty.log" || fail "empty-catalog reports its channel"
"$PUBLISHER" empty-catalog --sequence 1000 --output "$WORK/nochannel.catalog" >/dev/null 2>&1 &&
  fail "empty-catalog refuses to write a catalog without a channel"
[[ ! -e $WORK/nochannel.catalog ]] || fail "no undeclared empty catalog is written"
"$PUBLISHER" empty-catalog --channel nightly --sequence 1000 --output "$WORK/nightly.catalog" >/dev/null 2>&1 &&
  fail "empty-catalog refuses an unknown channel"
for declared in rc testing edge; do
  "$PUBLISHER" empty-catalog --channel "$declared" --sequence 1000 --output "$WORK/empty.$declared.catalog" >/dev/null ||
    fail "empty-catalog writes the $declared channel's empty catalog"
  [[ $(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["channel"])' "$WORK/empty.$declared.catalog") == "$declared" ]] ||
    fail "the $declared empty catalog declares $declared"
done
"$PUBLISHER" empty-catalog --channel stable --sequence 1000 --output "$WORK/empty.catalog" >/dev/null 2>&1 &&
  fail "empty-catalog never overwrites"
"$PUBLISHER" empty-catalog --channel stable --sequence 0 --output "$WORK/zero.catalog" >/dev/null 2>&1 &&
  fail "empty-catalog refuses a zero sequence"
"$PUBLISHER" empty-catalog --channel stable --sequence $(( $(date +%s) + 86400 )) --output "$WORK/future.catalog" >/dev/null 2>&1 &&
  fail "empty-catalog refuses a sequence later than now"
before=$(date +%s)
"$PUBLISHER" empty-catalog --channel stable --output "$WORK/now.catalog" >/dev/null || fail "empty-catalog defaults its sequence"
python3 -c 'import json, sys; s = json.load(open(sys.argv[1]))["sequence"]; assert int(sys.argv[2]) <= s <= int(sys.argv[2]) + 60, s' \
  "$WORK/now.catalog" "$before" || fail "the default sequence is the current Unix time"
sign_catalog "$WORK/empty.catalog" "$WORK/empty.sig"
sign_catalog "$WORK/empty.rc.catalog" "$WORK/empty.rc.sig"
mkdir -p "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260911-empty"
"$PUBLISHER" envelope --catalog "$WORK/empty.catalog" --signature "$WORK/empty.sig" \
  --output "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260911-empty/catalog.stable.signed.json" >/dev/null ||
  fail "the empty catalog wraps into an envelope"
# The stable channel's empty catalog alone, staged as the set's only catalog,
# is not rc's: rc needs the empty catalog signed for rc.
cp "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260911-empty/catalog.stable.signed.json" \
  "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260911-empty/catalog.signed.json"
if AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260911-empty "$PUBLISHER" os-promote \
  --tag os-v4.0.2-mac.1.20260911-empty --to rc >"$WORK/empty-wrong.log" 2>&1; then
  fail "the stable channel's empty catalog is not promoted to rc"
fi
grep -q "catalog is bound to stable" "$WORK/empty-wrong.log" ||
  fail "the refusal names the empty catalog's channel" "$(cat "$WORK/empty-wrong.log")"
rm "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260911-empty/catalog.signed.json"
"$PUBLISHER" envelope --catalog "$WORK/empty.rc.catalog" --signature "$WORK/empty.rc.sig" \
  --output "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260911-empty/catalog.rc.signed.json" >/dev/null ||
  fail "the rc empty catalog wraps into an envelope"
# Stable prunes after promotion; the empty set must survive it, or rc could
# no longer be promoted from the same tag.
AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260911-empty "$PUBLISHER" os-promote \
  --tag os-v4.0.2-mac.1.20260911-empty --to stable >"$WORK/empty-stable.log" 2>&1 ||
  fail "the empty catalog promotes to stable" "$(cat "$WORK/empty-stable.log")"
[[ -f $STREAM_DIR/releases/os-v4.0.2-mac.1.20260911-empty/catalog.rc.signed.json ]] ||
  fail "the stable prune keeps the set stable now serves" "$(cat "$WORK/empty-stable.log")"
AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260911-empty "$PUBLISHER" os-promote \
  --tag os-v4.0.2-mac.1.20260911-empty --to rc >"$WORK/empty-rc.log" 2>&1 ||
  fail "the empty catalog then promotes to rc" "$(cat "$WORK/empty-rc.log")"
cmp -s "$STREAM_DIR/channels/stable/catalog.signed.json" \
  "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260911-empty/catalog.stable.signed.json" ||
  fail "stable serves the empty catalog signed for stable"
cmp -s "$STREAM_DIR/channels/rc/catalog.signed.json" \
  "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260911-empty/catalog.rc.signed.json" ||
  fail "rc serves the empty catalog signed for rc"
"$PUBLISHER" channel-status --channel all >"$WORK/empty-status.log" 2>&1 ||
  fail "channel-status reads the empty channels" "$(cat "$WORK/empty-status.log")"
grep -q "stable_equals_rc=yes" "$WORK/empty-status.log" ||
  fail "stable and rc offer the same empty release" "$(cat "$WORK/empty-status.log")"
pass "each channel's own signed empty catalog promotes to it and survives the stable prune"

# --- replacing an empty catalog keeps it as the rollback set -----------------
"$PUBLISHER" empty-catalog --channel rc --sequence 1100 --output "$WORK/empty2.catalog" >/dev/null
sign_catalog "$WORK/empty2.catalog" "$WORK/empty2.sig"
mkdir -p "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260912-empty"
"$PUBLISHER" envelope --catalog "$WORK/empty2.catalog" --signature "$WORK/empty2.sig" \
  --output "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260912-empty/catalog.signed.json" >/dev/null
AURORA_PUBLISH_ASSUME_YES=os-v4.0.2-mac.1.20260912-empty "$PUBLISHER" os-promote \
  --tag os-v4.0.2-mac.1.20260912-empty --to rc >"$WORK/empty2-rc.log" 2>&1 ||
  fail "a newer empty catalog promotes to rc" "$(cat "$WORK/empty2-rc.log")"
python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d['previous_os_tag']=='os-v4.0.2-mac.1.20260911-empty', d" \
  "$STREAM_DIR/channels/rc/channel.json" || fail "channel.json records the empty set it superseded"
pass "an empty catalog it replaces stays recorded for rollback"

# An old app still reads its bundled legacy development endpoint. Pruning
# must retain payloads reachable only through that compatibility alias.
stage_payload "os-v4.0.2-mac.1.20260913" 128
publish_candidate "os-v4.0.2-mac.1.20260913" 1200 "$BASE/releases/os-v4.0.2-mac.1.20260913/payload.zip" 128 undeclared
mkdir -p "$STREAM_DIR/channels/edge"
cp "$STREAM_DIR/releases/os-v4.0.2-mac.1.20260913/catalog.signed.json" "$STREAM_DIR/channels/edge/catalog.signed.json"
AURORA_PUBLISH_ASSUME_YES=prune "$PUBLISHER" prune --confirm >"$WORK/legacy-prune.log" 2>&1 || fail "legacy-aware prune succeeds"
[[ -d $STREAM_DIR/releases/os-v4.0.2-mac.1.20260913 ]] || fail "prune preserves legacy development references"
pass "prune preserves payloads referenced by old clients' development alias"

# --- the MX Mac feeds at the bucket root are never touched ---------------------
object_digest after "${mx_dirs[@]}"
[[ $after == "$MX_ROOT_DIGEST" ]] || fail "the MX Mac feeds are unchanged" "$(find "${mx_dirs[@]}" -type f)"
grep -E "^aws s3 (rm|cp) " "$CALLS" | grep -vE "s3://test-bucket/$INSTALLER_STREAM_PATH/" | grep -q . &&
  fail "no write or delete leaves the stream" "$(grep -E "^aws s3 (rm|cp) " "$CALLS" | grep -vE "s3://test-bucket/$INSTALLER_STREAM_PATH/")"
pass "publishing, promoting and pruning never touch the MX Mac feeds at the bucket root"

# --- only the four documented keys are ever rewritten (writes only) ---------
mapfile -t written < <(grep -E "^aws s3 cp " "$CALLS" | grep -oE "s3://test-bucket/[^ ]+" | sed 's|s3://test-bucket/||' | sort -u)
(( ${#written[@]} > 0 )) || fail "the publisher wrote keys to check"
for bucket_key in "${written[@]}"; do
  [[ $bucket_key == "$INSTALLER_STREAM_PATH/"* ]] || fail "a key outside the stream was written" "$bucket_key"
  key=${bucket_key#"$INSTALLER_STREAM_PATH/"}
  case $key in
    channels/stable/catalog.signed.json | channels/rc/catalog.signed.json | channels/testing/catalog.signed.json) ;;
    channels/stable/channel.json | channels/rc/channel.json | channels/testing/channel.json) ;;
    installer/stable/"$INSTALLER_FILE_STEM.zip" | installer/rc/"$INSTALLER_FILE_STEM.zip") ;;
    installer/testing/"$INSTALLER_FILE_STEM.zip") ;;
    installer/stable/installer.json | installer/rc/installer.json | installer/testing/installer.json) ;;
    installer/*/"$INSTALLER_FILE_STEM"-*.zip | installer/*/*.zip.sha256) ;;
    *) fail "an unexpected key was written" "$key" ;;
  esac
done
pass "only immutable keys and the documented mutable keys are written"
