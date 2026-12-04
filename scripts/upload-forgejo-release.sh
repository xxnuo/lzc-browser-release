#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
RELEASE_REPO_URL="${RELEASE_REPO_URL:-http://kompiler.lan:3000/xxnuo/lzc-browser-release}"
TARGET_COMMITISH="${TARGET_COMMITISH:-main}"

TAG=""
CHANNEL=""
SRC_DIR=""
METADATA_FILE=""
PLATFORMS_FILTER=""
PUBLISH=0
DRY_RUN=0
TRIGGER_CORP=0
WAIT_CI=0
PRERELEASE_OVERRIDE=""
MODE=""
FILES=()

usage() {
  cat <<'EOF'
Usage:
  scripts/upload-forgejo-release.sh <tag> [--dir <dist/release>] [--channel <release|beta|nightly>] [--publish] [--dry-run]
  scripts/upload-forgejo-release.sh --tag <tag> --file <path> [--file <path> ...] [--publish] [--dry-run]

Uploads LazyCat Browser release artifacts (build-metadata[-ch].json, SHA256SUMS, and all platform
primary + auxiliary packages) to a Forgejo Draft Release, updates the SHA256 asset table, and
optionally publishes the release.

Options:
  --tag <tag>                Release tag (e.g. lzc-v1.0.0, lzc-v1.0.0-beta.1, lzc-v1.0.0-nightly.20261204)
  --channel <ch>             Channel (release|beta|nightly; auto-detected from tag if omitted)
  --dir <dir>                Release artifacts directory (default: dist/release)
  --metadata <path>          Explicit build-metadata[-ch].json path (default: <dir>/build-metadata[-ch].json)
  --platforms <p1,p2|all>    Optional comma-separated platform filter when scanning metadata (default: all present in metadata)
  --file <path>              Upload explicit file(s) instead of scanning metadata (repeatable)
  --repo-url <url>           Forgejo repository URL (default: $RELEASE_REPO_URL or http://kompiler.lan:3000/xxnuo/lzc-browser-release)
  --target-commitish <ref>   Target branch/commit when creating release (default: $TARGET_COMMITISH or main)
  --prerelease               Mark release as prerelease (auto true for beta/nightly, false for release)
  --no-prerelease            Force prerelease=false
  --publish                  Publish draft release after verifying all expected assets are uploaded
  --trigger-corp             After --publish succeeds, trigger Jenkins corp publish via trigger-ci.sh
  --wait-ci                  When used with --trigger-corp, wait for Jenkins build completion
  --dry-run                  Validate inputs and print planned Forgejo release & asset uploads without calling API
  -h, --help                 Show this help

Environment variables:
  RELEASE_REPO_URL   Target Forgejo repo URL (default: http://kompiler.lan:3000/xxnuo/lzc-browser-release)
  TARGET_COMMITISH   Branch/commit for new release tag (default: main)
  FORGEJO_TOKEN      Forgejo API token (fallback: ~/.git-credentials)
EOF
}

normalize_channel() {
  local raw="${1,,}"
  case "${raw}" in
    release|stable) echo "release" ;;
    beta|testing) echo "beta" ;;
    nightly|dev|development|canary) echo "nightly" ;;
    *)
      echo "ERROR: Invalid channel '${raw}', expected release|beta|nightly." >&2
      exit 2
      ;;
  esac
}

detect_channel_from_tag() {
  local tag="$1"
  case "${tag}" in
    *-beta.*|*-beta) echo "beta" ;;
    *-nightly.*|*-nightly) echo "nightly" ;;
    *) echo "release" ;;
  esac
}

if [[ $# -eq 0 ]]; then
  usage
  exit 0
fi

if [[ "$1" != -* ]]; then
  TAG="$1"
  shift
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag) TAG="$2"; shift 2 ;;
    --channel) CHANNEL="$2"; shift 2 ;;
    --dir)
      if [[ -n "${MODE}" && "${MODE}" != "dir" ]]; then
        echo "ERROR: --dir and --file are mutually exclusive." >&2
        exit 2
      fi
      MODE="dir"
      SRC_DIR="$2"
      shift 2
      ;;
    --metadata) METADATA_FILE="$2"; shift 2 ;;
    --platforms|--platform) PLATFORMS_FILTER="$2"; shift 2 ;;
    --file)
      if [[ -n "${MODE}" && "${MODE}" != "file" ]]; then
        echo "ERROR: --dir and --file are mutually exclusive." >&2
        exit 2
      fi
      MODE="file"
      FILES+=("$2")
      shift 2
      ;;
    --repo-url) RELEASE_REPO_URL="$2"; shift 2 ;;
    --target-commitish) TARGET_COMMITISH="$2"; shift 2 ;;
    --prerelease) PRERELEASE_OVERRIDE="true"; shift ;;
    --no-prerelease) PRERELEASE_OVERRIDE="false"; shift ;;
    --publish) PUBLISH=1; shift ;;
    --trigger-corp) TRIGGER_CORP=1; shift ;;
    --wait-ci) WAIT_CI=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "${TAG}" ]]; then
  echo "ERROR: Release tag is required (pass <tag> or --tag <tag>)." >&2
  usage >&2
  exit 2
fi

if [[ "${TRIGGER_CORP}" -eq 1 && "${PUBLISH}" -ne 1 ]]; then
  echo "ERROR: --trigger-corp requires --publish (CI pulls published Forgejo releases without FORGEJO_TOKEN)." >&2
  exit 2
fi

if [[ -z "${CHANNEL}" ]]; then
  CHANNEL="$(detect_channel_from_tag "${TAG}")"
else
  CHANNEL="$(normalize_channel "${CHANNEL}")"
fi

if [[ -z "${PRERELEASE_OVERRIDE}" ]]; then
  if [[ "${CHANNEL}" == "release" ]]; then
    PRERELEASE="false"
  else
    PRERELEASE="true"
  fi
else
  PRERELEASE="${PRERELEASE_OVERRIDE}"
fi

if [[ -z "${MODE}" ]]; then
  MODE="dir"
fi
if [[ "${MODE}" == "dir" && -z "${SRC_DIR}" ]]; then
  SRC_DIR="${ROOT_DIR}/dist/release"
fi

run_python() {
  if command -v uv >/dev/null 2>&1 && [[ -f "${ROOT_DIR}/pyproject.toml" ]]; then
    uv run python "$@"
  else
    python3 "$@"
  fi
}

FORGEJO_AUTH_HEADER=""
resolve_token() {
  if [[ -n "${FORGEJO_TOKEN:-}" ]]; then
    FORGEJO_AUTH_HEADER="token ${FORGEJO_TOKEN}"
    return 0
  fi
  FORGEJO_AUTH_HEADER="$(run_python - "${RELEASE_REPO_URL}" <<'PY'
import base64, pathlib, sys, urllib.parse

repo_url = urllib.parse.urlparse(sys.argv[1])
target_netloc = repo_url.netloc
target_host = repo_url.hostname
creds = pathlib.Path.home() / ".git-credentials"
if not creds.exists():
    sys.exit(1)

for raw in creds.read_text(encoding="utf-8").splitlines():
    line = raw.strip()
    if not line or line.startswith("#"):
        continue
    parsed = urllib.parse.urlparse(line)
    cred_netloc = urllib.parse.unquote(parsed.netloc.split("@")[-1])
    cred_host = cred_netloc.rsplit(":", 1)[0] if ":" in cred_netloc else cred_netloc
    if cred_netloc == target_netloc or cred_host == target_host:
        if parsed.password:
            user = urllib.parse.unquote(parsed.username or "")
            pw = urllib.parse.unquote(parsed.password)
            is_pat = len(pw) == 40 and all(c in "0123456789abcdef" for c in pw.lower())
            if user and not is_pat:
                b64 = base64.b64encode(f"{user}:{pw}".encode("utf-8")).decode("ascii")
                sys.stdout.write(f"Basic {b64}")
            else:
                sys.stdout.write(f"token {pw}")
            sys.exit(0)
sys.exit(1)
PY
  )" || true
  if [[ -z "${FORGEJO_AUTH_HEADER}" ]]; then
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "[dry-run][warn] FORGEJO_TOKEN not set and no matching credential in ~/.git-credentials (ignored in dry-run)." >&2
      return 0
    fi
    echo "ERROR: FORGEJO_TOKEN is not set and no matching credential found in ~/.git-credentials." >&2
    exit 1
  fi
}

API_BASE="$(run_python - "${RELEASE_REPO_URL}" <<'PY'
import sys, urllib.parse
u = urllib.parse.urlparse(sys.argv[1].rstrip("/"))
parts = [p for p in u.path.split("/") if p]
if len(parts) != 2:
    raise SystemExit(f"Invalid repo URL: {sys.argv[1]}")
owner, repo = parts
if repo.endswith(".git"):
    repo = repo[:-4]
print(f"{u.scheme}://{u.netloc}/api/v1/repos/{owner}/{repo}")
PY
)"

STAGE_DIR=""
cleanup() {
  if [[ -n "${STAGE_DIR}" && -d "${STAGE_DIR}" ]]; then
    rm -rf "${STAGE_DIR}"
  fi
}
trap cleanup EXIT

EXPECTED_ASSETS=()
collect_files() {
  case "${MODE}" in
    dir)
      if [[ ! -d "${SRC_DIR}" ]]; then
        echo "ERROR: Directory not found: ${SRC_DIR}" >&2
        exit 1
      fi
      SRC_DIR="$(realpath "${SRC_DIR}")"
      if [[ -z "${METADATA_FILE}" ]]; then
        if [[ "${CHANNEL}" == "release" ]]; then
          METADATA_FILE="${SRC_DIR}/build-metadata.json"
        else
          METADATA_FILE="${SRC_DIR}/build-metadata-${CHANNEL}.json"
        fi
      fi
      if [[ ! -f "${METADATA_FILE}" ]]; then
        echo "ERROR: Build metadata not found: ${METADATA_FILE}" >&2
        exit 1
      fi
      METADATA_FILE="$(realpath "${METADATA_FILE}")"

      STAGE_DIR="${ROOT_DIR}/.tmp/upload-forgejo-$$"
      mkdir -p "${STAGE_DIR}"
      local meta_basename
      meta_basename="$(basename "${METADATA_FILE}")"
      local upload_metadata="${METADATA_FILE}"
      local filtered_metadata="${STAGE_DIR}/${meta_basename}"
      local upload_sums=""
      local filtered_sums="${STAGE_DIR}/SHA256SUMS"
      local src_sums=""
      if [[ -f "${SRC_DIR}/SHA256SUMS" ]]; then
        src_sums="${SRC_DIR}/SHA256SUMS"
      fi

      mapfile -t META_ARTIFACTS < <(run_python - "${METADATA_FILE}" "${PLATFORMS_FILTER}" "${filtered_metadata}" "${src_sums}" "${filtered_sums}" "${SRC_DIR}" <<'PY'
import hashlib
import json
import os
import sys

meta_path, platforms_filter, filtered_meta_out, src_sums_path, filtered_sums_out, src_dir = sys.argv[1:7]
with open(meta_path, "r", encoding="utf-8") as f:
    data = json.load(f)

platforms_filter = platforms_filter.strip()
seen = set()
selected_files = []
platforms = data.get("platforms") or {}
is_filtered = bool(platforms_filter and platforms_filter != "all")
if not is_filtered:
    selected = sorted(platforms.keys())
else:
    selected = [p.strip() for p in platforms_filter.split(",") if p.strip()]
    missing = [p for p in selected if p not in platforms]
    if missing:
        raise SystemExit(f"ERROR: Requested platform(s) not present in {meta_path}: {', '.join(missing)}")

for plat in selected:
    entry = platforms[plat]
    if not isinstance(entry, dict):
        continue
    candidates = []
    if isinstance(entry.get("file"), str) and entry["file"]:
        candidates.append(entry["file"])
    for key in ("artifacts", "auxiliary_artifacts"):
        items = entry.get(key) or []
        if isinstance(items, list):
            for item in items:
                if isinstance(item, str) and item:
                    candidates.append(item)
    for name in candidates:
        if name not in seen:
            seen.add(name)
            selected_files.append(name)

if is_filtered:
    filtered_data = dict(data)
    filtered_data["platforms"] = {plat: platforms[plat] for plat in selected}
    with open(filtered_meta_out, "w", encoding="utf-8") as f:
        json.dump(filtered_data, f, indent=2)
        f.write("\n")

if src_sums_path:
    existing_sums = {}
    with open(src_sums_path, "r", encoding="utf-8") as f:
        for raw in f:
            line = raw.strip()
            if not line:
                continue
            parts = line.split(None, 1)
            if len(parts) == 2:
                existing_sums[parts[1].strip().lstrip("*")] = parts[0].strip().lower()
    out_lines = []
    for name in sorted(os.path.basename(n) for n in selected_files):
        digest = existing_sums.get(name)
        if not digest:
            fpath = os.path.join(src_dir, name)
            if os.path.isfile(fpath):
                h = hashlib.sha256()
                with open(fpath, "rb") as af:
                    for chunk in iter(lambda: af.read(1024 * 1024), b""):
                        h.update(chunk)
                digest = h.hexdigest().lower()
        if digest:
            out_lines.append(f"{digest}  {name}\n")
    with open(filtered_sums_out, "w", encoding="utf-8") as f:
        f.writelines(out_lines)

for name in selected_files:
    print(name)
PY
      )

      if [[ -f "${filtered_metadata}" ]]; then
        upload_metadata="${filtered_metadata}"
      fi
      FILES+=("${upload_metadata}")
      EXPECTED_ASSETS+=("${meta_basename}")

      if [[ -f "${filtered_sums}" ]]; then
        upload_sums="${filtered_sums}"
        FILES+=("${upload_sums}")
        EXPECTED_ASSETS+=("SHA256SUMS")
      fi

      for name in "${META_ARTIFACTS[@]}"; do
        [[ -n "${name}" ]] || continue
        local path="${name}"
        if [[ "${path}" != /* ]]; then
          path="${SRC_DIR}/${name}"
        fi
        if [[ ! -f "${path}" ]]; then
          echo "ERROR: Artifact listed in ${METADATA_FILE} not found: ${path}" >&2
          exit 1
        fi
        FILES+=("$(realpath "${path}")")
        EXPECTED_ASSETS+=("$(basename "${path}")")
      done
      ;;
    file)
      for f in "${FILES[@]}"; do
        if [[ ! -f "${f}" ]]; then
          echo "ERROR: File not found: ${f}" >&2
          exit 1
        fi
        EXPECTED_ASSETS+=("$(basename "${f}")")
      done
      ;;
  esac

  if [[ "${#FILES[@]}" -eq 0 ]]; then
    echo "ERROR: No files selected to upload." >&2
    exit 1
  fi
}

resolve_token
collect_files

if [[ "${DRY_RUN}" -eq 1 ]]; then
  echo "[dry-run] Forgejo API: ${API_BASE}"
  echo "[dry-run] Release tag: ${TAG} (channel=${CHANNEL}, prerelease=${PRERELEASE}, commitish=${TARGET_COMMITISH}, publish=${PUBLISH})"
  echo "[dry-run] Files to upload (${#FILES[@]}):"
  for filepath in "${FILES[@]}"; do
    size="$(wc -c < "${filepath}" | tr -d '[:space:]')"
    echo "  - $(basename "${filepath}") (${size} bytes) <- ${filepath}"
  done
  if [[ "${TRIGGER_CORP}" -eq 1 ]]; then
    TRIGGER_ARGS=(--target corp --channel "${CHANNEL}" --tag "${TAG}" --action publish --local-dry-run)
    [[ "${WAIT_CI}" -eq 1 ]] && TRIGGER_ARGS+=(--wait)
    "${SCRIPT_DIR}/trigger-ci.sh" "${TRIGGER_ARGS[@]}"
  fi
  exit 0
fi

RELEASE_JSON="$(FORGEJO_AUTH_HEADER="${FORGEJO_AUTH_HEADER}" run_python - "${API_BASE}" "${TAG}" "${TARGET_COMMITISH}" "${PRERELEASE}" <<'PY'
import json, os, sys, urllib.error, urllib.parse, urllib.request

api_base, tag, commitish, prerelease_str = sys.argv[1:5]
prerelease = prerelease_str.lower() == "true"
headers = {"Authorization": os.environ["FORGEJO_AUTH_HEADER"], "Accept": "application/json"}

def request_json(method, url, payload=None):
    data = None if payload is None else json.dumps(payload).encode()
    req_headers = dict(headers)
    if data is not None:
        req_headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode())

release = None
tag_url = f"{api_base}/releases/tags/{urllib.parse.quote(tag, safe='')}"
try:
    release = request_json("GET", tag_url)
except urllib.error.HTTPError as e:
    if e.code != 404:
        raise

if release is None:
    page = 1
    while True:
        items = request_json("GET", f"{api_base}/releases?limit=50&page={page}")
        if not items:
            break
        for item in items:
            if item.get("tag_name") == tag:
                release = item
                break
        if release is not None or len(items) < 50:
            break
        page += 1

if release is None:
    release = request_json(
        "POST",
        f"{api_base}/releases",
        {
            "tag_name": tag,
            "target_commitish": commitish,
            "name": tag,
            "body": "",
            "draft": True,
            "prerelease": prerelease,
        },
    )

print(json.dumps({"id": release["id"], "draft": release.get("draft", False), "body": release.get("body", "")}))
PY
)"

RELEASE_ID="$(run_python -c 'import json,sys; print(json.loads(sys.argv[1])["id"])' "${RELEASE_JSON}")"
echo "[forgejo] Target release: ${TAG} (id=${RELEASE_ID}, channel=${CHANNEL}, prerelease=${PRERELEASE})"

EXISTING_ASSETS_JSON="$(FORGEJO_AUTH_HEADER="${FORGEJO_AUTH_HEADER}" run_python - "${API_BASE}" "${RELEASE_ID}" <<'PY'
import os, sys, urllib.request
api_base, rid = sys.argv[1:3]
req = urllib.request.Request(
    f"{api_base}/releases/{rid}/assets",
    headers={"Authorization": os.environ["FORGEJO_AUTH_HEADER"], "Accept": "application/json"},
)
with urllib.request.urlopen(req, timeout=30) as resp:
    sys.stdout.write(resp.read().decode())
PY
)"

UPLOADED_RECORDS=()
for filepath in "${FILES[@]}"; do
  filename="$(basename "${filepath}")"
  old_id="$(run_python - "${EXISTING_ASSETS_JSON}" "${filename}" <<'PY'
import json, sys
assets = json.loads(sys.argv[1])
name = sys.argv[2]
for a in assets:
    if a.get("name") == name:
        print(a["id"])
        break
PY
  )"
  if [[ -n "${old_id}" ]]; then
    echo "[forgejo] Deleting existing asset ${filename} (id=${old_id})..."
    FORGEJO_AUTH_HEADER="${FORGEJO_AUTH_HEADER}" run_python - "${API_BASE}" "${RELEASE_ID}" "${old_id}" <<'PY'
import os, sys, urllib.request
api_base, rid, aid = sys.argv[1:4]
req = urllib.request.Request(
    f"{api_base}/releases/{rid}/assets/{aid}",
    headers={"Authorization": os.environ["FORGEJO_AUTH_HEADER"]},
    method="DELETE",
)
with urllib.request.urlopen(req, timeout=30) as resp:
    resp.read()
PY
  fi

  sha="$(sha256sum "${filepath}" | awk '{print $1}')"
  size="$(wc -c < "${filepath}" | tr -d '[:space:]')"
  echo "[forgejo] Uploading ${filename} (${size} bytes, sha256=${sha})..."
  encoded_name="$(run_python -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "${filename}")"
  curl -fsS --max-time 600 -X POST \
    -H "Authorization: ${FORGEJO_AUTH_HEADER}" \
    -F "attachment=@${filepath}" \
    "${API_BASE}/releases/${RELEASE_ID}/assets?name=${encoded_name}" >/dev/null
  UPLOADED_RECORDS+=("${filename}|${sha}|${size}")
done

FORGEJO_AUTH_HEADER="${FORGEJO_AUTH_HEADER}" RELEASE_JSON="${RELEASE_JSON}" run_python - "${API_BASE}" "${RELEASE_ID}" "${PUBLISH}" "${PRERELEASE}" "${EXPECTED_ASSETS[@]}" -- "${UPLOADED_RECORDS[@]}" <<'PY'
import json, os, re, sys, urllib.request

args = sys.argv[1:]
sep = args.index("--")
api_base, rid, publish_flag, prerelease_flag = args[0], args[1], args[2] == "1", args[3].lower() == "true"
expected_assets = args[4:sep]
uploaded_raw = args[sep + 1:]

headers = {"Authorization": os.environ["FORGEJO_AUTH_HEADER"], "Accept": "application/json"}

def request_json(method, url, payload=None):
    data = None if payload is None else json.dumps(payload).encode()
    req_headers = dict(headers)
    if data is not None:
        req_headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode())

current_assets = request_json("GET", f"{api_base}/releases/{rid}/assets")
asset_map = {a["name"]: a for a in current_assets}

old_body = json.loads(os.environ["RELEASE_JSON"]).get("body") or ""
checksums = {}
for line in old_body.splitlines():
    m = re.match(r"^\|\s*`?([^|`\s]+)`?\s*\|\s*([0-9a-f]{64})\s*\|\s*(\d+)\s*\|$", line.strip())
    if m:
        name, sha, size = m.groups()
        if name in asset_map:
            checksums[name] = (sha, int(size))

for rec in uploaded_raw:
    name, sha, size = rec.split("|", 2)
    if name in asset_map:
        checksums[name] = (sha, int(size))

rows = [
    "| File | SHA256 | Size (bytes) |",
    "| --- | --- | ---: |",
]
for name in sorted(asset_map.keys()):
    size = asset_map[name].get("size", 0)
    sha = checksums.get(name, ("-", size))[0]
    rows.append(f"| `{name}` | {sha} | {size} |")

new_body = "\n".join(rows)
patch_payload = {"body": new_body, "prerelease": prerelease_flag}

if publish_flag:
    missing = [name for name in expected_assets if name not in asset_map]
    if missing:
        request_json("PATCH", f"{api_base}/releases/{rid}", patch_payload)
        raise SystemExit(f"Cannot publish draft release; missing expected assets: {', '.join(missing)}")
    patch_payload["draft"] = False

updated = request_json("PATCH", f"{api_base}/releases/{rid}", patch_payload)
print(f"[forgejo] Release {updated.get('tag_name')} updated (draft={updated.get('draft')}, prerelease={updated.get('prerelease')}, assets={len(asset_map)})")
PY

if [[ "${TRIGGER_CORP}" -eq 1 ]]; then
  TRIGGER_ARGS=(--target corp --channel "${CHANNEL}" --tag "${TAG}" --action publish)
  [[ "${WAIT_CI}" -eq 1 ]] && TRIGGER_ARGS+=(--wait)
  "${SCRIPT_DIR}/trigger-ci.sh" "${TRIGGER_ARGS[@]}"
fi
