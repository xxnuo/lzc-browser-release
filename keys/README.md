# LazyCat Browser Public Verification Keys

This directory contains **ONLY public verification material** safe for the release repository.

> **Private Keys Location**: All private signing keys (`lzc-update-ed25519.key`, `lzc-browser-release.jks`, `android-keystore.env`) are stored exclusively in the **private** repository:
>
> ```bash
> git clone http://kompiler.lan:3000/xxnuo/lzc-browser-keys.git keys
> ```
>
> In Jenkins (`https://ci.linakesi.com/`), the Ed25519 update signing key is injected at runtime via Secret Text credential `LZC_BROWSER_UPDATE_SIGNING_KEY` (mapped to env var `LZC_UPDATE_SIGNING_KEY`).

## Ed25519 Update Verification Public Key

File: `keys/lzc-update-ed25519.pub`

```text
mzPdViXutAucumy6AoH2fZQgfG8BEfgBkrjr9VSjcXw=
```

## Android Release Signing Certificate (Public Fingerprint)

- **Alias**: `lzc-browser`
- **SHA256 Fingerprint**:

```text
F8:83:39:27:D4:FE:1B:EA:3D:6B:FF:33:DA:F4:E1:C5:98:20:A1:E3:6E:83:A3:83:87:E0:16:78:8E:51:1C:07
```
