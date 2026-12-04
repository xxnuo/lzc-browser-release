#!/usr/bin/env bash
set -euo pipefail

CHANNEL="release"
ARCH=""
VERSION=""
BASE_URL=""
ARCHIVE_PATH=""
INSTALL_DIR="${LZC_BROWSER_INSTALL_DIR:-}"

normalize_channel() {
  local raw="${1,,}"
  case "${raw}" in
    release|stable) echo "release" ;;
    beta|testing) echo "beta" ;;
    nightly|dev|development|canary) echo "nightly" ;;
    *)
      echo "ERROR: Invalid channel '$1', expected release|beta|nightly (aliases: stable, testing, dev, development, canary)." >&2
      exit 2
      ;;
  esac
}

detect_arch() {
  local machine
  machine="$(uname -m)"
  case "${machine}" in
    x86_64|amd64) echo "x64" ;;
    aarch64|arm64) echo "arm64" ;;
    *)
      echo "ERROR: Unsupported Linux architecture '${machine}' (expected x86_64/amd64 or aarch64/arm64; pass --arch <x64|arm64>)." >&2
      exit 2
      ;;
  esac
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --channel)
      CHANNEL="$(normalize_channel "$2")"
      shift 2
      ;;
    --beta) CHANNEL="beta"; shift ;;
    --nightly|--dev) CHANNEL="nightly"; shift ;;
    --arch)
      case "$2" in
        x64|amd64) ARCH="x64" ;;
        arm64|aarch64) ARCH="arm64" ;;
        *)
          echo "ERROR: Invalid arch '$2', expected x64|arm64." >&2
          exit 2
          ;;
      esac
      shift 2
      ;;
    --version) VERSION="$2"; shift 2 ;;
    --base-url) BASE_URL="$2"; shift 2 ;;
    --archive) ARCHIVE_PATH="$2"; shift 2 ;;
    --install-dir) INSTALL_DIR="$2"; shift 2 ;;
    -h|--help)
      cat <<'EOF'
Usage: install-linux.sh [options]

Options:
  --channel <release|beta|nightly>  Install channel (default: release; aliases: stable, testing, dev, development, canary)
  --beta                            Shortcut for --channel beta
  --nightly, --dev                  Shortcut for --channel nightly
  --arch <x64|arm64>                Target architecture (default: auto-detected)
  --version <X.Y.Z>                 Install a specific release version instead of latest
  --base-url <url>                  Update server base URL (default: https://dl.lazycat.cloud/lzc-browser)
  --archive <path>                  Install from a local archive (.zip/.tar.zst/.tar.gz)
  --install-dir <dir>               Override installation directory (default: ~/.local/share/lzc-browser[-beta|-nightly])
  -h, --help                        Show this help
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

case "${CHANNEL}" in
  release)
    BIN_NAME="lzc-browser"
    DESKTOP_NAME="lzc-browser.desktop"
    ICON_NAME="lzc-browser"
    APP_DISPLAY_NAME="LazyCat Browser"
    LOGO_SUFFIX=""
    ;;
  beta)
    BIN_NAME="lzc-browser-beta"
    DESKTOP_NAME="lzc-browser-beta.desktop"
    ICON_NAME="lzc-browser-beta"
    APP_DISPLAY_NAME="LazyCat Browser Beta"
    LOGO_SUFFIX="_beta"
    ;;
  nightly)
    BIN_NAME="lzc-browser-nightly"
    DESKTOP_NAME="lzc-browser-nightly.desktop"
    ICON_NAME="lzc-browser-nightly"
    APP_DISPLAY_NAME="LazyCat Browser Nightly"
    LOGO_SUFFIX="_nightly"
    ;;
esac

if [[ -z "${INSTALL_DIR}" ]]; then
  INSTALL_DIR="${HOME}/.local/share/${BIN_NAME}"
fi

if [[ -z "${ARCH}" ]]; then
  ARCH="$(detect_arch)"
fi

if [[ -z "${BASE_URL}" ]]; then
  BASE_URL="https://dl.lazycat.cloud/lzc-browser"
fi
BASE_URL="${BASE_URL%/}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

LOCAL_ARCHIVE="${ARCHIVE_PATH}"
if [[ -z "${LOCAL_ARCHIVE}" ]]; then
  if [[ -n "${VERSION}" ]]; then
    MANIFEST_URL="${BASE_URL}/releases/${CHANNEL}/${VERSION}/linux-${ARCH}/manifest.json"
  else
    MANIFEST_URL="${BASE_URL}/latest/${CHANNEL}/linux-${ARCH}.json"
  fi
  echo "[install] Fetching manifest: ${MANIFEST_URL}"
  MANIFEST_JSON="${TMP_DIR}/manifest.json"
  curl -fsSL "${MANIFEST_URL}" -o "${MANIFEST_JSON}"

  PKG_URL="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["package"]["url"])' "${MANIFEST_JSON}")"
  EXPECTED_SHA256="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["package"]["sha256"])' "${MANIFEST_JSON}")"
  PKG_NAME="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["package"]["filename"])' "${MANIFEST_JSON}")"

  LOCAL_ARCHIVE="${TMP_DIR}/${PKG_NAME}"
  echo "[install] Downloading ${PKG_URL}..."
  curl -fSL --progress-bar "${PKG_URL}" -o "${LOCAL_ARCHIVE}"

  ACTUAL_SHA256="$(sha256sum "${LOCAL_ARCHIVE}" | awk '{print $1}')"
  if [[ "${ACTUAL_SHA256}" != "${EXPECTED_SHA256}" ]]; then
    echo "ERROR: sha256 mismatch: got ${ACTUAL_SHA256}, want ${EXPECTED_SHA256}" >&2
    exit 1
  fi
fi

STAGE_DIR="${TMP_DIR}/stage"
mkdir -p "${STAGE_DIR}"
case "${LOCAL_ARCHIVE,,}" in
  *.zip)
    if command -v unzip >/dev/null 2>&1; then
      unzip -q "${LOCAL_ARCHIVE}" -d "${STAGE_DIR}"
    elif command -v python3 >/dev/null 2>&1; then
      python3 -m zipfile -e "${LOCAL_ARCHIVE}" "${STAGE_DIR}"
    else
      echo "ERROR: Neither unzip nor python3 is available to extract ${LOCAL_ARCHIVE}" >&2
      exit 1
    fi
    ;;
  *.tar.zst)
    tar --zstd -xf "${LOCAL_ARCHIVE}" -C "${STAGE_DIR}"
    ;;
  *.tar.gz|*.tgz)
    tar -xzf "${LOCAL_ARCHIVE}" -C "${STAGE_DIR}"
    ;;
  *)
    echo "ERROR: Unsupported archive format: ${LOCAL_ARCHIVE}" >&2
    exit 1
    ;;
esac

resolve_launcher() {
  local dir="$1"
  if [[ -f "${dir}/${BIN_NAME}" ]]; then
    echo "${BIN_NAME}"
    return 0
  fi
  if [[ -f "${dir}/lzc-browser" ]]; then
    echo "lzc-browser"
    return 0
  fi
  return 1
}

LAUNCHER_NAME=""
if ! LAUNCHER_NAME="$(resolve_launcher "${STAGE_DIR}")"; then
  SINGLE_SUB="$(find "${STAGE_DIR}" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
  if [[ -n "${SINGLE_SUB}" ]] && LAUNCHER_NAME="$(resolve_launcher "${SINGLE_SUB}")"; then
    STAGE_DIR="${SINGLE_SUB}"
  fi
fi

if [[ -z "${LAUNCHER_NAME}" || ! -f "${STAGE_DIR}/${LAUNCHER_NAME}" ]]; then
  echo "ERROR: extracted archive does not contain ${BIN_NAME} or lzc-browser" >&2
  exit 1
fi
chmod +x "${STAGE_DIR}/${LAUNCHER_NAME}"
if [[ -f "${STAGE_DIR}/lzc-updater" ]]; then
  chmod +x "${STAGE_DIR}/lzc-updater"
fi
if [[ ! -x "${STAGE_DIR}/${LAUNCHER_NAME}" ]]; then
  echo "ERROR: extracted archive does not contain executable ${LAUNCHER_NAME}" >&2
  exit 1
fi

mkdir -p "$(dirname "${INSTALL_DIR}")"
BACKUP_DIR="${INSTALL_DIR}.bak.$$"
rm -rf "${BACKUP_DIR}"
if [[ -d "${INSTALL_DIR}" ]]; then
  mv "${INSTALL_DIR}" "${BACKUP_DIR}"
fi
if ! mv "${STAGE_DIR}" "${INSTALL_DIR}"; then
  [[ -d "${BACKUP_DIR}" ]] && mv "${BACKUP_DIR}" "${INSTALL_DIR}"
  exit 1
fi
rm -rf "${BACKUP_DIR}"

mkdir -p "${HOME}/.local/bin" "${HOME}/.local/share/applications"
ln -sf "${INSTALL_DIR}/${LAUNCHER_NAME}" "${HOME}/.local/bin/${BIN_NAME}"

INSTALLED_ICON=0
for size in 16 24 32 48 64 128 256; do
  logo_file="${INSTALL_DIR}/product_logo_${size}${LOGO_SUFFIX}.png"
  if [[ ! -f "${logo_file}" ]]; then
    logo_file="${INSTALL_DIR}/product_logo_${size}.png"
  fi
  if [[ -f "${logo_file}" ]]; then
    icon_dir="${HOME}/.local/share/icons/hicolor/${size}x${size}/apps"
    mkdir -p "${icon_dir}"
    cp -f "${logo_file}" "${icon_dir}/${ICON_NAME}.png"
    INSTALLED_ICON=1
  fi
done

DESKTOP_ICON="${ICON_NAME}"
if [[ "${INSTALLED_ICON}" -eq 0 ]]; then
  if [[ -f "${INSTALL_DIR}/product_logo_48${LOGO_SUFFIX}.png" ]]; then
    DESKTOP_ICON="${INSTALL_DIR}/product_logo_48${LOGO_SUFFIX}.png"
  else
    DESKTOP_ICON="${INSTALL_DIR}/product_logo_48.png"
  fi
fi

cat > "${HOME}/.local/share/applications/${DESKTOP_NAME}" <<EOF
[Desktop Entry]
Version=1.0
Name=${APP_DISPLAY_NAME}
GenericName=Web Browser
Exec=${INSTALL_DIR}/${LAUNCHER_NAME} %U
Icon=${DESKTOP_ICON}
Terminal=false
Type=Application
Categories=Network;WebBrowser;
StartupWMClass=${BIN_NAME}
EOF

if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database "${HOME}/.local/share/applications" >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -f -t "${HOME}/.local/share/icons/hicolor" >/dev/null 2>&1 || true
fi

echo "[install] Installed ${APP_DISPLAY_NAME} (${CHANNEL}) to ${INSTALL_DIR}"
echo "[install] Binary: ${HOME}/.local/bin/${BIN_NAME}"
echo "[install] Desktop entry: ${HOME}/.local/share/applications/${DESKTOP_NAME}"
