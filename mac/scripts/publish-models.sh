#!/usr/bin/env bash
# Publishes the pinned models (whisper/Resources/models.json) to Operator's model bucket on
# Cloudflare R2, where the app downloads them first (MODEL_BASE_URL; Hugging Face is the fallback).
#
#   scripts/publish-models.sh [--dry-run] [--model <key>]... [--source <hub cache>]... [--verify-all] [--keep] [--prefix <p>]
#
#   --dry-run      Upload nothing: show, per file, the local copy and what is in the bucket.
#   --model <key>  Only these models (whisper-turbo, qwen35-4b, cohere-transcribe); default all.
#   --source <dir> A Hugging Face hub cache to take files from (…/models/huggingface/hub). Default:
#                  Operator's cache on this Mac. Missing files are downloaded from
#                  Hugging Face into ~/.cache/operator-publish (deleted after upload unless --keep).
#   --verify-all   Also download and hash files that were already in the bucket.
#   --prefix <p>   Folder in the bucket for Operator's files (default: operator). Objects go to
#                  <p>/models/<repo>/<revision>/<file>; the app's base URL is <public base>/<p>.
#   --manifest <f> Another manifest (tests).
#
# Every file is checked against the manifest's size and SHA-256 before it is uploaded. Uploads are
# single S3 PUTs signed with curl --aws-sigv4 (R2 takes up to 5 GiB per PUT; the largest file is
# about 3 GB). R2 checks the body against x-amz-content-sha256; the hash is also stored as
# x-amz-meta-sha256. A file already in the bucket with the right size and hash is skipped, so the
# script can run again at any time (it needs no local copy of those). After an upload the script
# reads the object back (HEAD, a range request, and the whole file hashed); through MODEL_BASE_URL
# (the public address the app uses) when it is set, else <R2_PUBLIC_BASE>/<prefix>, else
# through the S3 API.
#
# Credentials: ~/.config/r2/credentials (or R2_CREDENTIALS), never in git, mode 600, shell syntax
# (read here line by line, never sourced; "export" and quotes are fine):
#   R2_ACCOUNT_ID=<Cloudflare account ID>
#   R2_ACCESS_KEY_ID=<R2 API token: Access Key ID>
#   R2_SECRET_ACCESS_KEY=<R2 API token: Secret Access Key>
#   R2_BUCKET=<bucket>
#   R2_ENDPOINT=https://<account ID>.r2.cloudflarestorage.com   (optional; this is the default)
#   R2_PUBLIC_BASE=https://cdn.nckrtl.com                         (optional; for the read-back)
# An R2_ENDPOINT in the environment wins over the file's (tests). Secrets are never printed and
# never appear on a command line (curl reads them from a pipe).
set -euo pipefail
cd "$(dirname "$0")/.."

dry=0 keep=0 verify_all=0
models=() sources=()
manifest=whisper/Resources/models.json
prefix=${R2_PREFIX:-operator}
while [[ $# -gt 0 ]]; do
  case $1 in
    --dry-run) dry=1; shift ;;
    --keep) keep=1; shift ;;
    --verify-all) verify_all=1; shift ;;
    --model) models+=("$2"); shift 2 ;;
    --source) sources+=("$2"); shift 2 ;;
    --manifest) manifest=$2; shift 2 ;;
    --prefix) prefix=$2; shift 2 ;;
    -h|--help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done
if [[ ${#sources[@]} -eq 0 ]]; then
  sources=("$HOME/Library/Application Support/com.nckrtl.operator/models/huggingface/hub")
fi
staging=${OPERATOR_PUBLISH_STAGING:-$HOME/.cache/operator-publish}
hub=${HF_ENDPOINT:-https://huggingface.co}
prefix=${prefix#/}; prefix=${prefix%/}
max_put=$((5 * 1024 * 1024 * 1024 - 5 * 1024 * 1024))

die() { printf 'publish-models: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }

# --- Credentials (read, never sourced or printed) ---
credentials=${R2_CREDENTIALS:-$HOME/.config/r2/credentials}
account_id="" access_key_id="" secret_access_key="" bucket="" file_endpoint="" public_base=""
have_credentials=0
if [[ -f $credentials ]]; then
  while IFS='=' read -r name value || [[ -n $name ]]; do
    name=$(printf '%s' "$name" | sed -e 's/^[[:space:]]*//' -e 's/^export[[:space:]]*//' -e 's/[[:space:]]*$//')
    value=$(printf '%s' "$value" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/")
    case $name in
      R2_ACCOUNT_ID) account_id=$value ;;
      R2_ACCESS_KEY_ID) access_key_id=$value ;;
      R2_SECRET_ACCESS_KEY) secret_access_key=$value ;;
      R2_BUCKET) bucket=$value ;;
      R2_ENDPOINT) file_endpoint=$value ;;
      R2_PUBLIC_BASE) public_base=$value ;;
    esac
  done < "$credentials"
  [[ -n $account_id && -n $access_key_id && -n $secret_access_key && -n $bucket ]] \
    || die "$credentials needs R2_ACCOUNT_ID, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY and R2_BUCKET"
  [[ $(stat -f %Lp "$credentials") =~ ^[67]00$ ]] || say "warning: $credentials is readable by others; run chmod 600 on it"
  have_credentials=1
elif [[ $dry == 0 ]]; then
  die "no credentials: create $credentials (see --help)"
fi
endpoint=${R2_ENDPOINT:-${file_endpoint:-https://$account_id.r2.cloudflarestorage.com}}
endpoint=${endpoint%/}
# The public address the app uses: MODEL_BASE_URL, else <R2_PUBLIC_BASE>/<prefix>.
public=${MODEL_BASE_URL:-}
[[ -z $public && -n $public_base ]] && public=${public_base%/}/$prefix
public=${public%/}

# curl with the R2 key. The key comes from a pipe (-K), so it is not in the process list.
s3() {
  curl -sS --aws-sigv4 "aws:amz:auto:s3" -K <(printf 'user = "%s:%s"\n' "$access_key_id" "$secret_access_key") "$@"
}
s3_url() { printf '%s/%s/%s' "$endpoint" "$bucket" "$1"; }
public_url() { printf '%s/%s' "$public" "${1#"$prefix"/}"; }

# HEAD → "<status> <content-length> <x-amz-meta-sha256>". <key> is the bucket key; the public
# address leaves out the prefix (it is part of the public base).
head_object() {
  local headers
  if [[ $2 == s3 ]]; then
    headers=$(s3 -I -o /dev/null -D - "$(s3_url "$1")" 2>/dev/null) || true
  else
    headers=$(curl -sS -I -o /dev/null -D - "$(public_url "$1")" 2>/dev/null) || true
  fi
  printf '%s\n' "$headers" | tr -d '\r' | awk '
    toupper($1) ~ /^HTTP\// { status = $2 }
    tolower($1) == "content-length:" { length_ = $2 }
    tolower($1) == "x-amz-meta-sha256:" { sha = $2 }
    END { printf "%s %s %s\n", (status ? status : "000"), (length_ ? length_ : "-"), (sha ? sha : "-") }'
}

human() { awk -v b="$1" 'BEGIN { if (b >= 1e9) printf "%.2f GB", b / 1e9; else if (b >= 1e6) printf "%.1f MB", b / 1e6; else printf "%.1f kB", b / 1e3 }'; }
sha_of() { shasum -a 256 "$1" | cut -d' ' -f1; }
size_of() { stat -L -f %z "$1"; }

# Finds a verified local copy of a file: a hub cache, else the staging folder, else downloads it
# from Hugging Face into staging. Prints its path.
local_copy() {  # <repo> <revision> <path> <size> <sha256>
  local repo=$1 revision=$2 path=$3 size=$4 sha=$5 dir candidate
  for dir in "${sources[@]}"; do
    candidate="$dir/models--${repo//\//--}/snapshots/$revision/$path"
    if [[ -e $candidate && $(size_of "$candidate") == "$size" && $(sha_of "$candidate") == "$sha" ]]; then
      printf '%s\n' "$candidate"; return
    fi
  done
  candidate="$staging/$repo/$revision/$path"
  if [[ -e $candidate && $(size_of "$candidate") == "$size" && $(sha_of "$candidate") == "$sha" ]]; then
    printf '%s\n' "$candidate"; return
  fi
  [[ $dry == 1 ]] && { printf 'download\n'; return; }
  mkdir -p "$(dirname "$candidate")"
  say "    downloading from Hugging Face" >&2
  curl -fL -sS --retry 3 -C - -o "$candidate.part" "$hub/$repo/resolve/$revision/$path" || die "could not download $repo/$path from Hugging Face"
  [[ $(size_of "$candidate.part") == "$size" && $(sha_of "$candidate.part") == "$sha" ]] \
    || { rm -f "$candidate.part"; die "$repo/$path from Hugging Face does not match the manifest"; }
  mv "$candidate.part" "$candidate"
  printf '%s\n' "$candidate"
}

# Reads the object back: HEAD (size, stored hash), a range request (the app resumes with them)
# and the whole file hashed. Public address when MODEL_BASE_URL is set, else the S3 API.
verify_remote() {  # <key> <size> <sha256>
  local key=$1 size=$2 sha=$3 via got status length meta range
  via=s3; [[ -n $public ]] && via=public
  read -r status length meta < <(head_object "$key" "$via")
  [[ $status == 200 && $length == "$size" ]] || die "$key: HEAD through $via answered $status with $length bytes, want 200 with $size"
  [[ $via == public || $meta == "$sha" ]] || die "$key: stored sha256 is $meta, want $sha"
  if [[ $via == public ]]; then
    range=$(curl -sS -o /dev/null -w '%{http_code} %{size_download}' -r 0-1023 "$(public_url "$key")") || die "$key: range request through $via failed"
    got=$(curl -sS -f "$(public_url "$key")" | shasum -a 256 | cut -d' ' -f1) || die "$key: download through $via failed"
  else
    range=$(s3 -o /dev/null -w '%{http_code} %{size_download}' -r 0-1023 "$(s3_url "$key")") || die "$key: range request through $via failed"
    got=$(s3 -f "$(s3_url "$key")" | shasum -a 256 | cut -d' ' -f1) || die "$key: download through $via failed"
  fi
  local want_range="206 $(( size < 1024 ? size : 1024 ))"
  [[ $range == "$want_range" ]] || die "$key: a range request through $via answered \"$range\", want \"$want_range\""
  [[ $got == "$sha" ]] || die "$key: the file read back through $via hashes to $got, want $sha"
  say "    verified through $via: size, range request, SHA-256"
}

upload() {  # <key> <file> <sha256>
  s3 --fail-with-body -o /dev/null -X PUT -T "$2" \
    -H "x-amz-content-sha256: $3" -H "x-amz-meta-sha256: $3" \
    -H "Content-Type: application/octet-stream" -H "Cache-Control: public, max-age=31536000, immutable" \
    "$(s3_url "$1")" || die "$1: upload failed"
}

# --- The files ---
list=$(python3 - "$manifest" "${models[@]+"${models[@]}"}" <<'PY'
import json, sys
manifest = json.load(open(sys.argv[1]))
wanted = sys.argv[2:]
known = [m["key"] for m in manifest["models"]]
for key in wanted:
    if key not in known:
        sys.exit(f"unknown model {key}; the manifest has {', '.join(known)}")
for m in manifest["models"]:
    if wanted and m["key"] not in wanted:
        continue
    for f in m["files"]:
        print("\t".join([m["key"], m["repo"], m["revision"], f["path"], str(f["size"]), f["sha256"]]))
PY
) || exit 1

say "Bucket: ${bucket:-(no credentials)}, folder $prefix/ · public address: ${public:-(none set; verifying through the S3 API)}"
[[ $dry == 1 ]] && say "Dry run: nothing is uploaded."
uploaded=0 present=0 total_bytes=0
while IFS=$'\t' read -r -u 3 key repo revision path size sha; do
  object="$prefix/models/$repo/$revision/$path"
  say "$key: $path ($(human "$size"))"
  (( size <= max_put )) || die "$object is larger than one R2 PUT allows (5 GiB); add multipart upload"
  remote="no credentials"
  if [[ $have_credentials == 1 ]]; then
    read -r status length meta < <(head_object "$object" s3)
    if [[ $status == 200 && $length == "$size" && $meta == "$sha" ]]; then remote=present
    elif [[ $status == 404 ]]; then remote=missing
    elif [[ $status == 200 ]]; then remote="different ($length bytes, sha256 $meta)"
    else remote="HEAD answered $status"
    fi
  fi
  say "    bucket: $remote"
  if [[ $remote == present ]]; then
    present=$((present + 1))
    [[ $verify_all == 1 && $dry == 0 ]] && verify_remote "$object" "$size" "$sha"
    continue
  fi
  case $remote in
    missing|different*|"no credentials") ;;
    *) die "$object: the bucket cannot be read ($remote); check the credentials and the bucket name" ;;
  esac
  file=$(local_copy "$repo" "$revision" "$path" "$size" "$sha")
  if [[ $file == download ]]; then say "    local copy: none; would download it from Hugging Face"; else say "    local copy: $file (verified)"; fi
  total_bytes=$((total_bytes + size))
  if [[ $dry == 1 ]]; then
    say "    would upload to $object"
    continue
  fi
  say "    uploading to $object"
  upload "$object" "$file" "$sha"
  verify_remote "$object" "$size" "$sha"
  uploaded=$((uploaded + 1))
  if [[ $keep == 0 && $file == "$staging/"* ]]; then rm -f "$file"; fi
done 3<<< "$list"

gb=$(human "$total_bytes")
if [[ $dry == 1 ]]; then say "Dry run done: $gb would be uploaded; $present already present."
else say "Done: $uploaded uploaded ($gb), $present already present."
fi
