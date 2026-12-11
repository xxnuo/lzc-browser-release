#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SRC_DIR="${ROOT_DIR}/src"
BRIDGE_DIR="${ROOT_DIR}/services/lzc-bridge"
MANIFEST_TOOL_MOD_DIR="${ROOT_DIR}/tools/lzc-manifest-tool"
DEFAULT_CORP_SSH_DEST="root@192.168.1.189"

TARGET="cos"
METADATA_FILE=""
METADATA_EXPLICIT=0
CHANNEL=""
VERSION=""
VERSION_CODE=""
GIT_COMMIT=""
PLATFORM=""
ALL_PLATFORMS=0
PKG_FILE=""
PRIVKEY="${LZC_BROWSER_UPDATE_SIGNING_KEY:-}"
PUBKEY="${LZC_UPDATE_PUBKEY:-}"
BASE_URL=""
COS_BUCKET="${LZC_COS_BUCKET:-cos://lzc-download-1301583638/lzc-browser}"
SSH_DEST="${LZC_CORP_SSH_DEST:-${DEFAULT_CORP_SSH_DEST}}"
SSH_DEST_EXPLICIT=0
if [[ -n "${LZC_CORP_SSH_DEST:-}" && "${LZC_CORP_SSH_DEST}" != "${DEFAULT_CORP_SSH_DEST}" ]]; then
  SSH_DEST_EXPLICIT=1
fi
SSH_PORT="${LZC_CORP_SSH_PORT:-2022}"
REMOTE_DIR="${LZC_CORP_REMOTE_DIR:-/mnt/dl/lzc-browser}"
ROLLOUT=100
MIN_REQUIRED=""
NOTES_ZH=""
NOTES_EN=""
NOTES_URL=""
STAGE_ONLY=0
DRY_RUN=0
REFRESH_CDN=0
ALLOW_OVERWRITE="${LZC_ALLOW_OVERWRITE:-0}"
KEEP_VERSIONS="${LZC_KEEP_VERSIONS:-}"

usage() {
  cat <<'EOF'
Usage:
  publish-lzc-update.sh (--platform <plat[,plat...]|all> | --all-platforms) [--privkey <b64|path>] [options]

Options:
  --target <cos|corp>             Publish target (default: cos)
                                    cos:  Tencent COS (coscli) + public CDN (https://dl.lazycat.cloud/lzc-browser)
                                    corp: Internal test server via local write or scp/ssh (http://dl.corp.linakesi.cn/lzc-browser)
  --metadata <path>               Build metadata JSON (auto-detects dist/release/build-metadata[-beta|-nightly].json)
  --all-platforms                 Publish all platforms listed in build metadata JSON
  --platform <plat[,plat...]|all> Target platform(s) (linux-x64|linux-arm64|android-arm64|android-arm|android-x64|android-x86|win-x64|win-x86|win-arm64|mac-arm64|mac-x64|mac-universal|all)
  --file <pkg>                    Primary package file (single-platform override; auto-filled from metadata if omitted)
  --version <ver>                 Version string X.Y.Z (auto-filled from metadata if omitted)
  --version-code <code>           Numeric version code (single-platform override; auto-filled from metadata if omitted)
  --git-commit <rev>              Short git commit hash (auto-filled from metadata if omitted)
  --channel <ch>                  Release channel (release|beta|nightly; aliases: stable, testing, dev, development, canary; default: release)
  --privkey <b64|path>            Ed25519 private key base64 or file path (default: $LZC_BROWSER_UPDATE_SIGNING_KEY or keys/lzc-update-ed25519.key)
  --pubkey <b64|path>             Ed25519 public key(s) base64 or file path for post-sign verify (default: $LZC_UPDATE_PUBKEY, keys/lzc-update-ed25519.pub, or derived from privkey)
  --base-url <url>                Download base URL (default: https://dl.lazycat.cloud/lzc-browser for cos; http://dl.corp.linakesi.cn/lzc-browser for corp)
  --cos-bucket <cos://...>        COS target prefix (default: cos://lzc-download-1301583638/lzc-browser)
  --ssh-dest <user@host>          Corp SSH target (default: $LZC_CORP_SSH_DEST or root@192.168.1.189)
  --ssh-port <port>               Corp SSH port (default: $LZC_CORP_SSH_PORT or 2022)
  --remote-dir <path>             Corp remote base dir (default: $LZC_CORP_REMOTE_DIR or /mnt/dl/lzc-browser)
  --rollout <0..100>              Rollout percent (default: 100)
  --min-required-version <ver>    Optional minimum required version for mandatory update (alias: --min-required)
  --notes-zh <text>               Chinese release notes
  --notes-en <text>               English release notes
  --notes-url <url>               Optional release notes URL
  --stage-only                    Upload immutable releases/<ch>/<ver>/... only; do NOT update latest/ pointers or install-linux.sh
  --refresh-cdn                   Call testflight.lazycat.cloud CDN refresh once after upload (cos target only)
  --keep-versions <N>             Keep latest N versions in releases/<ch>/ after publish (default: 1 for cos, 3 for corp; 0 disables pruning)
  --allow-overwrite               Allow publishing a version <= live cos version (default: disabled; emergency manual repair only)
  --dry-run                       Sign and verify manifests locally and print upload/refresh commands without mutating remote
  -h, --help                      Show this help
EOF
}

normalize_channel() {
  local raw="${1,,}"
  case "${raw}" in
    release|stable) echo "release" ;;
    beta|testing) echo "beta" ;;
    nightly|dev|development|canary) echo "nightly" ;;
    *)
      echo "ERROR: Invalid channel '${raw}', expected release|beta|nightly (aliases: stable, testing, dev, development, canary)." >&2
      exit 2
      ;;
  esac
}

validate_platform() {
  local plat="$1"
  case "${plat}" in
    linux-x64|linux-arm64|android-arm64|android-arm|android-x64|android-x86|win-x64|win-x86|win-arm64|mac-arm64|mac-x64|mac-universal) ;;
    *)
      echo "ERROR: Unsupported platform '${plat}', expected one of: linux-x64, linux-arm64, android-arm64, android-arm, android-x64, android-x86, win-x64, win-x86, win-arm64, mac-arm64, mac-x64, mac-universal." >&2
      exit 2
      ;;
  esac
}

find_aapt2() {
  if command -v aapt2 >/dev/null 2>&1; then
    command -v aapt2
    return 0
  fi
  if [[ -x "${SRC_DIR}/third_party/android_build_tools/aapt2/cipd/aapt2" ]]; then
    echo "${SRC_DIR}/third_party/android_build_tools/aapt2/cipd/aapt2"
    return 0
  fi
  local sdk_aapt2
  sdk_aapt2="$(ls -1d "${SRC_DIR}"/third_party/android_sdk/public/build-tools/*/aapt2 2>/dev/null | sort -V | tail -n 1 || true)"
  if [[ -n "${sdk_aapt2}" && -x "${sdk_aapt2}" ]]; then
    echo "${sdk_aapt2}"
    return 0
  fi
  return 1
}

derive_pubkey_from_privkey() {
  local priv_spec="$1"
  python3 - "${priv_spec}" <<'PY'
import base64
import os
import sys

spec = sys.argv[1].strip()
if os.path.isfile(spec):
    with open(spec, "r", encoding="utf-8") as f:
        spec = f.read().strip()
try:
    raw = base64.b64decode(spec, validate=True)
except Exception:
    sys.exit(1)
if len(raw) == 64:
    print(base64.b64encode(raw[32:]).decode("ascii"))
    sys.exit(0)
sys.exit(1)
PY
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) TARGET="$2"; shift 2 ;;
    --metadata) METADATA_FILE="$2"; METADATA_EXPLICIT=1; shift 2 ;;
    --channel) CHANNEL="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    --version-code) VERSION_CODE="$2"; shift 2 ;;
    --git-commit) GIT_COMMIT="$2"; shift 2 ;;
    --platform) PLATFORM="$2"; shift 2 ;;
    --all-platforms) ALL_PLATFORMS=1; shift ;;
    --file) PKG_FILE="$2"; shift 2 ;;
    --privkey) PRIVKEY="$2"; shift 2 ;;
    --pubkey) PUBKEY="$2"; shift 2 ;;
    --base-url) BASE_URL="$2"; shift 2 ;;
    --cos-bucket) COS_BUCKET="$2"; shift 2 ;;
    --ssh-dest) SSH_DEST="$2"; SSH_DEST_EXPLICIT=1; shift 2 ;;
    --ssh-port) SSH_PORT="$2"; shift 2 ;;
    --remote-dir) REMOTE_DIR="$2"; shift 2 ;;
    --rollout) ROLLOUT="$2"; shift 2 ;;
    --min-required|--min-required-version) MIN_REQUIRED="$2"; shift 2 ;;
    --notes-zh) NOTES_ZH="$2"; shift 2 ;;
    --notes-en) NOTES_EN="$2"; shift 2 ;;
    --notes-url) NOTES_URL="$2"; shift 2 ;;
    --stage-only) STAGE_ONLY=1; shift ;;
    --refresh-cdn) REFRESH_CDN=1; shift ;;
    --keep-versions) KEEP_VERSIONS="$2"; shift 2 ;;
    --allow-overwrite) ALLOW_OVERWRITE=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "${TARGET}" in
  cos|corp) ;;
  *)
    echo "ERROR: Invalid --target '${TARGET}', expected cos|corp." >&2
    exit 2
    ;;
esac

if [[ -z "${KEEP_VERSIONS}" ]]; then
  if [[ "${TARGET}" == "cos" ]]; then
    KEEP_VERSIONS=1
  else
    KEEP_VERSIONS=3
  fi
fi
if [[ ! "${KEEP_VERSIONS}" =~ ^[0-9]+$ ]]; then
  echo "ERROR: Invalid --keep-versions '${KEEP_VERSIONS}', expected non-negative integer." >&2
  exit 2
fi

if [[ "${PLATFORM}" == "all" ]]; then
  ALL_PLATFORMS=1
  PLATFORM=""
fi

if [[ "${ALL_PLATFORMS}" -eq 1 && -n "${PLATFORM}" ]]; then
  echo "ERROR: --all-platforms and --platform cannot be combined." >&2
  exit 2
fi

if [[ "${ALL_PLATFORMS}" -eq 0 && -z "${PLATFORM}" ]]; then
  echo "ERROR: Specify --platform <plat> or --all-platforms." >&2
  usage >&2
  exit 2
fi

if [[ -z "${PRIVKEY}" && -f "${ROOT_DIR}/keys/lzc-update-ed25519.key" ]]; then
  PRIVKEY="${ROOT_DIR}/keys/lzc-update-ed25519.key"
  echo "[publish] Using default Ed25519 private key: ${PRIVKEY}"
fi
if [[ -z "${PUBKEY}" && -f "${ROOT_DIR}/keys/lzc-update-ed25519.pub" ]]; then
  PUBKEY="${ROOT_DIR}/keys/lzc-update-ed25519.pub"
fi

if [[ -z "${PRIVKEY}" ]]; then
  echo "ERROR: Missing required --privkey (and ${ROOT_DIR}/keys/lzc-update-ed25519.key not found)." >&2
  usage >&2
  exit 2
fi

if [[ -f "${PRIVKEY}" ]]; then
  PRIVKEY="$(realpath "${PRIVKEY}")"
fi
if [[ -n "${PUBKEY}" && -f "${PUBKEY}" ]]; then
  PUBKEY="$(realpath "${PUBKEY}")"
fi

if [[ "${METADATA_EXPLICIT}" -eq 1 ]]; then
  if [[ ! -f "${METADATA_FILE}" ]]; then
    echo "ERROR: Metadata file not found: ${METADATA_FILE}" >&2
    exit 1
  fi
  METADATA_FILE="$(realpath "${METADATA_FILE}")"
else
  DETECT_CH="release"
  if [[ -n "${CHANNEL}" ]]; then
    DETECT_CH="$(normalize_channel "${CHANNEL}")"
  fi
  if [[ "${DETECT_CH}" == "release" ]]; then
    CANDIDATE_META="${ROOT_DIR}/dist/release/build-metadata.json"
  else
    CANDIDATE_META="${ROOT_DIR}/dist/release/build-metadata-${DETECT_CH}.json"
  fi
  if [[ -f "${CANDIDATE_META}" ]]; then
    METADATA_FILE="$(realpath "${CANDIDATE_META}")"
  fi
fi

METADATA_DIR=""
if [[ -n "${METADATA_FILE}" ]]; then
  METADATA_DIR="$(dirname "${METADATA_FILE}")"
fi

# Resolve platform list.
PLATFORMS=()
if [[ "${ALL_PLATFORMS}" -eq 1 ]]; then
  if [[ -z "${METADATA_FILE}" ]]; then
    echo "ERROR: --all-platforms requires a build metadata JSON (--metadata or dist/release/build-metadata[-ch].json)." >&2
    exit 1
  fi
  mapfile -t PLATFORMS < <(python3 - "${METADATA_FILE}" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
platforms = data.get("platforms") or {}
for name in sorted(platforms.keys()):
    if isinstance(platforms[name], dict):
        print(name)
PY
  )
  if [[ "${#PLATFORMS[@]}" -eq 0 ]]; then
    echo "ERROR: No platforms found in ${METADATA_FILE}" >&2
    exit 1
  fi
else
  IFS=',' read -r -a RAW_PLATFORMS <<< "${PLATFORM}"
  for p in "${RAW_PLATFORMS[@]}"; do
    p="${p//[[:space:]]/}"
    if [[ -n "${p}" ]]; then
      PLATFORMS+=("${p}")
    fi
  done
  if [[ "${#PLATFORMS[@]}" -eq 0 ]]; then
    echo "ERROR: Empty --platform list." >&2
    exit 2
  fi
fi

if [[ "${#PLATFORMS[@]}" -gt 1 && ( -n "${PKG_FILE}" || -n "${VERSION_CODE}" ) ]]; then
  echo "ERROR: --file and --version-code can only be used with a single --platform." >&2
  exit 2
fi

for p in "${PLATFORMS[@]}"; do
  validate_platform "${p}"
done

# Fill top-level version/channel/git_commit from metadata if omitted.
if [[ -n "${METADATA_FILE}" ]]; then
  mapfile -t META_TOP < <(python3 - "${METADATA_FILE}" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
print(str(data.get("version") or ""))
print(str(data.get("channel") or ""))
print(str(data.get("git_commit") or ""))
PY
  )
  if [[ -z "${VERSION}" && -n "${META_TOP[0]:-}" ]]; then
    VERSION="${META_TOP[0]}"
  fi
  if [[ -z "${CHANNEL}" && -n "${META_TOP[1]:-}" ]]; then
    CHANNEL="${META_TOP[1]}"
  fi
  if [[ -z "${GIT_COMMIT}" && -n "${META_TOP[2]:-}" ]]; then
    GIT_COMMIT="${META_TOP[2]}"
  fi
fi

if [[ -z "${CHANNEL}" ]]; then
  CHANNEL="release"
fi
CHANNEL="$(normalize_channel "${CHANNEL}")"

if [[ -z "${VERSION}" ]]; then
  echo "ERROR: Missing required --version (and not present in metadata)." >&2
  exit 2
fi

if [[ -z "${BASE_URL}" ]]; then
  if [[ "${TARGET}" == "corp" ]]; then
    BASE_URL="http://dl.corp.linakesi.cn/lzc-browser"
  else
    BASE_URL="https://dl.lazycat.cloud/lzc-browser"
  fi
fi
BASE_URL="${BASE_URL%/}"
COS_BUCKET="${COS_BUCKET%/}"
REMOTE_DIR="${REMOTE_DIR%/}"

is_local_ssh_host() {
  local host="${1#*@}"
  host="${host#[}"
  host="${host%]}"
  case "${host}" in
    ""|localhost|127.0.0.1|::1) return 0 ;;
  esac
  local h_short h_fqdn
  h_short="$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)"
  h_fqdn="$(hostname -f 2>/dev/null || true)"
  if [[ -n "${h_short}" && "${host}" == "${h_short}" ]]; then
    return 0
  fi
  if [[ -n "${h_fqdn}" && "${host}" == "${h_fqdn}" ]]; then
    return 0
  fi
  local ip
  for ip in $(hostname -I 2>/dev/null || true); do
    if [[ "${host}" == "${ip}" ]]; then
      return 0
    fi
  done
  return 1
}

detect_corp_local_write() {
  if [[ "${TARGET}" != "corp" ]]; then
    return 1
  fi
  if [[ "${LZC_CORP_FORCE_SSH:-0}" == "1" ]]; then
    return 1
  fi
  if [[ "${SSH_DEST_EXPLICIT}" -eq 1 ]] && ! is_local_ssh_host "${SSH_DEST}"; then
    return 1
  fi
  if [[ -d "${REMOTE_DIR}" ]]; then
    [[ -w "${REMOTE_DIR}" ]] && return 0
    return 1
  fi
  local parent_dir
  parent_dir="$(dirname "${REMOTE_DIR}")"
  if [[ -d "${parent_dir}" && -w "${parent_dir}" ]]; then
    return 0
  fi
  return 1
}

CORP_LOCAL_WRITE=0
if detect_corp_local_write; then
  CORP_LOCAL_WRITE=1
  echo "[publish] Corp target using local direct write -> ${REMOTE_DIR}"
fi

if [[ "${DRY_RUN}" -eq 0 ]]; then
  if [[ "${TARGET}" == "cos" ]]; then
    if ! command -v coscli >/dev/null 2>&1; then
      echo "ERROR: coscli not found in PATH (required for --target cos)." >&2
      exit 1
    fi
  elif [[ "${CORP_LOCAL_WRITE}" -eq 0 ]]; then
    for cmd in scp ssh; do
      if ! command -v "${cmd}" >/dev/null 2>&1; then
        echo "ERROR: ${cmd} not found in PATH (required for --target corp)." >&2
        exit 1
      fi
    done
  fi
fi

VERIFY_PUBKEY="${PUBKEY}"
if [[ -z "${VERIFY_PUBKEY}" ]]; then
  VERIFY_PUBKEY="$(derive_pubkey_from_privkey "${PRIVKEY}" || true)"
fi

TMP_DIR="${ROOT_DIR}/.tmp/publish-${TARGET}-${CHANNEL}-${VERSION}-$$"
mkdir -p "${TMP_DIR}"
cleanup() {
  if [[ "${DRY_RUN}" -eq 0 ]]; then
    rm -rf "${TMP_DIR}"
  else
    rm -f "${TMP_DIR}/lzc-manifest-tool"
  fi
}
trap cleanup EXIT

# Build lzc-manifest-tool once for this invocation (or reuse LZC_MANIFEST_TOOL_BIN).
MANIFEST_TOOL_BIN="${LZC_MANIFEST_TOOL_BIN:-}"
if [[ -z "${MANIFEST_TOOL_BIN}" || ! -x "${MANIFEST_TOOL_BIN}" ]]; then
  MANIFEST_TOOL_BIN="${TMP_DIR}/lzc-manifest-tool"
  echo "[publish] Building lzc-manifest-tool..."
  if [[ -f "${MANIFEST_TOOL_MOD_DIR}/go.mod" ]]; then
    (
      cd "${MANIFEST_TOOL_MOD_DIR}"
      GOPROXY=off GOTOOLCHAIN="${GOTOOLCHAIN:-local}" go build -o "${MANIFEST_TOOL_BIN}" ./cmd/lzc-manifest-tool
    )
  else
    (
      cd "${BRIDGE_DIR}"
      GOTOOLCHAIN="${GOTOOLCHAIN:-local}" go build -o "${MANIFEST_TOOL_BIN}" ./cmd/lzc-manifest-tool
    )
  fi
fi

# Remote upload helpers.
upload_file() {
  local local_path="$1"
  local rel_remote="$2"
  rel_remote="${rel_remote#/}"

  if [[ "${TARGET}" == "cos" ]]; then
    local cos_dest="${COS_BUCKET}/${rel_remote}"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "[dry-run] coscli cp ${local_path} ${cos_dest}"
    else
      coscli cp "${local_path}" "${cos_dest}"
    fi
  elif [[ "${CORP_LOCAL_WRITE}" -eq 1 ]]; then
    local remote_path="${REMOTE_DIR}/${rel_remote}"
    local remote_parent
    remote_parent="$(dirname "${remote_path}")"
    local remote_tmp="${remote_path}.upload-$$"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "[dry-run] mkdir -p ${remote_parent}"
      echo "[dry-run] cp -f ${local_path} ${remote_tmp}"
      echo "[dry-run] mv -f ${remote_tmp} ${remote_path}"
    else
      mkdir -p "${remote_parent}"
      cp -f "${local_path}" "${remote_tmp}"
      mv -f "${remote_tmp}" "${remote_path}"
    fi
  else
    local remote_path="${REMOTE_DIR}/${rel_remote}"
    local remote_parent
    remote_parent="$(dirname "${remote_path}")"
    local remote_tmp="${remote_path}.upload-$$"
    local q_parent q_tmp q_dest
    printf -v q_parent '%q' "${remote_parent}"
    printf -v q_tmp '%q' "${remote_tmp}"
    printf -v q_dest '%q' "${remote_path}"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "[dry-run] ssh -p ${SSH_PORT} ${SSH_DEST} mkdir -p ${q_parent}"
      echo "[dry-run] scp -O -P ${SSH_PORT} ${local_path} ${SSH_DEST}:${remote_tmp}"
      echo "[dry-run] ssh -p ${SSH_PORT} ${SSH_DEST} mv -f ${q_tmp} ${q_dest}"
    else
      ssh -p "${SSH_PORT}" "${SSH_DEST}" "mkdir -p ${q_parent}"
      scp -O -P "${SSH_PORT}" "${local_path}" "${SSH_DEST}:${remote_tmp}"
      ssh -p "${SSH_PORT}" "${SSH_DEST}" "mv -f ${q_tmp} ${q_dest}"
    fi
  fi
}

prune_old_releases() {
  echo "[prune] Checking historical versions in releases/${CHANNEL}/ (target=${TARGET}, keep=${KEEP_VERSIONS})..."

  local prune_dir="${TMP_DIR}/prune"
  mkdir -p "${prune_dir}/latest"

  local discovered_raw=""
  local protected_raw="${VERSION}"

  if [[ "${TARGET}" == "cos" ]]; then
    if ! command -v coscli >/dev/null 2>&1; then
      echo "[prune] coscli not found; skipping remote COS retention cleanup."
      return 0
    fi

    local cos_ls_out=""
    if ! cos_ls_out="$(coscli ls "${COS_BUCKET}/releases/${CHANNEL}/" -r 2>/dev/null)"; then
      echo "[warn] [prune] Failed to list ${COS_BUCKET}/releases/${CHANNEL}/; skipping cleanup." >&2
      return 0
    fi
    discovered_raw="$(python3 -c '
import re, sys
ch = sys.argv[1]
pat = re.compile(rf"releases/{re.escape(ch)}/(\d+\.\d+\.\d+)/")
vers = {m.group(1) for line in sys.stdin if (m := pat.search(line))}
for v in sorted(vers):
    print(v)
' "${CHANNEL}" <<< "${cos_ls_out}")"

    local latest_ls_out=""
    if latest_ls_out="$(coscli ls "${COS_BUCKET}/latest/${CHANNEL}/" 2>/dev/null)"; then
      local latest_keys=()
      mapfile -t latest_keys < <(python3 -c '
import re, sys
ch = sys.argv[1]
pat = re.compile(rf"(?:^|[\s|/])(?:latest/{re.escape(ch)}/)?([a-z0-9-]+\.json)\b")
seen = set()
for line in sys.stdin:
    m = pat.search(line)
    if m and m.group(1) not in seen:
        seen.add(m.group(1))
        print(m.group(1))
' "${CHANNEL}" <<< "${latest_ls_out}")
      local k
      for k in "${latest_keys[@]}"; do
        if coscli cp "${COS_BUCKET}/latest/${CHANNEL}/${k}" "${prune_dir}/latest/${k}" >/dev/null 2>&1; then
          local ref_v=""
          ref_v="$(python3 -c 'import json,sys; print(str(json.load(open(sys.argv[1], encoding="utf-8")).get("version") or "").strip())' "${prune_dir}/latest/${k}" 2>/dev/null || true)"
          [[ -n "${ref_v}" ]] && protected_raw+=$'\n'"${ref_v}"
        else
          echo "[warn] [prune] Failed to read ${COS_BUCKET}/latest/${CHANNEL}/${k}; skipping cleanup to stay safe." >&2
          return 0
        fi
      done
    else
      local http_refs=""
      if ! http_refs="$(python3 - "${BASE_URL}" "${CHANNEL}" <<'PY'
import json
import sys
import time
import urllib.error
import urllib.request

base_url, ch = sys.argv[1:3]
ts = int(time.time())
plats = (
    "linux-x64", "linux-arm64",
    "android-arm64", "android-arm", "android-x64", "android-x86",
    "win-x64", "win-x86", "win-arm64",
    "mac-arm64", "mac-x64", "mac-universal",
)
for p in plats:
    url = f"{base_url}/latest/{ch}/{p}.json?t={ts}"
    req = urllib.request.Request(url, headers={"Accept": "application/json", "Cache-Control": "no-cache"})
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            if getattr(resp, "status", 200) != 200:
                raise SystemExit(1)
            v = str(json.loads(resp.read().decode("utf-8")).get("version") or "").strip()
            if v:
                print(v)
    except urllib.error.HTTPError as e:
        if e.code == 404:
            continue
        raise SystemExit(1)
    except Exception:
        raise SystemExit(1)
PY
)"; then
        echo "[warn] [prune] Failed to query live latest/${CHANNEL} manifests; skipping cleanup to stay safe." >&2
        return 0
      fi
      [[ -n "${http_refs}" ]] && protected_raw+=$'\n'"${http_refs}"
    fi

  elif [[ "${CORP_LOCAL_WRITE}" -eq 1 ]]; then
    local ch_rel_dir="${REMOTE_DIR}/releases/${CHANNEL}"
    if [[ -d "${ch_rel_dir}" ]]; then
      discovered_raw="$(find "${ch_rel_dir}" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' || true)"
    fi
    local ch_latest_dir="${REMOTE_DIR}/latest/${CHANNEL}"
    if [[ -d "${ch_latest_dir}" ]]; then
      local local_refs=""
      local_refs="$(python3 - "${ch_latest_dir}" <<'PY'
import glob
import json
import os
import sys

for p in glob.glob(os.path.join(sys.argv[1], "*.json")):
    try:
        with open(p, "r", encoding="utf-8") as f:
            v = str(json.load(f).get("version") or "").strip()
        if v:
            print(v)
    except Exception:
        sys.exit(1)
PY
)" || {
        echo "[warn] [prune] Failed to parse ${ch_latest_dir}/*.json; skipping cleanup to stay safe." >&2
        return 0
      }
      [[ -n "${local_refs}" ]] && protected_raw+=$'\n'"${local_refs}"
    fi

  else
    local q_ch_rel q_ch_latest
    printf -v q_ch_rel '%q' "${REMOTE_DIR}/releases/${CHANNEL}"
    printf -v q_ch_latest '%q' "${REMOTE_DIR}/latest/${CHANNEL}"
    local ssh_opts=(-p "${SSH_PORT}")
    [[ "${DRY_RUN}" -eq 1 ]] && ssh_opts+=(-o BatchMode=yes -o ConnectTimeout=5)

    if ! discovered_raw="$(ssh "${ssh_opts[@]}" "${SSH_DEST}" "if [ -d ${q_ch_rel} ]; then ls -1 ${q_ch_rel}; fi" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' || true)"; then
      echo "[warn] [prune] Failed to list remote ${REMOTE_DIR}/releases/${CHANNEL}; skipping cleanup." >&2
      return 0
    fi
    local ssh_refs=""
    if ! ssh_refs="$(ssh "${ssh_opts[@]}" "${SSH_DEST}" "if [ -d ${q_ch_latest} ]; then python3 -c 'import glob,json,os,sys; [print(json.load(open(p)).get(\"version\",\"\")) for p in glob.glob(os.path.join(sys.argv[1],\"*.json\"))]' ${q_ch_latest}; fi" 2>/dev/null)"; then
      echo "[warn] [prune] Failed to read remote ${REMOTE_DIR}/latest/${CHANNEL}/*.json; skipping cleanup to stay safe." >&2
      return 0
    fi
    [[ -n "${ssh_refs}" ]] && protected_raw+=$'\n'"${ssh_refs}"
  fi

  local plan_lines=()
  mapfile -t plan_lines < <(python3 - "${KEEP_VERSIONS}" "${discovered_raw}" "${protected_raw}" <<'PY'
import re
import sys

keep_n = int(sys.argv[1])
disc_raw, prot_raw = sys.argv[2], sys.argv[3]
ver_re = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")

def parse_set(raw):
    out = set()
    for line in raw.splitlines():
        v = line.strip()
        if ver_re.match(v):
            out.add(v)
    return out

discovered = parse_set(disc_raw)
protected = parse_set(prot_raw)
all_vers = sorted(
    discovered | protected,
    key=lambda v: tuple(int(x) for x in v.split(".")),
    reverse=True,
)

for idx, v in enumerate(all_vers):
    if idx < keep_n:
        print(f"KEEP_RETAIN\t{v}")
    elif v not in discovered:
        continue
    elif v in protected:
        print(f"KEEP_PROTECTED\t{v}")
    else:
        print(f"DELETE\t{v}")
PY
  )

  local deleted=0
  local line action ver
  for line in "${plan_lines[@]}"; do
    action="${line%%$'\t'*}"
    ver="${line#*$'\t'}"
    case "${action}" in
      KEEP_PROTECTED)
        echo "[prune] Keeping releases/${CHANNEL}/${ver} (still referenced by live latest/${CHANNEL} manifests)"
        ;;
      DELETE)
        if [[ ! "${ver}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
          echo "[warn] [prune] Refusing to delete invalid version string '${ver}'" >&2
          continue
        fi
        if [[ "${TARGET}" == "cos" ]]; then
          local cos_ver_prefix="${COS_BUCKET}/releases/${CHANNEL}/${ver}/"
          if [[ "${DRY_RUN}" -eq 1 ]]; then
            echo "[dry-run] coscli rm ${cos_ver_prefix} -r -f"
          else
            echo "[prune] Removing old COS release: ${cos_ver_prefix}"
            coscli rm "${cos_ver_prefix}" -r -f
          fi
        elif [[ "${CORP_LOCAL_WRITE}" -eq 1 ]]; then
          local old_dir="${REMOTE_DIR}/releases/${CHANNEL}/${ver}"
          if [[ "${DRY_RUN}" -eq 1 ]]; then
            echo "[dry-run] rm -rf -- ${old_dir}"
          else
            echo "[prune] Removing old corp release: ${old_dir}"
            rm -rf -- "${old_dir}"
          fi
        else
          local old_dir="${REMOTE_DIR}/releases/${CHANNEL}/${ver}"
          local q_old_dir
          printf -v q_old_dir '%q' "${old_dir}"
          if [[ "${DRY_RUN}" -eq 1 ]]; then
            echo "[dry-run] ssh -p ${SSH_PORT} ${SSH_DEST} rm -rf -- ${q_old_dir}"
          else
            echo "[prune] Removing old corp release: ${old_dir}"
            ssh -p "${SSH_PORT}" "${SSH_DEST}" "rm -rf -- ${q_old_dir}"
          fi
        fi
        deleted=$((deleted + 1))
        ;;
    esac
  done

  if [[ "${deleted}" -eq 0 ]]; then
    echo "[prune] Nothing to remove in releases/${CHANNEL}/ (keep=${KEEP_VERSIONS})."
  fi
}

AAPT2_BIN="$(find_aapt2 || true)"

declare -A PLAT_MANIFEST=()
declare -A PLAT_PRIMARY_FILE=()
declare -A PLAT_AUX_LIST=()
declare -A PLAT_VC=()
HAS_LINUX_PLATFORM=0

# Phase 0: Resolve, validate, sign, and verify ALL selected platforms before uploading anything.
for plat in "${PLATFORMS[@]}"; do
  p_file="${PKG_FILE}"
  p_vc="${VERSION_CODE}"
  p_aux_files=()

  if [[ -n "${METADATA_FILE}" ]]; then
    mapfile -t P_META < <(python3 - "${METADATA_FILE}" "${plat}" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
entry = (data.get("platforms") or {}).get(sys.argv[2])
if not isinstance(entry, dict):
    sys.exit(0)
primary = str(entry.get("file") or "")
vc = entry.get("version_code")
print(primary)
print("" if vc is None else str(vc))
seen = {primary} if primary else set()
for key in ("artifacts", "auxiliary_artifacts"):
    items = entry.get(key) or []
    if isinstance(items, list):
        for item in items:
            if isinstance(item, str) and item and item not in seen:
                seen.add(item)
                print(item)
PY
    )
    if [[ "${#P_META[@]}" -ge 2 ]]; then
      if [[ -z "${p_file}" && -n "${P_META[0]}" ]]; then
        if [[ "${P_META[0]}" = /* ]]; then
          p_file="${P_META[0]}"
        else
          p_file="${METADATA_DIR}/${P_META[0]}"
        fi
      fi
      if [[ -z "${p_vc}" && -n "${P_META[1]}" ]]; then
        p_vc="${P_META[1]}"
      fi
      if [[ "${#P_META[@]}" -gt 2 ]]; then
        for ((i=2; i<${#P_META[@]}; i++)); do
          aux_name="${P_META[i]}"
          aux_path="${aux_name}"
          if [[ "${aux_path}" != /* ]]; then
            aux_path="${METADATA_DIR}/${aux_name}"
          fi
          if [[ -f "${aux_path}" ]]; then
            p_aux_files+=("$(realpath "${aux_path}")")
          else
            echo "[warn] Auxiliary artifact listed in metadata not found on disk: ${aux_path}" >&2
          fi
        done
      fi
    fi
  fi

  if [[ -n "${p_file}" && "${p_file}" != /* && ! -f "${p_file}" && -n "${METADATA_DIR}" ]]; then
    if [[ -f "${METADATA_DIR}/${p_file}" ]]; then
      p_file="${METADATA_DIR}/${p_file}"
    fi
  fi

  if [[ -z "${p_file}" || -z "${p_vc}" ]]; then
    echo "ERROR: Missing package file or version_code for platform '${plat}'." >&2
    exit 2
  fi
  if [[ ! -f "${p_file}" ]]; then
    echo "ERROR: Package file not found for '${plat}': ${p_file}" >&2
    exit 1
  fi
  p_file="$(realpath "${p_file}")"

  if [[ "${p_file,,}" == *.apk && -n "${AAPT2_BIN}" ]]; then
    APK_BADGING="$("${AAPT2_BIN}" dump badging "${p_file}")" || {
      echo "ERROR: Failed to inspect APK with aapt2: ${p_file}" >&2
      exit 1
    }
    APK_VERSION_CODE="$(python3 -c 'import re, sys; m = re.search(r"versionCode='\''(\d+)'\''", sys.stdin.read()); print(m.group(1) if m else "")' <<< "${APK_BADGING}")"
    if [[ -z "${APK_VERSION_CODE}" ]]; then
      echo "ERROR: Could not extract versionCode from APK via aapt2: ${p_file}" >&2
      exit 1
    fi
    if [[ "${APK_VERSION_CODE}" != "${p_vc}" ]]; then
      echo "ERROR: APK versionCode mismatch for ${plat}: expected ${p_vc}, actual APK has ${APK_VERSION_CODE} (${p_file})." >&2
      exit 1
    fi
    echo "[publish] Verified ${plat} APK versionCode=${APK_VERSION_CODE}"
  fi

  p_basename="$(basename "${p_file}")"
  p_rel_dir="releases/${CHANNEL}/${VERSION}/${plat}"
  p_url="${BASE_URL}/${p_rel_dir}/${p_basename}"

  p_manifest="${TMP_DIR}/${plat}/manifest.json"
  mkdir -p "$(dirname "${p_manifest}")"

  SIGN_ARGS=(
    --file "${p_file}"
    --version "${VERSION}"
    --version-code "${p_vc}"
    --channel "${CHANNEL}"
    --platform "${plat}"
    --url "${p_url}"
    --rollout "${ROLLOUT}"
    --notes-zh "${NOTES_ZH}"
    --notes-en "${NOTES_EN}"
    --privkey "${PRIVKEY}"
    --out "${p_manifest}"
  )
  if [[ -n "${GIT_COMMIT}" ]]; then
    SIGN_ARGS+=(--git-commit "${GIT_COMMIT}")
  fi
  if [[ -n "${MIN_REQUIRED}" ]]; then
    SIGN_ARGS+=(--min-required "${MIN_REQUIRED}")
  fi
  if [[ -n "${NOTES_URL}" ]]; then
    SIGN_ARGS+=(--notes-url "${NOTES_URL}")
  fi

  "${MANIFEST_TOOL_BIN}" sign "${SIGN_ARGS[@]}"

  if [[ -n "${VERIFY_PUBKEY}" ]]; then
    "${MANIFEST_TOOL_BIN}" verify --manifest "${p_manifest}" --pubkey "${VERIFY_PUBKEY}"
  else
    echo "[warn] Skipping post-sign verify for ${plat}: pass --pubkey (or LZC_UPDATE_PUBKEY) to verify with non-64-byte privkey." >&2
  fi

  PLAT_MANIFEST["${plat}"]="${p_manifest}"
  PLAT_PRIMARY_FILE["${plat}"]="${p_file}"
  PLAT_VC["${plat}"]="${p_vc}"
  if [[ "${#p_aux_files[@]}" -gt 0 ]]; then
    PLAT_AUX_LIST["${plat}"]="$(printf '%s\n' "${p_aux_files[@]}")"
  else
    PLAT_AUX_LIST["${plat}"]=""
  fi
  if [[ "${plat}" == linux-* ]]; then
    HAS_LINUX_PLATFORM=1
  fi
done

if [[ "${TARGET}" == "cos" && "${ALLOW_OVERWRITE}" != "1" ]]; then
  echo "[publish] Verifying monotonic version against live cos (${BASE_URL}/latest/${CHANNEL}/)..."
  CHECK_TS="$(date +%s)"
  for plat in "${PLATFORMS[@]}"; do
    live_url="${BASE_URL}/latest/${CHANNEL}/${plat}.json?t=${CHECK_TS}"
    p_vc="${PLAT_VC["${plat}"]}"
    python3 - "${plat}" "${CHANNEL}" "${VERSION}" "${p_vc}" "${live_url}" <<'PY'
import json
import sys
import urllib.error
import urllib.request

plat, channel, new_ver, new_vc_str, live_url = sys.argv[1:6]
new_vc = int(new_vc_str)
new_tuple = tuple(int(x) for x in new_ver.split("."))

req = urllib.request.Request(live_url, headers={"Accept": "application/json", "Cache-Control": "no-cache"})
try:
    with urllib.request.urlopen(req, timeout=20) as resp:
        status = getattr(resp, "status", 200)
        if status != 200:
            raise SystemExit(f"ERROR: [monotonic] Unexpected HTTP {status} checking {live_url}")
        live_data = json.loads(resp.read().decode("utf-8"))
except urllib.error.HTTPError as e:
    if e.code == 404:
        print(f"[monotonic] {plat} ({channel}): no existing live manifest (404), allowing initial publish {new_ver}.")
        sys.exit(0)
    body = e.read().decode("utf-8", errors="replace")
    raise SystemExit(f"ERROR: [monotonic] HTTP {e.code} checking {live_url}: {body[:200]}")
except Exception as e:
    raise SystemExit(f"ERROR: [monotonic] Network/parse error checking {live_url}: {e}")

live_ver = str(live_data.get("version") or "").strip()
live_vc_raw = live_data.get("versionCode")
if not live_ver or live_vc_raw is None:
    raise SystemExit(f"ERROR: [monotonic] Invalid live manifest at {live_url}: missing version or versionCode")

live_vc = int(live_vc_raw)
live_tuple = tuple(int(x) for x in live_ver.split("."))

if not (new_tuple > live_tuple and new_vc > live_vc):
    raise SystemExit(
        f"ERROR: [monotonic] {plat} ({channel}) candidate version {new_ver} (versionCode={new_vc}) "
        f"does not strictly exceed live cos version {live_ver} (versionCode={live_vc}). "
        f"Run './scripts/bump-and-tag.sh --channel {channel} --bump patch|minor|major --push' "
        f"before building a new release (or pass --allow-overwrite only for emergency repair)."
    )

print(f"[monotonic] OK {plat} ({channel}): {live_ver} ({live_vc}) -> {new_ver} ({new_vc})")
PY
  done
elif [[ "${TARGET}" == "cos" && "${ALLOW_OVERWRITE}" == "1" ]]; then
  echo "[warn] [monotonic] --allow-overwrite / LZC_ALLOW_OVERWRITE=1 enabled; skipping live cos version check." >&2
fi

# Phase 1: Upload immutable versioned artifacts and manifests for ALL platforms.
echo "[publish] Phase 1: Uploading immutable release artifacts (target=${TARGET}, channel=${CHANNEL}, version=${VERSION})..."
for plat in "${PLATFORMS[@]}"; do
  p_rel_dir="releases/${CHANNEL}/${VERSION}/${plat}"
  p_file="${PLAT_PRIMARY_FILE["${plat}"]}"
  p_manifest="${PLAT_MANIFEST["${plat}"]}"

  upload_file "${p_file}" "${p_rel_dir}/$(basename "${p_file}")"

  if [[ -n "${PLAT_AUX_LIST["${plat}"]}" ]]; then
    while IFS= read -r aux_path; do
      [[ -n "${aux_path}" ]] || continue
      upload_file "${aux_path}" "${p_rel_dir}/$(basename "${aux_path}")"
    done <<< "${PLAT_AUX_LIST["${plat}"]}"
  fi

  upload_file "${p_manifest}" "${p_rel_dir}/manifest.json"
done

# Upload version-level SHA256SUMS and build-metadata.json if available.
if [[ -n "${METADATA_DIR}" && -f "${METADATA_DIR}/SHA256SUMS" ]]; then
  upload_file "${METADATA_DIR}/SHA256SUMS" "releases/${CHANNEL}/${VERSION}/SHA256SUMS"
fi
if [[ -n "${METADATA_FILE}" && -f "${METADATA_FILE}" ]]; then
  upload_file "${METADATA_FILE}" "releases/${CHANNEL}/${VERSION}/build-metadata.json"
fi

# Phase 2: Atomically update mutable latest pointers + install-linux.sh, then refresh CDN ONCE.
if [[ "${STAGE_ONLY}" -eq 1 ]]; then
  echo "[publish] --stage-only set: skipped mutable latest/${CHANNEL}/*.json updates and CDN refresh."
else
  echo "[publish] Phase 2: Atomically updating mutable latest/${CHANNEL}/*.json pointers..."
  for plat in "${PLATFORMS[@]}"; do
    upload_file "${PLAT_MANIFEST["${plat}"]}" "latest/${CHANNEL}/${plat}.json"
  done

  if [[ "${HAS_LINUX_PLATFORM}" -eq 1 && -f "${SCRIPT_DIR}/install-linux.sh" ]]; then
    upload_file "${SCRIPT_DIR}/install-linux.sh" "install-linux.sh"
  fi

  if [[ "${REFRESH_CDN}" -eq 1 ]]; then
    if [[ "${TARGET}" == "corp" ]]; then
      echo "[publish] Target is corp; skipping public CDN refresh."
    else
      CDN_PAYLOAD='{"Files": [{"Url":"https://dl.lazycat.cloud/lzc-browser/install-linux.sh"},{"Url":"https://dl.lazycatcloud.com/lzc-browser/install-linux.sh"},{"Url":"https://dl.lazycatmicroserver.com/lzc-browser/install-linux.sh"}],"Dirs": [{"Url":"https://dl.lazycat.cloud/lzc-browser/latest"},{"Url":"https://dl.lazycatcloud.com/lzc-browser/latest"},{"Url":"https://dl.lazycatmicroserver.com/lzc-browser/latest"}]}'
      if [[ "${DRY_RUN}" -eq 1 ]]; then
        echo "[dry-run] POST https://testflight.lazycat.cloud/api/cdn/refresh payload=${CDN_PAYLOAD}"
      elif [[ -n "${TESTFLIGHT_API_TOKEN:-}" ]]; then
        echo "[publish] Refreshing CDN cache..."
        curl -fsS -X POST \
          -H 'Content-Type: application/json' \
          -H "Authorization: Bearer ${TESTFLIGHT_API_TOKEN}" \
          'https://testflight.lazycat.cloud/api/cdn/refresh' \
          --data-raw "${CDN_PAYLOAD}"
        echo ""
      else
        echo "[warn] --refresh-cdn set but TESTFLIGHT_API_TOKEN is empty; skipping." >&2
      fi
    fi
  fi

  # Phase 3: Prune old versions beyond KEEP_VERSIONS (never delete versions referenced by live latest/<ch>/*.json).
  if [[ "${KEEP_VERSIONS}" -gt 0 ]]; then
    prune_old_releases
  else
    echo "[prune] Disabled (--keep-versions=0); keeping all historical versions."
  fi
fi

echo "[publish] Done (target=${TARGET}, channel=${CHANNEL}, version=${VERSION}, platforms=${PLATFORMS[*]}, stage_only=${STAGE_ONLY})."
if [[ "${DRY_RUN}" -eq 1 ]]; then
  echo "[publish] Dry-run manifests kept in: ${TMP_DIR}"
fi
