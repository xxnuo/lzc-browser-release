#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

TARGET="${TARGET:-corp}"
ACTION="${ACTION:-publish}"
CHANNEL="${CHANNEL:-auto}"
VERSION_SELECT="${VERSION_SELECT:-latest}"
RELEASE_TAG="${RELEASE_TAG:-}"
VERSION="${VERSION:-}"
PLATFORMS="${PLATFORMS:-all}"
ROLLOUT_PERCENT="${ROLLOUT_PERCENT:-100}"
MIN_REQUIRED_VERSION="${MIN_REQUIRED_VERSION:-}"
CLEAR_MIN_REQUIRED_VERSION="${CLEAR_MIN_REQUIRED_VERSION:-false}"
NOTES_ZH="${NOTES_ZH:-}"
NOTES_EN="${NOTES_EN:-}"
DRY_RUN="${DRY_RUN:-false}"
KEEP_VERSIONS="${KEEP_VERSIONS:-${LZC_KEEP_VERSIONS:-}}"
USE_WORKSPACE_DIST="${USE_WORKSPACE_DIST:-false}"
RELEASE_REPO_URL="${RELEASE_REPO_URL:-http://kompiler.lan:3000/xxnuo/lzc-browser-release}"
LZC_BROWSER_UPDATE_SIGNING_KEY="${LZC_BROWSER_UPDATE_SIGNING_KEY:-}"
LZC_UPDATE_PUBKEY="${LZC_UPDATE_PUBKEY:-}"

usage() {
  cat <<'EOF'
Usage:
  scripts/ci-release.sh

Unified CI release entrypoint driven by environment variables (Jenkins or local):
  TARGET                       corp | cos (default: corp)
  ACTION                       publish | stage | promote | purge (default: publish)
  CHANNEL                      auto | release | beta | nightly (default: auto)
  VERSION_SELECT               latest | prev (auto-select tag from Forgejo when RELEASE_TAG/VERSION empty; default: latest)
  RELEASE_TAG                  Forgejo release tag (e.g. lzc-v1.0.0, lzc-v1.0.0-nightly.20261204)
  VERSION                      Version X.Y.Z (auto-detected from RELEASE_TAG or metadata if empty)
  PLATFORMS                    "all" or comma-separated list (default: all)
  ROLLOUT_PERCENT              0..100 (default: 100)
  MIN_REQUIRED_VERSION         Optional mandatory minimum version
  CLEAR_MIN_REQUIRED_VERSION   true | false (promote only, default: false)
  NOTES_ZH / NOTES_EN          Optional release notes
  DRY_RUN                      true | false (default: false)
  KEEP_VERSIONS                Override kept versions per channel (default: 1 for cos, 3 for corp; 0 disables pruning)
  USE_WORKSPACE_DIST           true | false (use local dist/release or WORK_DIST_DIR instead of Forgejo download)
  WORK_DIST_DIR                Optional local artifacts directory when USE_WORKSPACE_DIST=true
  RELEASE_REPO_URL             Forgejo release repo URL (default: http://kompiler.lan:3000/xxnuo/lzc-browser-release)
  FORGEJO_TOKEN                Optional Forgejo API token (not required for published releases; falls back to ~/.git-credentials)
  TESTFLIGHT_API_TOKEN         Optional CDN refresh token for TARGET=cos
  LZC_BROWSER_UPDATE_SIGNING_KEY REQUIRED Ed25519 privkey (raw base64 or file path; injected via Jenkins credential)
  LZC_UPDATE_PUBKEY            Optional Ed25519 pubkey path/b64 (default: keys/lzc-update-ed25519.pub)
  LZC_CORP_SSH_DEST            Optional corp SSH target override (default: root@192.168.1.189)
  LZC_CORP_SSH_PORT            Optional corp SSH port override (default: 2022)
  LZC_CORP_REMOTE_DIR          Optional corp remote base dir override (default: /mnt/dl/lzc-browser)
  LZC_CORP_FORCE_SSH           Set to 1 to force scp/ssh even if REMOTE_DIR is locally writable
  LZC_COS_BUCKET               Optional COS bucket prefix override
  LZC_BASE_URL                 Optional public/corp download base URL override
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

is_true() {
  case "${1,,}" in
    1|true|yes|on) return 0 ;;
    *) return 1 ;;
  esac
}

normalize_channel() {
  local raw="${1,,}"
  case "${raw}" in
    auto) echo "auto" ;;
    release|stable) echo "release" ;;
    beta|testing) echo "beta" ;;
    nightly|dev|development|canary) echo "nightly" ;;
    *)
      echo "ERROR: Invalid CHANNEL '${raw}', expected auto|release|beta|nightly." >&2
      exit 2
      ;;
  esac
}

case "${TARGET}" in
  corp|cos) ;;
  *)
    echo "ERROR: Invalid TARGET '${TARGET}', expected corp|cos." >&2
    exit 2
    ;;
esac

case "${ACTION}" in
  publish|stage|promote|purge) ;;
  *)
    echo "ERROR: Invalid ACTION '${ACTION}', expected publish|stage|promote|purge." >&2
    exit 2
    ;;
esac

case "${VERSION_SELECT}" in
  latest|prev) ;;
  *)
    echo "ERROR: Invalid VERSION_SELECT '${VERSION_SELECT}', expected latest|prev." >&2
    exit 2
    ;;
esac

CHANNEL="$(normalize_channel "${CHANNEL}")"
RELEASE_REPO_URL="${RELEASE_REPO_URL%.git}"
RELEASE_REPO_URL="${RELEASE_REPO_URL%/}"

# Handle ACTION=purge early (never requires Forgejo download, signing key, or lzc-manifest-tool).
if [[ "${ACTION}" == "purge" ]]; then
  if [[ "${CHANNEL}" != "nightly" && "${CHANNEL}" != "beta" ]]; then
    echo "ERROR: ACTION=purge only allows CHANNEL=nightly or CHANNEL=beta (got '${CHANNEL}'); refusing to purge release." >&2
    exit 2
  fi

  BASE_URL="${LZC_BASE_URL:-}"
  if [[ -z "${BASE_URL}" ]]; then
    if [[ "${TARGET}" == "corp" ]]; then
      BASE_URL="http://dl.corp.linakesi.cn/lzc-browser"
    else
      BASE_URL="https://dl.lazycat.cloud/lzc-browser"
    fi
  fi
  BASE_URL="${BASE_URL%/}"

  echo "[ci-release] Purge configuration:"
  echo "  TARGET:   ${TARGET}"
  echo "  CHANNEL:  ${CHANNEL}"
  echo "  DRY_RUN:  ${DRY_RUN}"
  echo "  BASE_URL: ${BASE_URL}"

  if [[ "${TARGET}" == "cos" ]]; then
    COS_BUCKET="${LZC_COS_BUCKET:-cos://lzc-download-1301583638/lzc-browser}"
    COS_BUCKET="${COS_BUCKET%/}"
    if ! is_true "${DRY_RUN}" && ! command -v coscli >/dev/null 2>&1; then
      echo "ERROR: coscli not found in PATH (required for TARGET=cos)." >&2
      exit 1
    fi

    for sub in "releases/${CHANNEL}/" "latest/${CHANNEL}/"; do
      cos_prefix="${COS_BUCKET}/${sub}"
      if is_true "${DRY_RUN}"; then
        echo "[dry-run] coscli rm ${cos_prefix} -r -f"
      else
        echo "[purge] Removing ${cos_prefix}..."
        coscli rm "${cos_prefix}" -r -f
      fi
    done

    CDN_PAYLOAD='{"Dirs":[{"Url":"https://dl.lazycat.cloud/lzc-browser/latest"},{"Url":"https://dl.lazycatcloud.com/lzc-browser/latest"},{"Url":"https://dl.lazycatmicroserver.com/lzc-browser/latest"}]}'
    if is_true "${DRY_RUN}"; then
      echo "[dry-run] POST https://testflight.lazycat.cloud/api/cdn/refresh payload=${CDN_PAYLOAD}"
    elif [[ -n "${TESTFLIGHT_API_TOKEN:-}" ]]; then
      echo "[purge] Refreshing CDN cache..."
      curl -fsS -X POST \
        -H 'Content-Type: application/json' \
        -H "Authorization: Bearer ${TESTFLIGHT_API_TOKEN}" \
        'https://testflight.lazycat.cloud/api/cdn/refresh' \
        --data-raw "${CDN_PAYLOAD}"
      echo ""
    else
      echo "[warn] TESTFLIGHT_API_TOKEN is empty; skipping CDN refresh." >&2
    fi

    if ! is_true "${DRY_RUN}"; then
      probe_url="${BASE_URL}/latest/${CHANNEL}/linux-x64.json?t=$(date +%s)"
      probe_code="$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 "${probe_url}" || echo 000)"
      echo "[purge] Live probe ${probe_url} -> HTTP ${probe_code}"
    fi
  else
    REMOTE_DIR="${LZC_CORP_REMOTE_DIR:-/mnt/dl/lzc-browser}"
    REMOTE_DIR="${REMOTE_DIR%/}"
    if [[ -z "${REMOTE_DIR}" || "${REMOTE_DIR}" == "/" ]]; then
      echo "ERROR: Refusing unsafe LZC_CORP_REMOTE_DIR='${REMOTE_DIR}'." >&2
      exit 2
    fi

    SSH_DEST="${LZC_CORP_SSH_DEST:-root@192.168.1.189}"
    SSH_PORT="${LZC_CORP_SSH_PORT:-2022}"
    USE_LOCAL=0
    if [[ "${LZC_CORP_FORCE_SSH:-0}" != "1" ]]; then
      if [[ -d "${REMOTE_DIR}" && -w "${REMOTE_DIR}" ]]; then
        USE_LOCAL=1
      elif [[ ! -d "${REMOTE_DIR}" && -d "$(dirname "${REMOTE_DIR}")" && -w "$(dirname "${REMOTE_DIR}")" ]]; then
        USE_LOCAL=1
      fi
    fi

    rel_ch_dir="${REMOTE_DIR}/releases/${CHANNEL}"
    lat_ch_dir="${REMOTE_DIR}/latest/${CHANNEL}"
    if [[ "${USE_LOCAL}" -eq 1 ]]; then
      if is_true "${DRY_RUN}"; then
        echo "[dry-run] rm -rf -- ${rel_ch_dir} ${lat_ch_dir}"
      else
        echo "[purge] Removing local corp dirs: ${rel_ch_dir} ${lat_ch_dir}"
        rm -rf -- "${rel_ch_dir}" "${lat_ch_dir}"
      fi
    else
      printf -v q_rel '%q' "${rel_ch_dir}"
      printf -v q_lat '%q' "${lat_ch_dir}"
      if is_true "${DRY_RUN}"; then
        echo "[dry-run] ssh -p ${SSH_PORT} ${SSH_DEST} rm -rf -- ${q_rel} ${q_lat}"
      else
        echo "[purge] Removing remote corp dirs via ssh: ${rel_ch_dir} ${lat_ch_dir}"
        ssh -p "${SSH_PORT}" "${SSH_DEST}" "rm -rf -- ${q_rel} ${q_lat}"
      fi
    fi
  fi

  echo "[ci-release] Purge completed successfully."
  exit 0
fi

# Detect tag from TAG_NAME / GIT_BRANCH when RELEASE_TAG is omitted.
if [[ -z "${RELEASE_TAG}" ]]; then
  RAW_REF="${TAG_NAME:-${GIT_BRANCH:-}}"
  if [[ "${RAW_REF}" == refs/tags/lzc-v* ]]; then
    RELEASE_TAG="${RAW_REF#refs/tags/}"
  elif [[ "${RAW_REF}" == lzc-v* ]]; then
    RELEASE_TAG="${RAW_REF}"
  fi
fi

# Auto-resolve RELEASE_TAG from Forgejo releases when both RELEASE_TAG and VERSION are empty.
if [[ -z "${RELEASE_TAG}" && -z "${VERSION}" ]] && ! is_true "${USE_WORKSPACE_DIST}"; then
  RELEASE_TAG="$(python3 - "${RELEASE_REPO_URL}" "${CHANNEL}" "${VERSION_SELECT}" <<'PY'
import base64
import json
import os
import pathlib
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

repo_url, channel, version_select = sys.argv[1:4]


def resolve_optional_auth_header(url_str: str) -> str:
    env_tok = (os.environ.get("FORGEJO_TOKEN") or "").strip()
    if env_tok:
        return f"token {env_tok}"
    creds = pathlib.Path.home() / ".git-credentials"
    if not creds.is_file():
        return ""
    parsed = urllib.parse.urlparse(url_str)
    for raw in creds.read_text(encoding="utf-8", errors="ignore").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        p = urllib.parse.urlparse(line)
        if p.scheme == parsed.scheme and p.hostname == parsed.hostname and (p.port or "") == (parsed.port or ""):
            if p.username and p.password:
                tok = urllib.parse.unquote(p.password)
                if re.fullmatch(r"[0-9a-fA-F]{40}", tok):
                    return f"token {tok}"
                user = urllib.parse.unquote(p.username)
                basic = base64.b64encode(f"{user}:{tok}".encode("utf-8")).decode("ascii")
                return f"Basic {basic}"
    return ""


parsed_repo = urllib.parse.urlparse(repo_url.rstrip("/"))
repo_path = parsed_repo.path.strip("/")
if repo_path.endswith(".git"):
    repo_path = repo_path[:-4]
api_base = f"{parsed_repo.scheme}://{parsed_repo.netloc}/api/v1/repos/{repo_path}"
auth_header = resolve_optional_auth_header(repo_url)

patterns = {
    "nightly": re.compile(r"^lzc-v(\d+\.\d+\.\d+)-nightly\..+$"),
    "beta": re.compile(r"^lzc-v(\d+\.\d+\.\d+)-beta\..+$"),
    "release": re.compile(r"^lzc-v(\d+\.\d+\.\d+)$"),
}

def match_channel_tag(tag_name: str):
    if channel == "auto":
        for pat in patterns.values():
            m = pat.match(tag_name)
            if m:
                return m.group(1)
        return None
    m = patterns[channel].match(tag_name)
    return m.group(1) if m else None


matched = []
page = 1
while True:
    req_url = f"{api_base}/releases?limit=50&page={page}"
    headers = {"Accept": "application/json"}
    if auth_header:
        headers["Authorization"] = auth_header
    req = urllib.request.Request(req_url, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            items = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", errors="replace")
        raise SystemExit(f"ERROR: Forgejo releases query failed ({e.code}): {body}")
    if not items:
        break
    for item in items:
        if item.get("draft"):
            continue
        tag = str(item.get("tag_name") or "").strip()
        ver = match_channel_tag(tag)
        if not ver:
            continue
        ts = str(item.get("published_at") or item.get("created_at") or "")
        rid = int(item.get("id") or 0)
        matched.append((ts, rid, tag, ver))
    if len(items) < 50:
        break
    page += 1

matched.sort(key=lambda x: (x[0], x[1]), reverse=True)
if not matched:
    raise SystemExit(
        f"ERROR: No published Forgejo releases found for channel '{channel}' at {repo_url}."
    )

recent = ", ".join(x[2] for x in matched[:5])
print(f"[ci-release] Recent '{channel}' releases on Forgejo: {recent}", file=sys.stderr)

if version_select == "latest":
    chosen = matched[0][2]
else:
    if len(matched) < 2:
        raise SystemExit(
            f"ERROR: VERSION_SELECT=prev requires at least 2 published '{channel}' releases on Forgejo, "
            f"but only {len(matched)} found ({matched[0][2]})."
        )
    latest_ver = matched[0][3]
    diff_ver = next((x[2] for x in matched[1:] if x[3] != latest_ver), None)
    chosen = diff_ver if diff_ver else matched[1][2]

print(f"[ci-release] Auto-selected {version_select} tag: {chosen}", file=sys.stderr)
print(chosen)
PY
)"
fi

# Auto-detect CHANNEL and VERSION from RELEASE_TAG when present.
if [[ -n "${RELEASE_TAG}" ]]; then
  if [[ "${RELEASE_TAG}" =~ ^lzc-v([0-9]+\.[0-9]+\.[0-9]+)-nightly\..+$ ]]; then
    [[ "${CHANNEL}" == "auto" ]] && CHANNEL="nightly"
    [[ -z "${VERSION}" ]] && VERSION="${BASH_REMATCH[1]}"
  elif [[ "${RELEASE_TAG}" =~ ^lzc-v([0-9]+\.[0-9]+\.[0-9]+)-beta\..+$ ]]; then
    [[ "${CHANNEL}" == "auto" ]] && CHANNEL="beta"
    [[ -z "${VERSION}" ]] && VERSION="${BASH_REMATCH[1]}"
  elif [[ "${RELEASE_TAG}" =~ ^lzc-v([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
    [[ "${CHANNEL}" == "auto" ]] && CHANNEL="release"
    [[ -z "${VERSION}" ]] && VERSION="${BASH_REMATCH[1]}"
  fi
fi

if [[ "${CHANNEL}" == "auto" ]]; then
  CHANNEL="release"
fi

if [[ -z "${RELEASE_TAG}" && -n "${VERSION}" && "${CHANNEL}" == "release" ]]; then
  RELEASE_TAG="lzc-v${VERSION}"
fi

# Require LZC_BROWSER_UPDATE_SIGNING_KEY explicitly (raw base64 or file path).
# Private keys are NEVER stored in lzc-browser-release; Jenkins injects this via withCredentials.
RAW_PRIVKEY="${LZC_BROWSER_UPDATE_SIGNING_KEY}"
if [[ -z "${RAW_PRIVKEY}" ]]; then
  cat >&2 <<'EOF'
ERROR: LZC_BROWSER_UPDATE_SIGNING_KEY is required (raw Ed25519 base64 private key or path to key file).
  - In Jenkins: configure Secret Text credential 'LZC_BROWSER_UPDATE_SIGNING_KEY' (contents of keys/lzc-update-ed25519.key from private lzc-browser-keys.git).
  - Locally:    export LZC_BROWSER_UPDATE_SIGNING_KEY=/path/to/keys/lzc-update-ed25519.key
EOF
  exit 1
fi

PUBKEY="${LZC_UPDATE_PUBKEY}"
if [[ -z "${PUBKEY}" && -f "${ROOT_DIR}/keys/lzc-update-ed25519.pub" ]]; then
  PUBKEY="${ROOT_DIR}/keys/lzc-update-ed25519.pub"
fi
if [[ -z "${PUBKEY}" ]]; then
  echo "ERROR: Ed25519 public key not found (set LZC_UPDATE_PUBKEY or provide keys/lzc-update-ed25519.pub)." >&2
  exit 1
fi
if [[ -f "${PUBKEY}" ]]; then
  PUBKEY="$(realpath "${PUBKEY}")"
fi

BASE_URL="${LZC_BASE_URL:-}"
if [[ -z "${BASE_URL}" ]]; then
  if [[ "${TARGET}" == "corp" ]]; then
    BASE_URL="http://dl.corp.linakesi.cn/lzc-browser"
  else
    BASE_URL="https://dl.lazycat.cloud/lzc-browser"
  fi
fi
BASE_URL="${BASE_URL%/}"

META_NAME="build-metadata.json"
if [[ "${CHANNEL}" != "release" ]]; then
  META_NAME="build-metadata-${CHANNEL}.json"
fi

RUN_ID="${BUILD_NUMBER:-manual}-$$"
WORK_ROOT="${ROOT_DIR}/.tmp/ci-release-${RUN_ID}"
mkdir -p "${WORK_ROOT}"
cleanup() {
  rm -rf "${WORK_ROOT}"
}
trap cleanup EXIT

# Materialize raw base64 signing key to a 0600 file inside WORK_ROOT so raw secrets never appear in child argv.
if [[ -f "${RAW_PRIVKEY}" ]]; then
  PRIVKEY="$(realpath "${RAW_PRIVKEY}")"
else
  PRIVKEY="${WORK_ROOT}/signing.key"
  (
    umask 077
    printf '%s\n' "${RAW_PRIVKEY}" > "${PRIVKEY}"
  )
  chmod 600 "${PRIVKEY}"
fi

if is_true "${USE_WORKSPACE_DIST}"; then
  DIST_WORK_DIR="${WORK_DIST_DIR:-${ROOT_DIR}/dist/release}"
else
  DIST_WORK_DIR="${WORK_ROOT}/dist"
fi

echo "[ci-release] Configuration:"
echo "  TARGET:      ${TARGET}"
echo "  ACTION:      ${ACTION}"
echo "  CHANNEL:     ${CHANNEL}"
echo "  VER_SELECT:  ${VERSION_SELECT}"
echo "  VERSION:     ${VERSION:-"(from metadata)"}"
echo "  RELEASE_TAG: ${RELEASE_TAG:-"(none)"}"
echo "  PLATFORMS:   ${PLATFORMS}"
echo "  ROLLOUT:     ${ROLLOUT_PERCENT}"
echo "  DRY_RUN:     ${DRY_RUN}"
echo "  REPO_URL:    ${RELEASE_REPO_URL}"
echo "  BASE_URL:    ${BASE_URL}"

# Step 1: Build lzc-manifest-tool once (offline standalone module preferred).
MANIFEST_TOOL_BIN="${WORK_ROOT}/lzc-manifest-tool"
echo "[ci-release] Building lzc-manifest-tool..."
if [[ -f "${ROOT_DIR}/tools/lzc-manifest-tool/go.mod" ]]; then
  (
    cd "${ROOT_DIR}/tools/lzc-manifest-tool"
    GOPROXY=off GOTOOLCHAIN="${GOTOOLCHAIN:-local}" go build -o "${MANIFEST_TOOL_BIN}" ./cmd/lzc-manifest-tool
  )
elif [[ -f "${ROOT_DIR}/services/lzc-bridge/go.mod" ]]; then
  (
    cd "${ROOT_DIR}/services/lzc-bridge"
    GOTOOLCHAIN="${GOTOOLCHAIN:-local}" go build -o "${MANIFEST_TOOL_BIN}" ./cmd/lzc-manifest-tool
  )
else
  echo "ERROR: Neither tools/lzc-manifest-tool/go.mod nor services/lzc-bridge/go.mod found under ${ROOT_DIR}." >&2
  exit 1
fi
export LZC_MANIFEST_TOOL_BIN="${MANIFEST_TOOL_BIN}"

# Step 2: Fetch & verify Forgejo release artifacts for publish/stage.
if [[ "${ACTION}" == "publish" || "${ACTION}" == "stage" ]]; then
  if ! is_true "${USE_WORKSPACE_DIST}"; then
    if [[ -z "${RELEASE_TAG}" ]]; then
      echo "ERROR: RELEASE_TAG is required for ACTION=${ACTION} when USE_WORKSPACE_DIST=false." >&2
      exit 1
    fi
    rm -rf "${DIST_WORK_DIR}"
    mkdir -p "${DIST_WORK_DIR}"

    python3 - "${RELEASE_REPO_URL}" "${RELEASE_TAG}" "${META_NAME}" "${PLATFORMS}" "${DIST_WORK_DIR}" <<'PY'
import base64
import json
import os
import pathlib
import sys
import urllib.error
import urllib.parse
import urllib.request

repo_url, tag, meta_name, platforms_spec, out_dir = sys.argv[1:6]


def resolve_optional_auth_header(url_str: str) -> str:
    env_tok = (os.environ.get("FORGEJO_TOKEN") or "").strip()
    if env_tok:
        return f"token {env_tok}"
    creds = pathlib.Path.home() / ".git-credentials"
    if not creds.is_file():
        return ""
    target = urllib.parse.urlparse(url_str)
    target_netloc = target.netloc
    target_host = target.hostname
    for raw in creds.read_text(encoding="utf-8", errors="ignore").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parsed = urllib.parse.urlparse(line)
        cred_netloc = urllib.parse.unquote(parsed.netloc.split("@")[-1])
        cred_host = cred_netloc.rsplit(":", 1)[0] if ":" in cred_netloc else cred_netloc
        if (cred_netloc == target_netloc or cred_host == target_host) and parsed.password:
            user = urllib.parse.unquote(parsed.username or "")
            pw = urllib.parse.unquote(parsed.password)
            is_pat = len(pw) == 40 and all(c in "0123456789abcdef" for c in pw.lower())
            if user and not is_pat:
                b64 = base64.b64encode(f"{user}:{pw}".encode("utf-8")).decode("ascii")
                return f"Basic {b64}"
            return f"token {pw}"
    return ""


auth_header = resolve_optional_auth_header(repo_url)
json_headers = {"Accept": "application/json"}
dl_headers = {}
if auth_header:
    json_headers["Authorization"] = auth_header
    dl_headers["Authorization"] = auth_header

u = urllib.parse.urlparse(repo_url.rstrip("/"))
parts = [p for p in u.path.split("/") if p]
if len(parts) < 2:
    raise SystemExit(f"ERROR: Invalid RELEASE_REPO_URL: {repo_url}")
owner, repo = parts[0], parts[1]
if repo.endswith(".git"):
    repo = repo[:-4]
api_base = f"{u.scheme}://{u.netloc}/api/v1/repos/{owner}/{repo}"


def get_json(url: str):
    req = urllib.request.Request(url, headers=json_headers)
    with urllib.request.urlopen(req, timeout=60) as resp:
        return json.loads(resp.read().decode("utf-8"))


def download(url: str, dest: str):
    req = urllib.request.Request(url, headers=dl_headers)
    with urllib.request.urlopen(req, timeout=600) as resp, open(dest, "wb") as f:
        while True:
            chunk = resp.read(1024 * 1024)
            if not chunk:
                break
            f.write(chunk)


release = None
try:
    release = get_json(f"{api_base}/releases/tags/{urllib.parse.quote(tag, safe='')}")
except urllib.error.HTTPError as e:
    if e.code != 404:
        raise

# Forgejo returns 404 on /releases/tags/{tag} for Draft Releases; fall back to paginated listing.
if release is None:
    page = 1
    while True:
        items = get_json(f"{api_base}/releases?limit=50&page={page}")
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
    auth_hint = "" if auth_header else " (if this is a Draft Release, provide FORGEJO_TOKEN or ~/.git-credentials)"
    raise SystemExit(f"ERROR: Forgejo release not found for tag '{tag}' at {api_base}{auth_hint}.")

assets = {a["name"]: a for a in get_json(f"{api_base}/releases/{release['id']}/assets")}
if meta_name not in assets:
    raise SystemExit(
        f"ERROR: Asset '{meta_name}' not found in Forgejo release '{tag}'. Available: {sorted(assets.keys())}"
    )

meta_path = os.path.join(out_dir, meta_name)
print(f"[fetch] Downloading {meta_name}...")
download(assets[meta_name]["browser_download_url"], meta_path)

if "SHA256SUMS" in assets:
    print("[fetch] Downloading SHA256SUMS...")
    download(assets["SHA256SUMS"]["browser_download_url"], os.path.join(out_dir, "SHA256SUMS"))

with open(meta_path, "r", encoding="utf-8") as f:
    meta = json.load(f)

all_plats = meta.get("platforms") or {}
if platforms_spec.strip() == "all":
    selected = sorted(all_plats.keys())
else:
    selected = [p.strip() for p in platforms_spec.split(",") if p.strip()]

needed_files = []
seen = set()
for plat in selected:
    entry = all_plats.get(plat)
    if not isinstance(entry, dict):
        raise SystemExit(f"ERROR: Platform '{plat}' not present in {meta_name}. Available: {sorted(all_plats.keys())}")
    candidates = []
    if isinstance(entry.get("file"), str) and entry["file"]:
        candidates.append(entry["file"])
    for key in ("artifacts", "auxiliary_artifacts"):
        for item in (entry.get(key) or []):
            if isinstance(item, str) and item:
                candidates.append(item)
    for name in candidates:
        if name not in seen:
            seen.add(name)
            needed_files.append(name)

for name in needed_files:
    if name not in assets:
        raise SystemExit(f"ERROR: Expected asset '{name}' missing from Forgejo release '{tag}'")
    dest = os.path.join(out_dir, name)
    print(f"[fetch] Downloading {name}...")
    download(assets[name]["browser_download_url"], dest)
PY
  fi

  META_PATH="${DIST_WORK_DIR}/${META_NAME}"
  if [[ ! -f "${META_PATH}" ]]; then
    echo "ERROR: Metadata file not found: ${META_PATH}" >&2
    exit 1
  fi
  if [[ ! -f "${DIST_WORK_DIR}/SHA256SUMS" ]]; then
    echo "ERROR: SHA256SUMS not found in ${DIST_WORK_DIR}" >&2
    exit 1
  fi

  echo "[verify] Checking SHA256SUMS for selected artifacts..."
  python3 - "${DIST_WORK_DIR}" "${META_PATH}" "${PLATFORMS}" <<'PY'
import hashlib
import json
import os
import sys

dist_dir, meta_path, platforms_spec = sys.argv[1:4]
sums_path = os.path.join(dist_dir, "SHA256SUMS")

expected_sums = {}
with open(sums_path, "r", encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        if len(parts) == 2:
            digest, fname = parts[0].strip(), parts[1].strip().lstrip("*")
            expected_sums[fname] = digest.lower()

with open(meta_path, "r", encoding="utf-8") as f:
    meta = json.load(f)

all_plats = meta.get("platforms") or {}
selected = (
    sorted(all_plats.keys())
    if platforms_spec.strip() == "all"
    else [p.strip() for p in platforms_spec.split(",") if p.strip()]
)

verified = 0
for plat in selected:
    entry = all_plats.get(plat)
    if not isinstance(entry, dict):
        raise SystemExit(f"ERROR: Platform '{plat}' not found in {meta_path}")
    files = set()
    primary = entry.get("file")
    if primary:
        files.add(primary)
    for key in ("artifacts", "auxiliary_artifacts"):
        for item in (entry.get(key) or []):
            files.add(item)
    for name in sorted(files):
        fpath = os.path.join(dist_dir, name)
        if not os.path.isfile(fpath):
            raise SystemExit(f"ERROR: Missing artifact: {fpath}")
        if name not in expected_sums:
            raise SystemExit(f"ERROR: Artifact '{name}' not listed in SHA256SUMS")
        h = hashlib.sha256()
        with open(fpath, "rb") as af:
            for chunk in iter(lambda: af.read(1024 * 1024), b""):
                h.update(chunk)
        actual = h.hexdigest().lower()
        if actual != expected_sums[name]:
            raise SystemExit(f"ERROR: SHA256 mismatch for {name}: got {actual}, want {expected_sums[name]}")
        if name == primary and entry.get("sha256") and actual != str(entry["sha256"]).lower():
            raise SystemExit(
                f"ERROR: Metadata sha256 mismatch for {name}: got {actual}, metadata has {entry['sha256']}"
            )
        verified += 1
        print(f"  OK {name}")

if verified == 0:
    raise SystemExit("ERROR: Zero artifacts verified against SHA256SUMS")
print(f"[verify] Verified {verified} artifact(s) against SHA256SUMS.")
PY
fi

# Step 3: Run publish-lzc-update.sh or promote-lzc-update.sh.
if [[ "${ACTION}" == "publish" || "${ACTION}" == "stage" ]]; then
  ARGS=(
    --target "${TARGET}"
    --channel "${CHANNEL}"
    --metadata "${DIST_WORK_DIR}/${META_NAME}"
    --privkey "${PRIVKEY}"
    --pubkey "${PUBKEY}"
    --base-url "${BASE_URL}"
  )
  if [[ -n "${ROLLOUT_PERCENT}" ]]; then
    ARGS+=(--rollout "${ROLLOUT_PERCENT}")
  fi
  if [[ -n "${KEEP_VERSIONS}" ]]; then
    ARGS+=(--keep-versions "${KEEP_VERSIONS}")
  fi
  if [[ "${PLATFORMS}" == "all" ]]; then
    ARGS+=(--all-platforms)
  else
    ARGS+=(--platform "${PLATFORMS}")
  fi
  if [[ -n "${VERSION}" ]]; then
    ARGS+=(--version "${VERSION}")
  fi
  if [[ -n "${MIN_REQUIRED_VERSION}" ]]; then
    ARGS+=(--min-required-version "${MIN_REQUIRED_VERSION}")
  fi
  if [[ -n "${NOTES_ZH}" ]]; then
    ARGS+=(--notes-zh "${NOTES_ZH}")
  fi
  if [[ -n "${NOTES_EN}" ]]; then
    ARGS+=(--notes-en "${NOTES_EN}")
  fi
  if [[ "${ACTION}" == "stage" ]]; then
    ARGS+=(--stage-only)
  elif [[ "${TARGET}" == "cos" ]]; then
    ARGS+=(--refresh-cdn)
  fi
  if is_true "${DRY_RUN}"; then
    ARGS+=(--dry-run)
  fi

  "${SCRIPT_DIR}/publish-lzc-update.sh" "${ARGS[@]}"
else
  if [[ -z "${VERSION}" ]]; then
    echo "ERROR: VERSION is required for ACTION=promote." >&2
    exit 1
  fi
  ARGS=(
    --target "${TARGET}"
    --channel "${CHANNEL}"
    --version "${VERSION}"
    --platform "${PLATFORMS}"
    --privkey "${PRIVKEY}"
    --pubkey "${PUBKEY}"
    --base-url "${BASE_URL}"
  )
  if [[ -n "${ROLLOUT_PERCENT}" ]]; then
    ARGS+=(--rollout "${ROLLOUT_PERCENT}")
  fi
  if [[ -n "${KEEP_VERSIONS}" ]]; then
    ARGS+=(--keep-versions "${KEEP_VERSIONS}")
  fi
  if [[ -n "${MIN_REQUIRED_VERSION}" ]]; then
    ARGS+=(--min-required-version "${MIN_REQUIRED_VERSION}")
  fi
  if is_true "${CLEAR_MIN_REQUIRED_VERSION}"; then
    ARGS+=(--clear-min-required-version)
  fi
  if [[ "${TARGET}" == "cos" ]]; then
    ARGS+=(--refresh-cdn)
  fi
  if is_true "${DRY_RUN}"; then
    ARGS+=(--dry-run)
  fi

  "${SCRIPT_DIR}/promote-lzc-update.sh" "${ARGS[@]}"
fi

# Step 4: Post-publish HTTP + signature smoke check (skipped on DRY_RUN or stage).
if ! is_true "${DRY_RUN}" && [[ "${ACTION}" != "stage" ]]; then
  VERIFY_DIR="${WORK_ROOT}/verify"
  mkdir -p "${VERIFY_DIR}"

  META_PATH="${DIST_WORK_DIR}/${META_NAME}"
  CHECK_VERSION="${VERSION}"
  if [[ -z "${CHECK_VERSION}" && -f "${META_PATH}" ]]; then
    CHECK_VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "${META_PATH}")"
  fi

  CHECK_PLATFORMS=()
  if [[ "${PLATFORMS}" == "all" ]]; then
    if [[ -f "${META_PATH}" ]]; then
      mapfile -t CHECK_PLATFORMS < <(python3 -c 'import json,sys; print("\n".join(sorted((json.load(open(sys.argv[1])).get("platforms") or {}).keys())))' "${META_PATH}")
    else
      REMOTE_META_URL="${BASE_URL}/releases/${CHANNEL}/${CHECK_VERSION}/build-metadata.json"
      curl -fsSL "${REMOTE_META_URL}" -o "${VERIFY_DIR}/build-metadata.json"
      mapfile -t CHECK_PLATFORMS < <(python3 -c 'import json,sys; print("\n".join(sorted((json.load(open(sys.argv[1])).get("platforms") or {}).keys())))' "${VERIFY_DIR}/build-metadata.json")
    fi
  else
    IFS=',' read -r -a RAW_PLATS <<< "${PLATFORMS}"
    for p in "${RAW_PLATS[@]}"; do
      p="${p//[[:space:]]/}"
      [[ -n "${p}" ]] && CHECK_PLATFORMS+=("${p}")
    done
  fi

  for plat in "${CHECK_PLATFORMS[@]}"; do
    url="${BASE_URL}/latest/${CHANNEL}/${plat}.json"
    out="${VERIFY_DIR}/${plat}.json"
    echo "[smoke] Fetching ${url}..."
    curl -fsSL -H 'Cache-Control: no-cache' "${url}" -o "${out}"
    "${MANIFEST_TOOL_BIN}" verify --manifest "${out}" --pubkey "${PUBKEY}"
    python3 - "${out}" "${CHANNEL}" "${CHECK_VERSION}" "${plat}" <<'PY'
import json
import sys

path, want_ch, want_ver, want_plat = sys.argv[1:5]
with open(path, "r", encoding="utf-8") as f:
    m = json.load(f)
if m.get("channel") != want_ch or m.get("platform") != want_plat or (want_ver and m.get("version") != want_ver):
    raise SystemExit(
        f"ERROR: Smoke check mismatch for {path}: got ({m.get('channel')}, {m.get('version')}, {m.get('platform')}), "
        f"want ({want_ch}, {want_ver}, {want_plat})"
    )
print(
    f"[smoke] Verified {want_plat}: version={m.get('version')} rollout={m.get('rolloutPercent')} "
    f"url={m.get('package', {}).get('url')}"
)
PY
  done
fi

echo "[ci-release] Completed successfully."
