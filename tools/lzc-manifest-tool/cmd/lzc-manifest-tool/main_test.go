package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"lzc-bridge/internal/updater"
)

func readManifestFile(t *testing.T, path string) updater.Manifest {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read manifest %q: %v", path, err)
	}
	var m updater.Manifest
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatalf("unmarshal manifest %q: %v", path, err)
	}
	return m
}

func TestKeygenSignAndVerify(t *testing.T) {
	tmp := t.TempDir()
	keyDir := filepath.Join(tmp, "keys")
	if err := runKeygen([]string{"--out-dir", keyDir}); err != nil {
		t.Fatalf("runKeygen: %v", err)
	}

	pkgPath := filepath.Join(tmp, "lzc-browser-1.0.1-linux-x64.zip")
	if err := os.WriteFile(pkgPath, []byte("test-package-content"), 0o644); err != nil {
		t.Fatalf("write pkg: %v", err)
	}

	manifestPath := filepath.Join(tmp, "linux-x64.json")
	if err := runSign([]string{
		"--file", pkgPath,
		"--version", "1.0.1",
		"--version-code", "1000001",
		"--git-commit", "2422fbe",
		"--channel", "release",
		"--platform", "linux-x64",
		"--url", "https://dl.lazycat.cloud/lzc-browser/releases/release/1.0.1/linux-x64/lzc-browser-1.0.1-linux-x64.zip",
		"--privkey", filepath.Join(keyDir, "update-ed25519.key"),
		"--out", manifestPath,
	}); err != nil {
		t.Fatalf("runSign: %v", err)
	}

	if err := runVerify([]string{
		"--manifest", manifestPath,
		"--pubkey", filepath.Join(keyDir, "update-ed25519.pub"),
	}); err != nil {
		t.Fatalf("runVerify: %v", err)
	}

	// Verify also works with raw base64 public key string (even if it contains '/').
	pubBytes, err := os.ReadFile(filepath.Join(keyDir, "update-ed25519.pub"))
	if err != nil {
		t.Fatalf("read pubkey: %v", err)
	}
	if err := runVerify([]string{
		"--manifest", manifestPath,
		"--pubkey", strings.TrimSpace(string(pubBytes)),
	}); err != nil {
		t.Fatalf("runVerify raw base64 pubkey: %v", err)
	}

	if err := runSign([]string{
		"--file", pkgPath,
		"--version", "1.0.1",
		"--version-code", "1000001",
		"--channel", "nightly",
		"--platform", "ios-arm64",
		"--url", "https://dl.lazycat.cloud/lzc-browser/releases/nightly/1.0.1/ios-arm64/app.ipa",
		"--privkey", filepath.Join(keyDir, "update-ed25519.key"),
		"--out", filepath.Join(tmp, "ios.json"),
	}); err == nil {
		t.Fatal("expected runSign to reject ios-arm64 on nightly")
	}
}

func TestResignAtomicInPlaceRotationAndValidation(t *testing.T) {
	tmp := t.TempDir()
	keyDir1 := filepath.Join(tmp, "keys1")
	keyDir2 := filepath.Join(tmp, "keys2")
	if err := runKeygen([]string{"--out-dir", keyDir1}); err != nil {
		t.Fatalf("runKeygen 1: %v", err)
	}
	if err := runKeygen([]string{"--out-dir", keyDir2}); err != nil {
		t.Fatalf("runKeygen 2: %v", err)
	}

	priv1Path := filepath.Join(keyDir1, "update-ed25519.key")
	pub1Raw, _ := os.ReadFile(filepath.Join(keyDir1, "update-ed25519.pub"))
	pub1B64 := strings.TrimSpace(string(pub1Raw))

	priv2Raw, _ := os.ReadFile(filepath.Join(keyDir2, "update-ed25519.key"))
	priv2B64 := strings.TrimSpace(string(priv2Raw))
	pub2Raw, _ := os.ReadFile(filepath.Join(keyDir2, "update-ed25519.pub"))
	pub2B64 := strings.TrimSpace(string(pub2Raw))

	pkgPath := filepath.Join(tmp, "lzc-browser-1.0.2-linux-x64.zip")
	if err := os.WriteFile(pkgPath, []byte("resign-package-payload"), 0o644); err != nil {
		t.Fatalf("write pkg: %v", err)
	}

	manifestPath := filepath.Join(tmp, "linux-x64.json")
	if err := runSign([]string{
		"--file", pkgPath,
		"--version", "1.0.2",
		"--version-code", "1000002",
		"--git-commit", "abcdef1",
		"--channel", "beta",
		"--platform", "linux-x64",
		"--rollout", "10",
		"--min-required", "1.0.0",
		"--url", "https://dl.lazycat.cloud/lzc-browser/releases/beta/1.0.2/linux-x64/lzc-browser-1.0.2-linux-x64.zip",
		"--blockmap-url", "https://dl.lazycat.cloud/lzc-browser/releases/beta/1.0.2/linux-x64/pkg.blockmap",
		"--notes-zh", "初始中文说明",
		"--notes-en", "Initial English notes",
		"--notes-url", "https://lazycat.cloud/changelog",
		"--privkey", priv1Path,
		"--out", manifestPath,
	}); err != nil {
		t.Fatalf("runSign: %v", err)
	}
	orig := readManifestFile(t, manifestPath)

	// 1. In-place resign (--out == --in) updating rollout, min-required-version, url, notes, and rotating to key2 (raw base64).
	newURL := "http://dl.corp.linakesi.cn/lzc-browser/releases/beta/1.0.2/linux-x64/lzc-browser-1.0.2-linux-x64.zip"
	if err := runResign([]string{
		"--in", manifestPath,
		"--privkey", priv2B64,
		"--out", manifestPath,
		"--rollout", "50",
		"--min-required-version", "1.0.1",
		"--url", newURL,
		"--notes", "紧急安全更新",
	}); err != nil {
		t.Fatalf("runResign in-place: %v", err)
	}

	resigned := readManifestFile(t, manifestPath)
	if resigned.RolloutPercent != 50 {
		t.Fatalf("RolloutPercent = %d, want 50", resigned.RolloutPercent)
	}
	if resigned.MinRequiredVersion != "1.0.1" {
		t.Fatalf("MinRequiredVersion = %q, want 1.0.1", resigned.MinRequiredVersion)
	}
	if resigned.Package.URL != newURL {
		t.Fatalf("Package.URL = %q, want %q", resigned.Package.URL, newURL)
	}
	if resigned.ReleaseNotesZh != "紧急安全更新" || resigned.ReleaseNotesEn != "紧急安全更新" {
		t.Fatalf("unexpected release notes after --notes: zh=%q en=%q", resigned.ReleaseNotesZh, resigned.ReleaseNotesEn)
	}
	// All untouched fields must remain intact.
	if resigned.SchemaVersion != orig.SchemaVersion ||
		resigned.Channel != orig.Channel ||
		resigned.Platform != orig.Platform ||
		resigned.Version != orig.Version ||
		resigned.VersionCode != orig.VersionCode ||
		resigned.GitCommit != orig.GitCommit ||
		resigned.PublishedAt != orig.PublishedAt ||
		resigned.ReleaseNotesURL != orig.ReleaseNotesURL ||
		resigned.Package.Filename != orig.Package.Filename ||
		resigned.Package.Size != orig.Package.Size ||
		resigned.Package.SHA512 != orig.Package.SHA512 ||
		resigned.Package.SHA256 != orig.Package.SHA256 ||
		resigned.Package.BlockmapURL != orig.Package.BlockmapURL {
		t.Fatalf("resign altered preserved fields:\norig=%+v\ngot=%+v", orig, resigned)
	}
	if resigned.Signature == orig.Signature {
		t.Fatal("expected resign to produce a new signature")
	}

	// Old key alone must fail; comma-separated rotation list (pub1,pub2) and pub2 alone must pass.
	if err := runVerify([]string{"--manifest", manifestPath, "--pubkey", pub1B64}); err == nil {
		t.Fatal("expected verify with old key alone to fail after resign with new key")
	}
	if err := runVerify([]string{"--manifest", manifestPath, "--pubkey", pub1B64 + "," + pub2B64}); err != nil {
		t.Fatalf("expected verify with comma-separated keys to succeed: %v", err)
	}
	if err := runVerify([]string{"--manifest", manifestPath, "--pubkey", pub2B64}); err != nil {
		t.Fatalf("expected verify with new key to succeed: %v", err)
	}

	// 2. Resign with --clear-min-required-version and omitted --rollout preserves rollout=50 and clears minRequiredVersion.
	out2 := filepath.Join(tmp, "linux-x64-cleared.json")
	if err := runResign([]string{
		"--in", manifestPath,
		"--privkey", priv2B64,
		"--out", out2,
		"--clear-min-required-version",
	}); err != nil {
		t.Fatalf("runResign clear-min-required-version: %v", err)
	}
	cleared := readManifestFile(t, out2)
	if cleared.RolloutPercent != 50 {
		t.Fatalf("expected omitted --rollout to stay 50, got %d", cleared.RolloutPercent)
	}
	if cleared.MinRequiredVersion != "" {
		t.Fatalf("expected cleared MinRequiredVersion, got %q", cleared.MinRequiredVersion)
	}
	if err := runVerify([]string{"--manifest", out2, "--pubkey", pub2B64}); err != nil {
		t.Fatalf("verify cleared manifest: %v", err)
	}

	// 3. Reject conflicting flags & invalid rollout.
	if err := runResign([]string{
		"--in", manifestPath,
		"--privkey", priv2B64,
		"--out", out2,
		"--min-required-version", "1.0.1",
		"--clear-min-required-version",
	}); err == nil {
		t.Fatal("expected error when both --min-required-version and --clear-min-required-version are set")
	}
	if err := runResign([]string{
		"--in", manifestPath,
		"--privkey", priv2B64,
		"--out", out2,
		"--rollout", "101",
	}); err == nil {
		t.Fatal("expected error for --rollout 101")
	}
}
