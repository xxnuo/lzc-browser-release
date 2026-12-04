# LazyCat Browser Release Repository

Self-contained release tooling, public Ed25519 verification key, Jenkins bootstrap Pipeline, and Forgejo Release host for LazyCat Browser.

> **Key Management**: This repository contains **ZERO private keys**.
> - Private signing material (`lzc-update-ed25519.key`, `lzc-browser-release.jks`, `android-keystore.env`) lives in the private repository `http://kompiler.lan:3000/xxnuo/lzc-browser-keys.git`.
> - Jenkins injects the Ed25519 signing key via Secret Text credential `LZC_BROWSER_UPDATE_SIGNING_KEY` (mapped to env var `LZC_UPDATE_SIGNING_KEY`, plus `TESTFLIGHT_API_TOKEN` when `TARGET=cos`).

## Layout

- `keys/`: Public Ed25519 verification key (`lzc-update-ed25519.pub`) and public fingerprints (see `keys/README.md`).
- `scripts/`:
  - `ci-release.sh`: Unified CI release entrypoint (requires `LZC_UPDATE_SIGNING_KEY`, downloads Forgejo release assets, verifies `SHA256SUMS`, builds `lzc-manifest-tool` offline, runs publish/stage/promote, performs post-publish verification).
  - `publish-lzc-update.sh`: Signs manifests and uploads artifacts to `corp` (local direct write when `REMOTE_DIR` is locally writable, else `scp`/`ssh`) or `cos` (Tencent COS + CDN refresh).
  - `promote-lzc-update.sh`: Re-signs and atomically swaps `latest/<channel>/<platform>.json` for staged rollout, mandatory update, or rollback.
  - `upload-forgejo-release.sh`: Uploads local build artifacts from `dist/release` to a Forgejo Release on this repository.
  - `install-linux.sh`: Linux installer script published alongside Linux releases.
- `tools/lzc-manifest-tool/`: Standalone zero-dependency Go module (stdlib only) for offline `GOPROXY=off` builds on CI runners.
- `Jenkinsfile`: Concise bootstrap Pipeline script pasted once into `https://ci.linakesi.com/`.

## Embedded Update Public Key (Ed25519)

```text
mzPdViXutAucumy6AoH2fZQgfG8BEfgBkrjr9VSjcXw=
```

## Quick Verification

```bash
bash -n scripts/*.sh
(cd tools/lzc-manifest-tool && GOPROXY=off GOTOOLCHAIN=local go test ./...)
```
