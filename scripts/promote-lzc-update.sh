#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BRIDGE_DIR="${ROOT_DIR}/services/lzc-bridge"
MANIFEST_TOOL_MOD_DIR="${ROOT_DIR}/tools/lzc-manifest-tool"
DEFAULT_CORP_SSH_DEST="root@192.168.1.189"

TARGET="cos"
CHANNEL="release"
VERSION=""
PLATFORM=""
ROLLOUT=""
MIN_REQUIRED_VERSION=""
CLEAR_MIN_REQUIRED=0
URL_OVERRIDE=""
NOTES_OVERRIDE=""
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
MANIFEST_DIR=""
REFRESH_CDN=0
DRY_RUN=0

ALL_KNOWN_PLATFORMS=(
  linux-x64 linux-arm64
  android-arm64 android-arm android-x64 android-x86
  win-x64 win-x86 win-arm64
  mac-arm64 mac-x64 mac-universal
)

usage() {
  cat <<'EOF'
Usage:
  promote-lzc-update.sh --channel <ch> --version <X.Y.Z> --platform <plat[,plat...]|all> [--privkey <b64|path>] [options]

Promotes, adjusts rollout / minRequiredVersion, or rolls back an already-staged immutable release
under releases/<channel>/<version>/<platform>/manifest.json by re-signing and atomically swapping
latest/<channel>/<platform>.json.

Options:
  --target <cos|corp>              Target server (default: cos)
  --channel <release|beta|nightly> Release channel (default: release; aliases: stable, testing, dev, development, canary)
  --version <X.Y.Z>                Staged version to promote or roll back to (required)
  --platform <plat[,...]|all>      Target platform(s) or 'all' (required)
  --rollout <0..100>               Update rollout percentage (optional; unchanged if omitted)
  --min-required-version <ver>     Set minRequiredVersion for mandatory update (alias: --min-required)
  --clear-min-required-version     Clear minRequiredVersion
  --url <url>                      Override package.url (single platform only)
  --notes <text>                   Override release notes text
  --privkey <b64|path>             Ed25519 private key base64 or file path (default: $LZC_BROWSER_UPDATE_SIGNING_KEY or keys/lzc-update-ed25519.key)
  --pubkey <b64|path>              Ed25519 public key(s) for verify (default: $LZC_UPDATE_PUBKEY, keys/lzc-update-ed25519.pub, or derived from privkey)
  --base-url <url>                 Download base URL (default: https://dl.lazycat.cloud/lzc-browser for cos; http://dl.corp.linakesi.cn/lzc-browser for corp)
  --cos-bucket <cos://...>         COS target prefix (default: cos://lzc-download-1301583638/lzc-browser)
  --ssh-dest <user@host>           Corp SSH target (default: $LZC_CORP_SSH_DEST or root@192.168.1.189)
  --ssh-port <port>                Corp SSH port (default: $LZC_CORP_SSH_PORT or 2022)
  --remote-dir <path>              Corp remote base dir (default: $LZC_CORP_REMOTE_DIR or /mnt/dl/lzc-browser)
  --manifest-dir <dir>             Local directory with staged manifests (<plat>/manifest.json) instead of fetching remotely
  --refresh-cdn                    Refresh public CDN cache once after updating latest/ (cos target only)
  --dry-run                        Print commands (and run local resign+verify if --manifest-dir is set) without mutating remote
  -h, --help                       Show this help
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

is_valid_platform() {
  case "$1" in
    linux-x64|linux-arm64|android-arm64|android-arm|android-x64|android-x86|win-x64|win-x86|win-arm64|mac-arm64|mac-x64|mac-universal) return 0 ;;
    *) return 1 ;;
  esac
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
    --channel) CHANNEL="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    --platform) PLATFORM="$2"; shift 2 ;;
    --rollout) ROLLOUT="$2"; shift 2 ;;
    --min-required-version|--min-required) MIN_REQUIRED_VERSION="$2"; shift 2 ;;
    --clear-min-required-version) CLEAR_MIN_REQUIRED=1; shift ;;
    --url) URL_OVERRIDE="$2"; shift 2 ;;
    --notes) NOTES_OVERRIDE="$2"; shift 2 ;;
    --privkey) PRIVKEY="$2"; shift 2 ;;
    --pubkey) PUBKEY="$2"; shift 2 ;;
    --base-url) BASE_URL="$2"; shift 2 ;;
    --cos-bucket) COS_BUCKET="$2"; shift 2 ;;
    --ssh-dest) SSH_DEST="$2"; SSH_DEST_EXPLICIT=1; shift 2 ;;
    --ssh-port) SSH_PORT="$2"; shift 2 ;;
    --remote-dir) REMOTE_DIR="$2"; shift 2 ;;
    --manifest-dir) MANIFEST_DIR="$2"; shift 2 ;;
    --refresh-cdn) REFRESH_CDN=1; shift ;;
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

CHANNEL="$(normalize_channel "${CHANNEL}")"

if [[ -z "${PRIVKEY}" && -f "${ROOT_DIR}/keys/lzc-update-ed25519.key" ]]; then
  PRIVKEY="${ROOT_DIR}/keys/lzc-update-ed25519.key"
  echo "[promote] Using default Ed25519 private key: ${PRIVKEY}"
fi
if [[ -z "${PUBKEY}" && -f "${ROOT_DIR}/keys/lzc-update-ed25519.pub" ]]; then
  PUBKEY="${ROOT_DIR}/keys/lzc-update-ed25519.pub"
fi

if [[ -z "${VERSION}" || -z "${PLATFORM}" || -z "${PRIVKEY}" ]]; then
  echo "ERROR: --version, --platform, and --privkey (or keys/lzc-update-ed25519.key) are required." >&2
  usage >&2
  exit 2
fi

if [[ ! "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: Invalid --version '${VERSION}', expected X.Y.Z." >&2
  exit 2
fi

if [[ -n "${ROLLOUT}" ]]; then
  if [[ ! "${ROLLOUT}" =~ ^[0-9]+$ ]] || (( ROLLOUT < 0 || ROLLOUT > 100 )); then
    echo "ERROR: Invalid --rollout '${ROLLOUT}', expected integer 0..100." >&2
    exit 2
  fi
fi

if [[ -n "${MIN_REQUIRED_VERSION}" && "${CLEAR_MIN_REQUIRED}" -eq 1 ]]; then
  echo "ERROR: --min-required-version and --clear-min-required-version are mutually exclusive." >&2
  exit 2
fi

if [[ -f "${PRIVKEY}" ]]; then
  PRIVKEY="$(realpath "${PRIVKEY}")"
fi
if [[ -n "${PUBKEY}" && -f "${PUBKEY}" ]]; then
  PUBKEY="$(realpath "${PUBKEY}")"
fi
if [[ -n "${MANIFEST_DIR}" ]]; then
  if [[ ! -d "${MANIFEST_DIR}" ]]; then
    echo "ERROR: --manifest-dir not found: ${MANIFEST_DIR}" >&2
    exit 1
  fi
  MANIFEST_DIR="$(realpath "${MANIFEST_DIR}")"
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
  echo "[promote] Corp target using local direct write -> ${REMOTE_DIR}"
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

TMP_DIR="${ROOT_DIR}/.tmp/promote-${TARGET}-${CHANNEL}-${VERSION}-$$"
mkdir -p "${TMP_DIR}"
cleanup() {
  if [[ "${DRY_RUN}" -eq 0 ]]; then
    rm -rf "${TMP_DIR}"
  else
    rm -f "${TMP_DIR}/lzc-manifest-tool"
  fi
}
trap cleanup EXIT

find_local_manifest() {
  local plat="$1"
  local candidate
  for candidate in \
    "${MANIFEST_DIR}/${plat}/manifest.json" \
    "${MANIFEST_DIR}/releases/${CHANNEL}/${VERSION}/${plat}/manifest.json" \
    "${MANIFEST_DIR}/${plat}.json"; do
    if [[ -f "${candidate}" ]]; then
      echo "${candidate}"
      return 0
    fi
  done
  return 1
}

fetch_remote_file() {
  local rel_remote="$1"
  local local_dest="$2"
  rel_remote="${rel_remote#/}"
  mkdir -p "$(dirname "${local_dest}")"
  if [[ "${TARGET}" == "cos" ]]; then
    coscli cp "${COS_BUCKET}/${rel_remote}" "${local_dest}"
  elif [[ "${CORP_LOCAL_WRITE}" -eq 1 ]]; then
    cp -f "${REMOTE_DIR}/${rel_remote}" "${local_dest}"
  else
    scp -O -P "${SSH_PORT}" "${SSH_DEST}:${REMOTE_DIR}/${rel_remote}" "${local_dest}"
  fi
}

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

# Discover platforms when --platform all is passed.
PLATFORMS=()
if [[ "${PLATFORM}" == "all" ]]; then
  if [[ -n "${MANIFEST_DIR}" ]]; then
    for p in "${ALL_KNOWN_PLATFORMS[@]}"; do
      if find_local_manifest "${p}" >/dev/null 2>&1; then
        PLATFORMS+=("${p}")
      fi
    done
  elif [[ "${DRY_RUN}" -eq 1 ]]; then
    echo "[dry-run] Would discover staged platforms from releases/${CHANNEL}/${VERSION}/build-metadata.json (target=${TARGET})"
    PLATFORMS=("${ALL_KNOWN_PLATFORMS[@]}")
  else
    REMOTE_META="${TMP_DIR}/build-metadata.json"
    if fetch_remote_file "releases/${CHANNEL}/${VERSION}/build-metadata.json" "${REMOTE_META}" >/dev/null 2>&1 && [[ -f "${REMOTE_META}" ]]; then
      mapfile -t PLATFORMS < <(python3 - "${REMOTE_META}" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
for name in sorted((data.get("platforms") or {}).keys()):
    print(name)
PY
      )
    else
      if [[ "${TARGET}" == "corp" ]]; then
        if [[ "${CORP_LOCAL_WRITE}" -eq 1 ]]; then
          while IFS= read -r entry; do
            entry="${entry%/}"
            if is_valid_platform "${entry}"; then
              PLATFORMS+=("${entry}")
            fi
          done < <(ls -1 "${REMOTE_DIR}/releases/${CHANNEL}/${VERSION}" 2>/dev/null || true)
        else
          local_q_ver=""
          printf -v local_q_ver '%q' "${REMOTE_DIR}/releases/${CHANNEL}/${VERSION}"
          while IFS= read -r entry; do
            entry="${entry%/}"
            if is_valid_platform "${entry}"; then
              PLATFORMS+=("${entry}")
            fi
          done < <(ssh -p "${SSH_PORT}" "${SSH_DEST}" "ls -1 ${local_q_ver}" 2>/dev/null || true)
        fi
      else
        while IFS= read -r line; do
          for p in "${ALL_KNOWN_PLATFORMS[@]}"; do
            if [[ "${line}" == *"/${p}/"* || "${line}" == *"${p}/"* ]]; then
              if [[ ! " ${PLATFORMS[*]} " == *" ${p} "* ]]; then
                PLATFORMS+=("${p}")
              fi
            fi
          done
        done < <(coscli ls "${COS_BUCKET}/releases/${CHANNEL}/${VERSION}/" -r 2>/dev/null || true)
      fi
    fi
  fi

  if [[ "${#PLATFORMS[@]}" -eq 0 ]]; then
    echo "ERROR: No staged platforms discovered for ${CHANNEL}/${VERSION}." >&2
    exit 1
  fi
else
  IFS=',' read -r -a RAW_PLATFORMS <<< "${PLATFORM}"
  for p in "${RAW_PLATFORMS[@]}"; do
    p="${p//[[:space:]]/}"
    [[ -n "${p}" ]] || continue
    if ! is_valid_platform "${p}"; then
      echo "ERROR: Unsupported platform '${p}'." >&2
      exit 2
    fi
    PLATFORMS+=("${p}")
  done
  if [[ "${#PLATFORMS[@]}" -eq 0 ]]; then
    echo "ERROR: Empty --platform list." >&2
    exit 2
  fi
fi

if [[ "${#PLATFORMS[@]}" -gt 1 && -n "${URL_OVERRIDE}" ]]; then
  echo "ERROR: --url can only be used with a single platform." >&2
  exit 2
fi

BUILD_LOCAL_TOOL=1
if [[ "${DRY_RUN}" -eq 1 && -z "${MANIFEST_DIR}" ]]; then
  BUILD_LOCAL_TOOL=0
fi

MANIFEST_TOOL_BIN="${LZC_MANIFEST_TOOL_BIN:-}"
if [[ "${BUILD_LOCAL_TOOL}" -eq 1 ]]; then
  if [[ -z "${MANIFEST_TOOL_BIN}" || ! -x "${MANIFEST_TOOL_BIN}" ]]; then
    MANIFEST_TOOL_BIN="${TMP_DIR}/lzc-manifest-tool"
    echo "[promote] Building lzc-manifest-tool..."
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
fi

RESIGN_EXTRA_ARGS=()
if [[ -n "${ROLLOUT}" ]]; then
  RESIGN_EXTRA_ARGS+=(--rollout "${ROLLOUT}")
fi
if [[ -n "${MIN_REQUIRED_VERSION}" ]]; then
  RESIGN_EXTRA_ARGS+=(--min-required-version "${MIN_REQUIRED_VERSION}")
fi
if [[ "${CLEAR_MIN_REQUIRED}" -eq 1 ]]; then
  RESIGN_EXTRA_ARGS+=(--clear-min-required-version)
fi
if [[ -n "${URL_OVERRIDE}" ]]; then
  RESIGN_EXTRA_ARGS+=(--url "${URL_OVERRIDE}")
fi
if [[ -n "${NOTES_OVERRIDE}" ]]; then
  RESIGN_EXTRA_ARGS+=(--notes "${NOTES_OVERRIDE}")
fi

declare -A RESIGNED_MANIFESTS=()

# Phase 1: Fetch, resign, and verify ALL platforms before mutating any latest/ pointer.
for plat in "${PLATFORMS[@]}"; do
  p_dir="${TMP_DIR}/${plat}"
  mkdir -p "${p_dir}"
  in_manifest="${p_dir}/in-manifest.json"
  out_manifest="${p_dir}/manifest.json"
  rel_manifest="releases/${CHANNEL}/${VERSION}/${plat}/manifest.json"

  if [[ -n "${MANIFEST_DIR}" ]]; then
    local_src="$(find_local_manifest "${plat}" || true)"
    if [[ -z "${local_src}" ]]; then
      echo "ERROR: Manifest for '${plat}' not found under --manifest-dir ${MANIFEST_DIR}" >&2
      exit 1
    fi
    cp -f "${local_src}" "${in_manifest}"
  elif [[ "${DRY_RUN}" -eq 1 ]]; then
    if [[ "${TARGET}" == "cos" ]]; then
      echo "[dry-run] coscli cp ${COS_BUCKET}/${rel_manifest} ${in_manifest}"
    elif [[ "${CORP_LOCAL_WRITE}" -eq 1 ]]; then
      echo "[dry-run] cp -f ${REMOTE_DIR}/${rel_manifest} ${in_manifest}"
    else
      echo "[dry-run] scp -O -P ${SSH_PORT} ${SSH_DEST}:${REMOTE_DIR}/${rel_manifest} ${in_manifest}"
    fi
    echo "[dry-run] lzc-manifest-tool resign --in ${in_manifest} --privkey <redacted> --out ${out_manifest} ${RESIGN_EXTRA_ARGS[*]}"
    echo "[dry-run] lzc-manifest-tool verify --manifest ${out_manifest} --pubkey <redacted>"
    RESIGNED_MANIFESTS["${plat}"]="${out_manifest}"
    continue
  else
    fetch_remote_file "${rel_manifest}" "${in_manifest}"
  fi

  # Validate that the staged manifest matches requested channel/version/platform.
  python3 - "${in_manifest}" "${CHANNEL}" "${VERSION}" "${plat}" <<'PY'
import json
import sys

path, want_ch, want_ver, want_plat = sys.argv[1:5]
with open(path, "r", encoding="utf-8") as f:
    m = json.load(f)
got_ch = m.get("channel")
got_ver = m.get("version")
got_plat = m.get("platform")
if got_ch != want_ch or got_ver != want_ver or got_plat != want_plat:
    raise SystemExit(
        f"ERROR: Staged manifest mismatch in {path}: got ({got_ch}, {got_ver}, {got_plat}), "
        f"expected ({want_ch}, {want_ver}, {want_plat})"
    )
PY

  "${MANIFEST_TOOL_BIN}" resign \
    --in "${in_manifest}" \
    --privkey "${PRIVKEY}" \
    --out "${out_manifest}" \
    "${RESIGN_EXTRA_ARGS[@]}"

  if [[ -n "${VERIFY_PUBKEY}" ]]; then
    "${MANIFEST_TOOL_BIN}" verify --manifest "${out_manifest}" --pubkey "${VERIFY_PUBKEY}"
  else
    echo "[warn] Skipping post-resign verify for ${plat}: pass --pubkey (or LZC_UPDATE_PUBKEY)." >&2
  fi

  RESIGNED_MANIFESTS["${plat}"]="${out_manifest}"
done

# Phase 2: Atomically update latest/<channel>/<platform>.json pointers.
echo "[promote] Updating latest/${CHANNEL}/*.json pointers (target=${TARGET}, version=${VERSION})..."
for plat in "${PLATFORMS[@]}"; do
  upload_file "${RESIGNED_MANIFESTS["${plat}"]}" "latest/${CHANNEL}/${plat}.json"
done

# Phase 3: Refresh public CDN once (cos target only).
if [[ "${REFRESH_CDN}" -eq 1 ]]; then
  if [[ "${TARGET}" == "corp" ]]; then
    echo "[promote] Target is corp; skipping public CDN refresh."
  else
    CDN_PAYLOAD='{"Files": [{"Url":"https://dl.lazycat.cloud/lzc-browser/install-linux.sh"},{"Url":"https://dl.lazycatcloud.com/lzc-browser/install-linux.sh"},{"Url":"https://dl.lazycatmicroserver.com/lzc-browser/install-linux.sh"}],"Dirs": [{"Url":"https://dl.lazycat.cloud/lzc-browser/latest"},{"Url":"https://dl.lazycatcloud.com/lzc-browser/latest"},{"Url":"https://dl.lazycatmicroserver.com/lzc-browser/latest"}]}'
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "[dry-run] POST https://testflight.lazycat.cloud/api/cdn/refresh payload=${CDN_PAYLOAD}"
    elif [[ -n "${TESTFLIGHT_API_TOKEN:-}" ]]; then
      echo "[promote] Refreshing CDN cache..."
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

echo "[promote] Done (target=${TARGET}, channel=${CHANNEL}, version=${VERSION}, platforms=${PLATFORMS[*]})."
if [[ "${DRY_RUN}" -eq 1 && -n "${MANIFEST_DIR}" ]]; then
  echo "[promote] Dry-run manifests kept in: ${TMP_DIR}"
fi
