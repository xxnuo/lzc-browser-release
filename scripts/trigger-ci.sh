#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

JENKINS_ENV_FILE="${LZC_JENKINS_ENV_FILE:-${ROOT_DIR}/keys/jenkins.env}"
if [[ -f "${JENKINS_ENV_FILE}" ]]; then
  # Load defaults from private keys/jenkins.env without overriding caller env vars.
  while IFS= read -r raw_line || [[ -n "${raw_line}" ]]; do
    line="${raw_line#"${raw_line%%[![:space:]]*}"}"
    [[ -z "${line}" || "${line}" == \#* ]] && continue
    [[ "${line}" == export\ * ]] && line="${line#export }"
    if [[ "${line}" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      key="${BASH_REMATCH[1]}"
      val="${BASH_REMATCH[2]}"
      val="${val#"${val%%[![:space:]]*}"}"
      val="${val%"${val##*[![:space:]]}"}"
      if [[ "${val}" =~ ^\"(.*)\"$ || "${val}" =~ ^\'(.*)\'$ ]]; then
        val="${BASH_REMATCH[1]}"
      fi
      case "${key}" in
        JENKINS_URL|JENKINS_JOB|JENKINS_USER|JENKINS_API_TOKEN|JENKINS_TRIGGER_TOKEN)
          if [[ -z "${!key:-}" ]]; then
            export "${key}=${val}"
          fi
          ;;
      esac
    fi
  done < "${JENKINS_ENV_FILE}"
fi

JENKINS_URL="${JENKINS_URL:-https://ci.linakesi.com}"
JENKINS_JOB="${JENKINS_JOB:-lzc-browser}"
TARGET="corp"
CHANNEL="nightly"
ACTION="publish"
VERSION_SELECT="latest"
ROLLOUT="100"
RELEASE_TAG=""
CI_DRY_RUN="false"
LOCAL_DRY_RUN=0
WAIT_BUILD=0
WAIT_TIMEOUT=900
ALLOW_COS=0
ALL_CHANNELS=0

usage() {
  cat <<'EOF'
Usage:
  scripts/trigger-ci.sh [options]

Trigger the Jenkins release job (https://ci.linakesi.com/job/lzc-browser)
for internal corp testing. Automated triggers are locked to --target corp by default;
public cos releases should be triggered manually in the Jenkins UI (unless --allow-cos is passed).

Options:
  --target <corp|cos>          Target environment (default: corp)
  --allow-cos                  Explicitly allow triggering TARGET=cos from CLI
  --channel <ch>               Channel: nightly | beta | release (default: nightly)
  --all-channels               Trigger corp publish for all 3 channels (nightly, beta, release)
                               using VERSION_SELECT=latest (mutually exclusive with --tag)
  --action <act>               publish | promote | stage | purge (default: publish)
  --version-select <sel>       latest | prev (default: latest)
  --rollout <0..100>           Rollout percentage (default: 100)
  --tag <tag>                  Optional explicit Forgejo release tag (default: empty = auto-select)
  --ci-dry-run                 Pass DRY_RUN=true to Jenkins job
  --wait                       Wait for Jenkins queue & build completion (requires JENKINS_USER + JENKINS_API_TOKEN)
  --wait-timeout <sec>         Max seconds to wait when --wait is set (default: 900)
  --jenkins-url <url>          Jenkins base URL (default: https://ci.linakesi.com)
  --job <name>                 Jenkins job name (default: lzc-browser)
  --local-dry-run              Print planned Jenkins request without making HTTP calls
  -h, --help                   Show this help

Auth (env vars or private keys/jenkins.env):
  Mode A (recommended, supports --wait):
    JENKINS_USER               Jenkins username
    JENKINS_API_TOKEN          Jenkins API Token (User -> Configure -> API Token)
  Mode B (remote trigger token, no --wait):
    JENKINS_TRIGGER_TOKEN      Job "Trigger builds remotely" token
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) TARGET="$2"; shift 2 ;;
    --allow-cos) ALLOW_COS=1; shift ;;
    --channel) CHANNEL="$2"; shift 2 ;;
    --all-channels) ALL_CHANNELS=1; shift ;;
    --action) ACTION="$2"; shift 2 ;;
    --version-select) VERSION_SELECT="$2"; shift 2 ;;
    --rollout) ROLLOUT="$2"; shift 2 ;;
    --tag) RELEASE_TAG="$2"; shift 2 ;;
    --ci-dry-run) CI_DRY_RUN="true"; shift ;;
    --wait) WAIT_BUILD=1; shift ;;
    --wait-timeout) WAIT_TIMEOUT="$2"; shift 2 ;;
    --jenkins-url) JENKINS_URL="$2"; shift 2 ;;
    --job) JENKINS_JOB="$2"; shift 2 ;;
    --local-dry-run) LOCAL_DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "${TARGET,,}" in
  corp) TARGET="corp" ;;
  cos) TARGET="cos" ;;
  *)
    echo "ERROR: Invalid --target '${TARGET}', expected corp|cos." >&2
    exit 2
    ;;
esac

if [[ "${TARGET}" == "cos" && "${ALLOW_COS}" -ne 1 ]]; then
  cat >&2 <<'EOF'
ERROR: Automated CLI trigger for TARGET=cos is blocked by default.
Public COS CDN releases should be triggered manually in the Jenkins UI (https://ci.linakesi.com/).
If you intentionally want to trigger cos from CLI, pass --allow-cos explicitly.
EOF
  exit 2
fi

if [[ "${ALL_CHANNELS}" -eq 1 && -n "${RELEASE_TAG}" ]]; then
  echo "ERROR: --all-channels and --tag are mutually exclusive." >&2
  exit 2
fi

normalize_channel() {
  case "${1,,}" in
    nightly|dev|development|canary) echo "nightly" ;;
    beta|testing) echo "beta" ;;
    release|stable) echo "release" ;;
    *)
      echo "ERROR: Invalid --channel '${1}', expected nightly|beta|release." >&2
      exit 2
      ;;
  esac
}

case "${ACTION,,}" in
  publish) ACTION="publish" ;;
  promote) ACTION="promote" ;;
  stage) ACTION="stage" ;;
  purge) ACTION="purge" ;;
  *)
    echo "ERROR: Invalid --action '${ACTION}', expected publish|promote|stage|purge." >&2
    exit 2
    ;;
esac

case "${VERSION_SELECT,,}" in
  latest) VERSION_SELECT="latest" ;;
  prev) VERSION_SELECT="prev" ;;
  *)
    echo "ERROR: Invalid --version-select '${VERSION_SELECT}', expected latest|prev." >&2
    exit 2
    ;;
esac

if ! [[ "${ROLLOUT}" =~ ^[0-9]+$ ]] || (( ROLLOUT < 0 || ROLLOUT > 100 )); then
  echo "ERROR: Invalid --rollout '${ROLLOUT}', expected 0..100." >&2
  exit 2
fi

if ! [[ "${WAIT_TIMEOUT}" =~ ^[0-9]+$ ]] || (( WAIT_TIMEOUT <= 0 )); then
  echo "ERROR: Invalid --wait-timeout '${WAIT_TIMEOUT}'." >&2
  exit 2
fi

CHANNELS_TO_RUN=()
if [[ "${ALL_CHANNELS}" -eq 1 ]]; then
  if [[ "${ACTION}" == "purge" ]]; then
    echo "ERROR: --action purge cannot be combined with --all-channels." >&2
    exit 2
  fi
  CHANNELS_TO_RUN=(nightly beta release)
else
  CHANNELS_TO_RUN=("$(normalize_channel "${CHANNEL}")")
fi

if [[ "${ACTION}" == "purge" && "${CHANNELS_TO_RUN[0]}" == "release" ]]; then
  echo "ERROR: --action purge only allows nightly or beta channel (refusing release)." >&2
  exit 2
fi

# Map CLI values to exact Jenkinsfile choice strings.
case "${TARGET}" in
  corp) JENKINS_TARGET="内网测试 (corp)" ;;
  cos) JENKINS_TARGET="公网正式 (cos)" ;;
esac

case "${ACTION}" in
  publish) JENKINS_ACTION="完整发布 (上传包并立即生效)" ;;
  promote) JENKINS_ACTION="调整灰度或回滚 (仅切更新指针)" ;;
  stage) JENKINS_ACTION="仅上传暂存 (不对外生效)" ;;
  purge) JENKINS_ACTION="清理测试渠道 (仅 nightly/beta)" ;;
esac

case "${VERSION_SELECT}" in
  latest) JENKINS_VERSION_SELECT="最新版 (自动拉取该渠道最新 Release)" ;;
  prev) JENKINS_VERSION_SELECT="上一版 (回滚到上一个已发布版本)" ;;
esac

JENKINS_URL="${JENKINS_URL%/}"

AUTH_MODE=""
if [[ -n "${JENKINS_USER:-}" && -n "${JENKINS_API_TOKEN:-}" ]]; then
  AUTH_MODE="api_token"
elif [[ -n "${JENKINS_TRIGGER_TOKEN:-}" ]]; then
  AUTH_MODE="trigger_token"
  if [[ "${WAIT_BUILD}" -eq 1 ]]; then
    echo "[trigger-ci][warn] --wait requires JENKINS_USER + JENKINS_API_TOKEN; continuing without waiting." >&2
    WAIT_BUILD=0
  fi
elif [[ "${LOCAL_DRY_RUN}" -eq 1 ]]; then
  AUTH_MODE="unconfigured"
else
  cat >&2 <<EOF
ERROR: Jenkins authentication is not configured.
Configure either:
  1. JENKINS_USER + JENKINS_API_TOKEN (recommended; supports --wait), OR
  2. JENKINS_TRIGGER_TOKEN (Jenkins job remote trigger token)
via environment variables or ${JENKINS_ENV_FILE}.
EOF
  exit 1
fi

run_python() {
  if command -v uv >/dev/null 2>&1 && [[ -f "${ROOT_DIR}/pyproject.toml" ]]; then
    uv run python "$@"
  else
    python3 "$@"
  fi
}

trigger_one() {
  local ch="$1"
  if [[ "${LOCAL_DRY_RUN}" -eq 1 ]]; then
    echo "[local-dry-run] POST ${JENKINS_URL}/job/${JENKINS_JOB}/buildWithParameters (auth=${AUTH_MODE})"
    echo "  TARGET         = ${JENKINS_TARGET}"
    echo "  CHANNEL        = ${ch}"
    echo "  ACTION         = ${JENKINS_ACTION}"
    echo "  VERSION_SELECT = ${JENKINS_VERSION_SELECT}"
    echo "  ROLLOUT_PERCENT= ${ROLLOUT}"
    echo "  RELEASE_TAG    = ${RELEASE_TAG:-"(auto)"}"
    echo "  DRY_RUN        = ${CI_DRY_RUN}"
    echo "  WAIT_BUILD     = ${WAIT_BUILD}"
    return 0
  fi

  run_python - \
    "${JENKINS_URL}" \
    "${JENKINS_JOB}" \
    "${AUTH_MODE}" \
    "${JENKINS_TARGET}" \
    "${ch}" \
    "${JENKINS_ACTION}" \
    "${JENKINS_VERSION_SELECT}" \
    "${ROLLOUT}" \
    "${RELEASE_TAG}" \
    "${CI_DRY_RUN}" \
    "${WAIT_BUILD}" \
    "${WAIT_TIMEOUT}" <<'PY'
import base64
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

(
    jenkins_url,
    job_name,
    auth_mode,
    p_target,
    p_channel,
    p_action,
    p_ver_sel,
    p_rollout,
    p_tag,
    p_dry_run,
    wait_flag,
    wait_timeout_s,
) = sys.argv[1:13]

wait_build = wait_flag == "1"
wait_timeout = int(wait_timeout_s)

base_headers = {}
if auth_mode == "api_token":
    user = os.environ["JENKINS_USER"]
    tok = os.environ["JENKINS_API_TOKEN"]
    creds = base64.b64encode(f"{user}:{tok}".encode("utf-8")).decode("ascii")
    base_headers["Authorization"] = f"Basic {creds}"

# Fetch optional CSRF crumb when authenticated via API token.
if auth_mode == "api_token":
    crumb_url = f"{jenkins_url}/crumbIssuer/api/json"
    req = urllib.request.Request(crumb_url, headers=base_headers)
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            crumb_data = json.loads(resp.read().decode("utf-8"))
            field = crumb_data.get("crumbRequestField")
            val = crumb_data.get("crumb")
            if field and val:
                base_headers[field] = val
    except urllib.error.HTTPError as e:
        if e.code != 404:
            raise SystemExit(f"ERROR: Failed to fetch Jenkins CSRF crumb ({e.code}): {e.read().decode('utf-8', 'replace')}")

encoded_job = urllib.parse.quote(job_name, safe="")
trigger_url = f"{jenkins_url}/job/{encoded_job}/buildWithParameters"
if auth_mode == "trigger_token":
    trigger_url += "?" + urllib.parse.urlencode({"token": os.environ["JENKINS_TRIGGER_TOKEN"]})

form = urllib.parse.urlencode([
    ("TARGET", p_target),
    ("CHANNEL", p_channel),
    ("ACTION", p_action),
    ("VERSION_SELECT", p_ver_sel),
    ("ROLLOUT_PERCENT", p_rollout),
    ("RELEASE_TAG", p_tag),
    ("DRY_RUN", p_dry_run),
]).encode("utf-8")

post_headers = dict(base_headers)
post_headers["Content-Type"] = "application/x-www-form-urlencoded"
req = urllib.request.Request(trigger_url, data=form, headers=post_headers, method="POST")

try:
    with urllib.request.urlopen(req, timeout=30) as resp:
        status = resp.status
        queue_url = resp.headers.get("Location", "")
except urllib.error.HTTPError as e:
    body = e.read().decode("utf-8", errors="replace")
    raise SystemExit(f"ERROR: Jenkins trigger failed ({e.code}): {body}")

print(f"[trigger-ci] Triggered {job_name} (channel={p_channel}, target={p_target}, status={status})")
if queue_url:
    print(f"[trigger-ci] Queue URL: {queue_url}")

if not wait_build:
    sys.exit(0)

if not queue_url:
    raise SystemExit("ERROR: Jenkins did not return a Location queue URL; cannot wait.")

deadline = time.time() + wait_timeout
build_url = ""
print("[trigger-ci] Waiting for Jenkins queue assignment...")
while time.time() < deadline:
    q_api = queue_url.rstrip("/") + "/api/json"
    q_req = urllib.request.Request(q_api, headers=base_headers)
    with urllib.request.urlopen(q_req, timeout=20) as resp:
        q_data = json.loads(resp.read().decode("utf-8"))
    if q_data.get("cancelled"):
        raise SystemExit("ERROR: Jenkins queued item was cancelled.")
    exe = q_data.get("executable") or {}
    if exe.get("url"):
        build_url = exe["url"]
        break
    time.sleep(2)

if not build_url:
    raise SystemExit(f"ERROR: Timed out waiting for Jenkins queue item after {wait_timeout}s.")

print(f"[trigger-ci] Build started: {build_url}")
while time.time() < deadline:
    b_api = build_url.rstrip("/") + "/api/json"
    b_req = urllib.request.Request(b_api, headers=base_headers)
    with urllib.request.urlopen(b_req, timeout=20) as resp:
        b_data = json.loads(resp.read().decode("utf-8"))
    if not b_data.get("building", True):
        result = b_data.get("result") or "UNKNOWN"
        console_url = build_url.rstrip("/") + "/console"
        print(f"[trigger-ci] Build finished: result={result} console={console_url}")
        if result != "SUCCESS":
            raise SystemExit(1)
        sys.exit(0)
    time.sleep(4)

raise SystemExit(f"ERROR: Timed out waiting for Jenkins build {build_url} after {wait_timeout}s.")
PY
}

for ch in "${CHANNELS_TO_RUN[@]}"; do
  trigger_one "${ch}"
done
