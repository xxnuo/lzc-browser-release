package updater

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func testKeyPair(t *testing.T) (ed25519.PublicKey, ed25519.PrivateKey, string) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("GenerateKey: %v", err)
	}
	return pub, priv, base64.StdEncoding.EncodeToString(pub)
}

func makeSignedManifest(t *testing.T, priv ed25519.PrivateKey, channel, platform, version string, code int64, rollout int, payload []byte, pkgURL string) Manifest {
	t.Helper()
	s512 := sha512.Sum512(payload)
	s256 := sha256.Sum256(payload)
	m := Manifest{
		SchemaVersion:  1,
		Channel:        channel,
		Platform:       platform,
		Version:        version,
		VersionCode:    code,
		PublishedAt:    "2026-11-27T00:00:00Z",
		RolloutPercent: rollout,
		Package: ManifestPackage{
			Filename: "lzc-browser-" + version + "-" + platform + ".zip",
			URL:      pkgURL,
			Size:     int64(len(payload)),
			SHA512:   hex.EncodeToString(s512[:]),
			SHA256:   hex.EncodeToString(s256[:]),
		},
	}
	if err := SignManifest(&m, priv); err != nil {
		t.Fatalf("SignManifest: %v", err)
	}
	return m
}

func TestManifestSignVerifyAndTamper(t *testing.T) {
	pub, priv, _ := testKeyPair(t)
	payload := []byte("hello-lzc-browser-binary")
	m := makeSignedManifest(t, priv, ChannelRelease, "linux-x64", "1.0.1", 1000001, 100, payload, "https://dl.lazycat.cloud/pkg.zip")

	if err := VerifyManifestSignature(m, pub); err != nil {
		t.Fatalf("expected valid signature, got %v", err)
	}

	tampered := m
	tampered.Version = "1.0.2"
	if err := VerifyManifestSignature(tampered, pub); err == nil {
		t.Fatal("expected error when version is tampered")
	}

	tamperedPkg := m
	tamperedPkg.Package.SHA256 = strings.Repeat("0", 64)
	if err := VerifyManifestSignature(tamperedPkg, pub); err == nil {
		t.Fatal("expected error when sha256 is tampered")
	}

	if err := VerifyManifestSignature(m, nil); err == nil {
		t.Fatal("expected error when public key is missing")
	}
}

func TestCompareVersions(t *testing.T) {
	if got := CompareVersions("1.0.0", 1000000, Manifest{Platform: "linux-x64", Version: "1.0.1", VersionCode: 1000001}); got != -1 {
		t.Fatalf("linux upgrade compare = %d, want -1", got)
	}
	if got := CompareVersions("1.0.1", 1000001, Manifest{Platform: "linux-x64", Version: "1.0.0", VersionCode: 1000000}); got != 1 {
		t.Fatalf("linux downgrade compare = %d, want 1", got)
	}
	if got := CompareVersions("1.0.0", 10000024, Manifest{Platform: "android-arm64", Version: "1.0.1", VersionCode: 10000124}); got != -1 {
		t.Fatalf("android versionCode compare = %d, want -1", got)
	}
	if got := CompareVersions("1.0.0", 10000024, Manifest{Platform: "android-arm64", Version: "1.0.0", VersionCode: 10000124}); got != -1 {
		t.Fatalf("android same-version higher versionCode compare = %d, want -1", got)
	}
}

func TestManagerCheckDownloadResumeAndIgnore(t *testing.T) {
	_, priv, pubB64 := testKeyPair(t)
	payload := bytes.Repeat([]byte("ABCD1234"), 16*1024) // 128 KiB

	var manifest Manifest
	var rangeSeen atomic.Bool
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/latest/release/linux-x64.json":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(manifest)
		case "/pkg.zip":
			if rng := r.Header.Get("Range"); strings.HasPrefix(rng, "bytes=") {
				rangeSeen.Store(true)
				startStr := strings.TrimSuffix(strings.TrimPrefix(rng, "bytes="), "-")
				start, _ := strconv.Atoi(startStr)
				w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, len(payload)-1, len(payload)))
				w.WriteHeader(http.StatusPartialContent)
				_, _ = w.Write(payload[start:])
				return
			}
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(payload)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	manifest = makeSignedManifest(t, priv, ChannelRelease, "linux-x64", "1.0.1", 1000001, 100, payload, srv.URL+"/pkg.zip")

	tmpDir := t.TempDir()
	mgr, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg"),
		CacheDir:           filepath.Join(tmpDir, "cache"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		BaseURLOverride:    srv.URL,
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
		CanAutoApply:       true,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	defer mgr.Close()

	st, err := mgr.Check(context.Background(), true)
	if err != nil {
		t.Fatalf("Check: %v", err)
	}
	if st.Status != StatusAvailable || st.Latest == nil || st.Latest.Version != "1.0.1" {
		t.Fatalf("unexpected state after Check: %+v", st)
	}

	// Pre-populate a partial file to verify Range resume.
	partPath := mgr.expectedPackagePath(manifest) + ".part"
	if err := os.MkdirAll(filepath.Dir(partPath), 0o700); err != nil {
		t.Fatalf("mkdir part: %v", err)
	}
	if err := os.WriteFile(partPath, payload[:4096], 0o600); err != nil {
		t.Fatalf("write part: %v", err)
	}

	st, err = mgr.Download(context.Background())
	if err != nil {
		t.Fatalf("Download: %v", err)
	}
	if !rangeSeen.Load() {
		t.Fatal("expected Range header for resumed download")
	}
	if st.Status != StatusReady || st.Progress != 100 || st.DownloadedPath == "" {
		t.Fatalf("unexpected state after Download: %+v", st)
	}

	// Ignore version should suppress non-manual checks when not yet downloaded.
	_ = os.Remove(st.DownloadedPath)
	if _, err := mgr.IgnoreVersion("1.0.1"); err != nil {
		t.Fatalf("IgnoreVersion: %v", err)
	}
	st, err = mgr.Check(context.Background(), false)
	if err != nil {
		t.Fatalf("Check non-manual: %v", err)
	}
	if st.Status != StatusUpToDate {
		t.Fatalf("expected ignored version to report up_to_date on auto check, got %s", st.Status)
	}
}

func TestManagerRejectsCorruptedDownloadAndRolloutCohort(t *testing.T) {
	_, priv, pubB64 := testKeyPair(t)
	payload := []byte("real-payload-bytes")
	var manifest Manifest

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/latest/release/linux-x64.json":
			_ = json.NewEncoder(w).Encode(manifest)
		case "/pkg.zip":
			_, _ = w.Write([]byte("corrupted-payload-"))
		}
	}))
	defer srv.Close()

	manifest = makeSignedManifest(t, priv, ChannelRelease, "linux-x64", "1.0.1", 1000001, 0, payload, srv.URL+"/pkg.zip")

	tmpDir := t.TempDir()
	mgr, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg"),
		CacheDir:           filepath.Join(tmpDir, "cache"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		BaseURLOverride:    srv.URL,
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	defer mgr.Close()

	// rolloutPercent = 0 should skip auto check, but allow manual check.
	st, err := mgr.Check(context.Background(), false)
	if err != nil {
		t.Fatalf("Check auto: %v", err)
	}
	if st.Status != StatusUpToDate {
		t.Fatalf("expected up_to_date for rollout=0 auto check, got %s", st.Status)
	}

	st, err = mgr.Check(context.Background(), true)
	if err != nil {
		t.Fatalf("Check manual: %v", err)
	}
	if st.Status != StatusAvailable {
		t.Fatalf("expected available on manual check, got %s", st.Status)
	}

	if _, err := mgr.Download(context.Background()); err == nil {
		t.Fatal("expected Download to fail on hash mismatch")
	}
}

func TestUpdaterHTTPServerAuthAndRoutes(t *testing.T) {
	tmpDir := t.TempDir()
	_, _, pubB64 := testKeyPair(t)
	mgr, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg"),
		CacheDir:           filepath.Join(tmpDir, "cache"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	defer mgr.Close()

	srv, err := StartServer(ServerOptions{Manager: mgr})
	if err != nil {
		t.Fatalf("StartServer: %v", err)
	}
	defer srv.Close()

	resp, err := http.Get(srv.BaseURL() + "/status")
	if err != nil {
		t.Fatalf("unauth GET: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 without token, got %d", resp.StatusCode)
	}

	req, _ := http.NewRequest(http.MethodPost, srv.BaseURL()+"/set-channel", strings.NewReader(`{"channel":"nightly"}`))
	req.Header.Set(UpdaterTokenHeader, srv.AuthToken())
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("set-channel: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", resp.StatusCode)
	}
	var st State
	if err := json.NewDecoder(resp.Body).Decode(&st); err != nil {
		t.Fatalf("decode response: %v", err)
	}
	if st.Channel != ChannelNightly {
		t.Fatalf("channel = %q, want nightly", st.Channel)
	}
}

func TestResolveBaseURLsQueryDlAndFallback(t *testing.T) {
	_, _, pubB64 := testKeyPair(t)
	tmpDir := t.TempDir()

	mgr, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg1"),
		CacheDir:           filepath.Join(tmpDir, "cache1"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
		QueryDlDomain: func(ctx context.Context) (string, error) {
			return "dl.custom.heiyu.space", nil
		},
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	defer mgr.Close()

	releaseURLs := mgr.ResolveBaseURLs(context.Background(), ChannelRelease)
	if len(releaseURLs) != 3 || releaseURLs[0] != "https://dl.custom.heiyu.space/lzc-browser" {
		t.Fatalf("unexpected release base URLs with QueryDlDomain: %v", releaseURLs)
	}
	betaURLs := mgr.ResolveBaseURLs(context.Background(), ChannelBeta)
	if len(betaURLs) != 3 || betaURLs[0] != "https://dl.custom.heiyu.space/lzc-browser" {
		t.Fatalf("unexpected beta base URLs: %v", betaURLs)
	}
	nightlyURLs := mgr.ResolveBaseURLs(context.Background(), ChannelNightly)
	if len(nightlyURLs) != 3 || nightlyURLs[0] != "https://dl.custom.heiyu.space/lzc-browser" {
		t.Fatalf("unexpected nightly base URLs: %v", nightlyURLs)
	}

	mgrFallback, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg2"),
		CacheDir:           filepath.Join(tmpDir, "cache2"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
		QueryDlDomain: func(ctx context.Context) (string, error) {
			return "", fmt.Errorf("rpc timeout")
		},
	})
	if err != nil {
		t.Fatalf("NewManager fallback: %v", err)
	}
	defer mgrFallback.Close()

	fallbackURLs := mgrFallback.ResolveBaseURLs(context.Background(), ChannelRelease)
	if len(fallbackURLs) != len(DefaultBaseURLs) || fallbackURLs[0] != DefaultBaseURLs[0] {
		t.Fatalf("unexpected fallback URLs: %v", fallbackURLs)
	}
	for _, ch := range []string{ChannelBeta, ChannelNightly} {
		chURLs := mgrFallback.ResolveBaseURLs(context.Background(), ch)
		if len(chURLs) != len(DefaultBaseURLs) || chURLs[0] != DefaultBaseURLs[0] || chURLs[1] != DefaultBaseURLs[1] {
			t.Fatalf("unexpected fallback URLs for %s: %v", ch, chURLs)
		}
	}

	mgrLegacyDl, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg3"),
		CacheDir:           filepath.Join(tmpDir, "cache3"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
		QueryDlDomain: func(ctx context.Context) (string, error) {
			return "dl.lazycatmicroserver.com", nil
		},
	})
	if err != nil {
		t.Fatalf("NewManager legacy dl: %v", err)
	}
	defer mgrLegacyDl.Close()

	legacyURLs := mgrLegacyDl.ResolveBaseURLs(context.Background(), ChannelRelease)
	if len(legacyURLs) != 2 || legacyURLs[0] != "https://dl.lazycat.cloud/lzc-browser" || legacyURLs[1] != "https://dl.lazycatmicroserver.com/lzc-browser" {
		t.Fatalf("expected dl.lazycat.cloud primary when QueryDlDomain returns legacy default, got %v", legacyURLs)
	}
}

func TestManagerCancelMidDownloadAndResume(t *testing.T) {
	_, priv, pubB64 := testKeyPair(t)
	payload := bytes.Repeat([]byte("Z9X8C7V6"), 16*1024) // 128 KiB
	var manifest Manifest

	var reqCount atomic.Int32
	var resumedWithRange atomic.Bool

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/latest/release/linux-x64.json":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(manifest)
		case "/pkg.zip":
			n := reqCount.Add(1)
			if n == 1 {
				w.Header().Set("Content-Length", strconv.Itoa(len(payload)))
				w.WriteHeader(http.StatusOK)
				_, _ = w.Write(payload[:8192])
				if f, ok := w.(http.Flusher); ok {
					f.Flush()
				}
				<-r.Context().Done()
				return
			}
			if rng := r.Header.Get("Range"); strings.HasPrefix(rng, "bytes=") {
				resumedWithRange.Store(true)
				startStr := strings.TrimSuffix(strings.TrimPrefix(rng, "bytes="), "-")
				start, _ := strconv.Atoi(startStr)
				w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, len(payload)-1, len(payload)))
				w.WriteHeader(http.StatusPartialContent)
				_, _ = w.Write(payload[start:])
				return
			}
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(payload)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	manifest = makeSignedManifest(t, priv, ChannelRelease, "linux-x64", "1.0.1", 1000001, 100, payload, srv.URL+"/pkg.zip")

	tmpDir := t.TempDir()
	mgr, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg"),
		CacheDir:           filepath.Join(tmpDir, "cache"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		BaseURLOverride:    srv.URL,
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
		CanAutoApply:       true,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	defer mgr.Close()

	if _, err := mgr.Check(context.Background(), true); err != nil {
		t.Fatalf("Check: %v", err)
	}

	dlErrCh := make(chan error, 1)
	go func() {
		_, dlErr := mgr.Download(context.Background())
		dlErrCh <- dlErr
	}()

	partPath := mgr.expectedPackagePath(manifest) + ".part"
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if info, statErr := os.Stat(partPath); statErr == nil && info.Size() > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if info, statErr := os.Stat(partPath); statErr != nil || info.Size() == 0 {
		t.Fatalf("timed out waiting for non-empty .part file: err=%v", statErr)
	}

	// Concurrent Download while already downloading should be a no-op returning StatusDownloading.
	dupState, dupErr := mgr.Download(context.Background())
	if dupErr != nil || dupState.Status != StatusDownloading {
		t.Fatalf("expected concurrent Download to return StatusDownloading, got state=%+v err=%v", dupState, dupErr)
	}

	canceled := mgr.Cancel()
	if canceled.Status != StatusAvailable {
		t.Fatalf("expected StatusAvailable after Cancel, got %s", canceled.Status)
	}
	<-dlErrCh

	st, err := mgr.Download(context.Background())
	if err != nil {
		t.Fatalf("resumed Download failed: %v", err)
	}
	if !resumedWithRange.Load() {
		t.Fatal("expected second Download after Cancel to resume with HTTP Range")
	}
	if st.Status != StatusReady || st.Progress != 100 {
		t.Fatalf("expected ready state after resumed download, got %+v", st)
	}
}

func TestManagerRejectsMissingOrInvalidPublicKey(t *testing.T) {
	tmpDir := t.TempDir()
	mgrEmpty, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg1"),
		CacheDir:           filepath.Join(tmpDir, "cache1"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		BaseURLOverride:    "http://127.0.0.1:1",
		DisableAutoCheck:   true,
	})
	if err != nil {
		t.Fatalf("NewManager empty key: %v", err)
	}
	defer mgrEmpty.Close()

	if st, err := mgrEmpty.Check(context.Background(), true); err == nil || st.Status != StatusError {
		t.Fatalf("expected Check to fail when public key is unconfigured, got state=%+v err=%v", st, err)
	}

	mgrBad, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg2"),
		CacheDir:           filepath.Join(tmpDir, "cache2"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		BaseURLOverride:    "http://127.0.0.1:1",
		PublicKeyOverride:  "not-valid-base64!!!",
		DisableAutoCheck:   true,
	})
	if err != nil {
		t.Fatalf("NewManager bad key: %v", err)
	}
	defer mgrBad.Close()

	if st, err := mgrBad.Check(context.Background(), true); err == nil || st.Status != StatusError {
		t.Fatalf("expected Check to fail when public key is invalid, got state=%+v err=%v", st, err)
	}
}

func TestPlatformForCanonicalNames(t *testing.T) {
	cases := []struct {
		goos   string
		goarch string
		want   string
	}{
		{"linux", "amd64", "linux-x64"},
		{"linux", "arm64", "linux-arm64"},
		{"linux", "386", "linux-x86"},
		{"android", "arm64", "android-arm64"},
		{"android", "arm", "android-arm"},
		{"android", "amd64", "android-x64"},
		{"android", "386", "android-x86"},
		{"windows", "amd64", "win-x64"},
		{"windows", "386", "win-x86"},
		{"windows", "arm64", "win-arm64"},
		{"darwin", "arm64", "mac-arm64"},
		{"darwin", "amd64", "mac-x64"},
		{"ios", "arm64", "ios-arm64"},
	}
	for _, tc := range cases {
		if got := PlatformFor(tc.goos, tc.goarch); got != tc.want {
			t.Errorf("PlatformFor(%q, %q) = %q, want %q", tc.goos, tc.goarch, got, tc.want)
		}
	}
}

func TestNormalizeChannelAliasesAndPlatformMatrix(t *testing.T) {
	aliasCases := []struct {
		in   string
		want string
	}{
		{"", ChannelRelease},
		{"release", ChannelRelease},
		{"stable", ChannelRelease},
		{"beta", ChannelBeta},
		{"testing", ChannelBeta},
		{"nightly", ChannelNightly},
		{"canary", ChannelNightly},
		{"dev", ChannelNightly},
		{"development", ChannelNightly},
		{"unknown", ChannelRelease},
	}
	for _, tc := range aliasCases {
		if got := NormalizeChannel(tc.in); got != tc.want {
			t.Errorf("NormalizeChannel(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}

	for _, ch := range []string{ChannelRelease, ChannelBeta, ChannelNightly} {
		upd := SupportedUpdatePlatforms(ch)
		if len(upd) != 12 {
			t.Fatalf("SupportedUpdatePlatforms(%q) len = %d, want 12", ch, len(upd))
		}
		for _, p := range upd {
			if !IsSupportedPlatformForChannel(p, ch) {
				t.Errorf("IsSupportedPlatformForChannel(%q, %q) = false, want true", p, ch)
			}
		}
	}

	if len(SupportedReleasePlatforms(ChannelRelease)) != 13 {
		t.Fatalf("SupportedReleasePlatforms(release) len = %d, want 13", len(SupportedReleasePlatforms(ChannelRelease)))
	}
	if len(SupportedReleasePlatforms(ChannelBeta)) != 13 {
		t.Fatalf("SupportedReleasePlatforms(beta) len = %d, want 13", len(SupportedReleasePlatforms(ChannelBeta)))
	}
	if len(SupportedReleasePlatforms(ChannelNightly)) != 12 {
		t.Fatalf("SupportedReleasePlatforms(nightly) len = %d, want 12", len(SupportedReleasePlatforms(ChannelNightly)))
	}

	if !IsSupportedPlatformForChannel("ios-arm64", ChannelRelease) {
		t.Error("expected ios-arm64 to be supported on release")
	}
	if !IsSupportedPlatformForChannel("ios-arm64", ChannelBeta) {
		t.Error("expected ios-arm64 to be supported on beta")
	}
	if IsSupportedPlatformForChannel("ios-arm64", ChannelNightly) {
		t.Error("expected ios-arm64 NOT to be supported on nightly")
	}
	if IsSupportedPlatformForChannel("unknown-arch", ChannelRelease) {
		t.Error("expected unknown-arch NOT to be supported")
	}
}

func TestManagerBuildChannelCacheIsolationAndChannelLock(t *testing.T) {
	tmpDir := t.TempDir()
	_, priv, pubB64 := testKeyPair(t)

	mgr, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg"),
		CacheDir:           filepath.Join(tmpDir, "cache"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 10000024,
		BuildChannel:       "nightly",
		CurrentGitCommit:   "2422fbe",
		Platform:           "android-arm64",
		ChannelLocked:      true,
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	defer mgr.Close()

	st := mgr.State()
	if st.Channel != ChannelNightly {
		t.Fatalf("expected initial channel nightly from BuildChannel, got %q", st.Channel)
	}
	if st.CurrentChannel != "nightly" || st.CurrentGitCommit != "2422fbe" || !st.ChannelLocked {
		t.Fatalf("unexpected build identity fields in state: %+v", st)
	}

	if _, err := mgr.SetChannel(ChannelRelease); err == nil {
		t.Fatal("expected SetChannel to fail when ChannelLocked=true")
	}
	if mgr.State().Channel != ChannelNightly {
		t.Fatalf("channel changed despite lock: %q", mgr.State().Channel)
	}

	m1 := makeSignedManifest(t, priv, ChannelNightly, "android-arm64", "1.0.0", 10000024, 100, []byte("pkg-build-1"), "https://dl.example.com/1.apk")
	m2 := makeSignedManifest(t, priv, ChannelNightly, "android-arm64", "1.0.0", 10000024, 100, []byte("pkg-build-2"), "https://dl.example.com/2.apk")
	m2.GitCommit = "abcdef1"
	if err := SignManifest(&m2, priv); err != nil {
		t.Fatalf("SignManifest with GitCommit: %v", err)
	}

	p1 := mgr.expectedPackagePath(m1)
	p2 := mgr.expectedPackagePath(m2)
	if p1 == p2 {
		t.Fatalf("expected different cache paths for different sha256 builds of same version: %q", p1)
	}
	if !strings.Contains(p1, string(filepath.Separator)+"nightly"+string(filepath.Separator)+"1.0.0"+string(filepath.Separator)) {
		t.Fatalf("expected channel and version in cache path, got %q", p1)
	}
}

func TestDefaultBaseURLsPrimaryAndOverride(t *testing.T) {
	if len(DefaultBaseURLs) < 2 {
		t.Fatalf("expected at least 2 DefaultBaseURLs, got %v", DefaultBaseURLs)
	}
	if DefaultBaseURLs[0] != "https://dl.lazycat.cloud/lzc-browser" {
		t.Fatalf("DefaultBaseURLs[0] = %q, want https://dl.lazycat.cloud/lzc-browser", DefaultBaseURLs[0])
	}
	if DefaultBaseURLs[1] != "https://dl.lazycatmicroserver.com/lzc-browser" {
		t.Fatalf("DefaultBaseURLs[1] = %q, want https://dl.lazycatmicroserver.com/lzc-browser", DefaultBaseURLs[1])
	}

	_, _, pubB64 := testKeyPair(t)
	tmpDir := t.TempDir()
	mgr, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg"),
		CacheDir:           filepath.Join(tmpDir, "cache"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		BaseURLOverride:    "http://dl.corp.linakesi.cn/lzc-browser/",
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
		QueryDlDomain: func(ctx context.Context) (string, error) {
			return "dl.custom.heiyu.space", nil
		},
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	defer mgr.Close()

	got := mgr.ResolveBaseURLs(context.Background(), ChannelRelease)
	if len(got) != 1 || got[0] != "http://dl.corp.linakesi.cn/lzc-browser" {
		t.Fatalf("BaseURLOverride should take highest priority, got %v", got)
	}
}

func TestExpandedCanonicalSigningPayloadTamperDetection(t *testing.T) {
	pub, priv, _ := testKeyPair(t)
	payload := []byte("lzc-browser-binary-payload")
	m := makeSignedManifest(t, priv, ChannelRelease, "linux-x64", "1.0.2", 1000002, 50, payload, "https://dl.lazycat.cloud/lzc-browser/releases/release/1.0.2/linux-x64/pkg.zip")
	m.GitCommit = "abc1234"
	m.MinRequiredVersion = "1.0.1"
	if err := SignManifest(&m, priv); err != nil {
		t.Fatalf("SignManifest: %v", err)
	}
	if err := VerifyManifestSignature(m, pub); err != nil {
		t.Fatalf("expected valid signature, got %v", err)
	}

	// Deterministic canonical payload when optional fields are empty.
	mEmptyOpt := m
	mEmptyOpt.GitCommit = ""
	mEmptyOpt.MinRequiredVersion = ""
	if err := SignManifest(&mEmptyOpt, priv); err != nil {
		t.Fatalf("SignManifest empty optionals: %v", err)
	}
	if err := VerifyManifestSignature(mEmptyOpt, pub); err != nil {
		t.Fatalf("VerifyManifestSignature empty optionals: %v", err)
	}
	lines := strings.Split(strings.TrimSuffix(string(CanonicalSigningPayload(mEmptyOpt)), "\n"), "\n")
	if len(lines) != 15 {
		t.Fatalf("expected 15 canonical lines, got %d: %q", len(lines), lines)
	}

	tamperCases := []struct {
		name   string
		mutate func(*Manifest)
	}{
		{"schemaVersion", func(x *Manifest) { x.SchemaVersion = 2 }},
		{"channel", func(x *Manifest) { x.Channel = ChannelBeta }},
		{"platform", func(x *Manifest) { x.Platform = "linux-arm64" }},
		{"version", func(x *Manifest) { x.Version = "1.0.3" }},
		{"versionCode", func(x *Manifest) { x.VersionCode = 1000003 }},
		{"gitCommit", func(x *Manifest) { x.GitCommit = "deadbee" }},
		{"publishedAt", func(x *Manifest) { x.PublishedAt = "2026-12-01T00:00:00Z" }},
		{"minRequiredVersion", func(x *Manifest) { x.MinRequiredVersion = "1.0.0" }},
		{"clearMinRequiredVersion", func(x *Manifest) { x.MinRequiredVersion = "" }},
		{"rolloutPercent", func(x *Manifest) { x.RolloutPercent = 100 }},
		{"package.url", func(x *Manifest) { x.Package.URL = "https://evil.example.com/pkg.zip" }},
		{"package.filename", func(x *Manifest) { x.Package.Filename = "other.zip" }},
		{"package.size", func(x *Manifest) { x.Package.Size++ }},
		{"package.sha512", func(x *Manifest) { x.Package.SHA512 = strings.Repeat("a", 128) }},
		{"package.sha256", func(x *Manifest) { x.Package.SHA256 = strings.Repeat("b", 64) }},
	}
	for _, tc := range tamperCases {
		t.Run(tc.name, func(t *testing.T) {
			tampered := m
			tc.mutate(&tampered)
			if err := VerifyManifestSignature(tampered, pub); err == nil {
				t.Fatalf("expected signature verification to fail when %s is tampered", tc.name)
			}
		})
	}

	newlineManifest := m
	newlineManifest.MinRequiredVersion = "1.0.1\n100"
	if err := SignManifest(&newlineManifest, priv); err == nil {
		t.Fatal("expected SignManifest to reject newline in signed field")
	}
}

func TestMultiKeyRotationVerification(t *testing.T) {
	pub1, priv1, pub1B64 := testKeyPair(t)
	pub2, priv2, pub2B64 := testKeyPair(t)
	_, priv3, _ := testKeyPair(t)

	keys, err := ParsePublicKeysBase64(pub1B64 + ", " + pub2B64 + " ,")
	if err != nil {
		t.Fatalf("ParsePublicKeysBase64: %v", err)
	}
	if len(keys) != 2 || !bytes.Equal(keys[0], pub1) || !bytes.Equal(keys[1], pub2) {
		t.Fatalf("unexpected parsed keys: len=%d", len(keys))
	}
	if _, err := ParsePublicKeysBase64(pub1B64 + ",not-valid-base64!!!"); err == nil {
		t.Fatal("expected ParsePublicKeysBase64 to reject invalid key in comma-separated list")
	}

	payload := []byte("rotation-test-payload")
	var currentManifest Manifest
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/latest/release/linux-x64.json":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(currentManifest)
		case "/pkg.zip":
			_, _ = w.Write(payload)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	prevDefault := DefaultPublicKeyBase64
	DefaultPublicKeyBase64 = pub1B64 + "," + pub2B64
	t.Cleanup(func() {
		DefaultPublicKeyBase64 = prevDefault
	})

	tmpDir := t.TempDir()
	mgr, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg"),
		CacheDir:           filepath.Join(tmpDir, "cache"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		BaseURLOverride:    srv.URL,
		DisableAutoCheck:   true,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	defer mgr.Close()

	// Signed by key 1 -> succeeds.
	currentManifest = makeSignedManifest(t, priv1, ChannelRelease, "linux-x64", "1.0.1", 1000001, 100, payload, srv.URL+"/pkg.zip")
	if st, err := mgr.Check(context.Background(), true); err != nil || st.Status != StatusAvailable {
		t.Fatalf("expected Check with key1 to succeed, got state=%+v err=%v", st, err)
	}

	// Rotated to key 2 -> succeeds and downloads cleanly.
	currentManifest = makeSignedManifest(t, priv2, ChannelRelease, "linux-x64", "1.0.2", 1000002, 100, payload, srv.URL+"/pkg.zip")
	if st, err := mgr.Check(context.Background(), true); err != nil || st.Status != StatusAvailable {
		t.Fatalf("expected Check with key2 to succeed, got state=%+v err=%v", st, err)
	}
	if st, err := mgr.Download(context.Background()); err != nil || st.Status != StatusReady {
		t.Fatalf("expected Download with key2 to succeed, got state=%+v err=%v", st, err)
	}

	// Signed by untrusted key 3 -> fails.
	currentManifest = makeSignedManifest(t, priv3, ChannelRelease, "linux-x64", "1.0.3", 1000003, 100, payload, srv.URL+"/pkg.zip")
	if st, err := mgr.Check(context.Background(), true); err == nil || st.Status != StatusError {
		t.Fatalf("expected Check with untrusted key3 to fail, got state=%+v err=%v", st, err)
	}
}

func TestManagerMinRequiredVersionMandatoryBypass(t *testing.T) {
	_, priv, pubB64 := testKeyPair(t)
	payload := []byte("mandatory-update-payload")
	var manifest Manifest

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/latest/release/linux-x64.json":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(manifest)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	// RolloutPercent=0 normally suppresses auto check, and we will also ignore 1.0.2.
	manifest = makeSignedManifest(t, priv, ChannelRelease, "linux-x64", "1.0.2", 1000002, 0, payload, srv.URL+"/pkg.zip")
	manifest.MinRequiredVersion = "1.0.1"
	if err := SignManifest(&manifest, priv); err != nil {
		t.Fatalf("SignManifest: %v", err)
	}

	tmpDir := t.TempDir()
	// Client at 1.0.0 (< minRequiredVersion 1.0.1): mandatory must bypass both rollout=0 and ignoredVersion.
	mgrOld, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg-old"),
		CacheDir:           filepath.Join(tmpDir, "cache-old"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		BaseURLOverride:    srv.URL,
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
	})
	if err != nil {
		t.Fatalf("NewManager old: %v", err)
	}
	defer mgrOld.Close()

	if _, err := mgrOld.IgnoreVersion("1.0.2"); err != nil {
		t.Fatalf("IgnoreVersion: %v", err)
	}
	st, err := mgrOld.Check(context.Background(), false)
	if err != nil {
		t.Fatalf("Check auto on old client: %v", err)
	}
	if st.Status != StatusAvailable || !st.Mandatory {
		t.Fatalf("expected mandatory StatusAvailable bypassing rollout=0 and ignoredVersion, got %+v", st)
	}

	// Ignoring while mandatory must not suppress StatusAvailable.
	stAfterIgnore, err := mgrOld.IgnoreVersion("1.0.2")
	if err != nil {
		t.Fatalf("IgnoreVersion while mandatory: %v", err)
	}
	if stAfterIgnore.Status != StatusAvailable || !stAfterIgnore.Mandatory {
		t.Fatalf("expected mandatory update to remain available after IgnoreVersion, got %+v", stAfterIgnore)
	}

	// Client at 1.0.1 (== minRequiredVersion): NOT mandatory, so rollout=0 still gates auto check.
	mgrMid, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg-mid"),
		CacheDir:           filepath.Join(tmpDir, "cache-mid"),
		CurrentVersion:     "1.0.1",
		CurrentVersionCode: 1000001,
		Platform:           "linux-x64",
		BaseURLOverride:    srv.URL,
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
	})
	if err != nil {
		t.Fatalf("NewManager mid: %v", err)
	}
	defer mgrMid.Close()

	stMid, err := mgrMid.Check(context.Background(), false)
	if err != nil {
		t.Fatalf("Check auto on mid client: %v", err)
	}
	if stMid.Status != StatusUpToDate || stMid.Mandatory {
		t.Fatalf("expected non-mandatory up_to_date for 1.0.1 == minRequiredVersion with rollout=0, got %+v", stMid)
	}
	stMidManual, err := mgrMid.Check(context.Background(), true)
	if err != nil {
		t.Fatalf("Check manual on mid client: %v", err)
	}
	if stMidManual.Status != StatusAvailable || stMidManual.Mandatory {
		t.Fatalf("expected non-mandatory available on manual check for 1.0.1, got %+v", stMidManual)
	}
}

func TestManagerDownloadHostAllowlist(t *testing.T) {
	_, priv, pubB64 := testKeyPair(t)
	tmpDir := t.TempDir()

	// 1. Default manager (no override, dynamic hportal dl domain resolved).
	mgr, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg1"),
		CacheDir:           filepath.Join(tmpDir, "cache1"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
		QueryDlDomain: func(ctx context.Context) (string, error) {
			return "dl.custom.heiyu.space", nil
		},
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	defer mgr.Close()
	_ = mgr.ResolveBaseURLs(context.Background(), ChannelRelease)

	allowedURLs := []string{
		"https://dl.lazycat.cloud/lzc-browser/releases/release/1.0.1/linux-x64/pkg.zip",
		"https://dl.lazycatcloud.com/lzc-browser/releases/release/1.0.1/linux-x64/pkg.zip",
		"https://dl.lazycatmicroserver.com/lzc-browser/releases/release/1.0.1/linux-x64/pkg.zip",
		"https://dl.lazycat.cloud:443/lzc-browser/pkg.zip",
		"https://dl.custom.heiyu.space/lzc-browser/releases/release/1.0.1/linux-x64/pkg.zip",
	}
	for _, u := range allowedURLs {
		if err := mgr.validateDownloadURL(u); err != nil {
			t.Errorf("expected URL %q to be allowed, got err=%v", u, err)
		}
	}

	rejectedURLs := []string{
		"http://dl.lazycat.cloud/lzc-browser/pkg.zip",
		"https://evil.example.com/pkg.zip",
		"http://dl.corp.linakesi.cn/lzc-browser/pkg.zip",
		"http://127.0.0.1:8080/pkg.zip",
		"http://localhost:8080/pkg.zip",
		"https://dl.lazycat.cloud:8443/pkg.zip",
		"https://dl.lazycat.cloud@evil.example.com/pkg.zip",
		"file:///etc/passwd",
		"ftp://dl.lazycat.cloud/pkg.zip",
	}
	for _, u := range rejectedURLs {
		if err := mgr.validateDownloadURL(u); err == nil {
			t.Errorf("expected URL %q to be rejected", u)
		}
	}

	// 2. Explicit BaseURLOverride allows http://dl.corp.linakesi.cn while still blocking unrelated hosts.
	mgrCorp, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg-corp"),
		CacheDir:           filepath.Join(tmpDir, "cache-corp"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		BaseURLOverride:    "http://dl.corp.linakesi.cn/lzc-browser",
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
	})
	if err != nil {
		t.Fatalf("NewManager corp: %v", err)
	}
	defer mgrCorp.Close()

	if err := mgrCorp.validateDownloadURL("http://dl.corp.linakesi.cn/lzc-browser/releases/nightly/1.0.1/linux-x64/pkg.zip"); err != nil {
		t.Fatalf("expected corp override URL to be allowed, got %v", err)
	}
	if err := mgrCorp.validateDownloadURL("http://evil.corp.linakesi.cn/pkg.zip"); err == nil {
		t.Fatal("expected unrelated corp subdomain to be rejected")
	}

	// 3. End-to-end Check + Download rejects signed manifest pointing to untrusted host.
	payload := []byte("evil-redirect-payload")
	var evilRequested atomic.Bool
	evilSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		evilRequested.Store(true)
		_, _ = w.Write(payload)
	}))
	defer evilSrv.Close()

	var manifest Manifest
	manifestSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/latest/release/linux-x64.json" {
			_ = json.NewEncoder(w).Encode(manifest)
			return
		}
		http.NotFound(w, r)
	}))
	defer manifestSrv.Close()

	manifest = makeSignedManifest(t, priv, ChannelRelease, "linux-x64", "1.0.1", 1000001, 100, payload, evilSrv.URL+"/pkg.zip")
	mgrE2E, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg-e2e"),
		CacheDir:           filepath.Join(tmpDir, "cache-e2e"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		BaseURLOverride:    manifestSrv.URL,
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
	})
	if err != nil {
		t.Fatalf("NewManager e2e: %v", err)
	}
	defer mgrE2E.Close()

	if st, err := mgrE2E.Check(context.Background(), true); err != nil || st.Status != StatusAvailable {
		t.Fatalf("Check failed: state=%+v err=%v", st, err)
	}
	if st, err := mgrE2E.Download(context.Background()); err == nil || st.Status != StatusError {
		t.Fatalf("expected Download to reject untrusted package host, got state=%+v err=%v", st, err)
	}
	if evilRequested.Load() {
		t.Fatal("manager must not issue HTTP request to untrusted package host")
	}
}

func TestManagerDownloadRedirectAllowlistAndDowngradeRejection(t *testing.T) {
	_, priv, pubB64 := testKeyPair(t)
	payload := []byte("redirect-test-payload-bytes")
	tmpDir := t.TempDir()

	// 1. Redirect to untrusted host must be rejected without contacting the evil server.
	var evilHit atomic.Bool
	evilSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		evilHit.Store(true)
		_, _ = w.Write(payload)
	}))
	defer evilSrv.Close()

	var manifest Manifest
	var redirectTarget string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/latest/release/linux-x64.json":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(manifest)
		case "/pkg.zip":
			http.Redirect(w, r, redirectTarget, http.StatusFound)
		case "/final/pkg.zip":
			_, _ = w.Write(payload)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	manifest = makeSignedManifest(t, priv, ChannelRelease, "linux-x64", "1.0.1", 1000001, 100, payload, srv.URL+"/pkg.zip")
	mgr, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg1"),
		CacheDir:           filepath.Join(tmpDir, "cache1"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		BaseURLOverride:    srv.URL,
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	defer mgr.Close()

	if st, err := mgr.Check(context.Background(), true); err != nil || st.Status != StatusAvailable {
		t.Fatalf("Check: state=%+v err=%v", st, err)
	}

	redirectTarget = evilSrv.URL + "/pkg.zip"
	if st, err := mgr.Download(context.Background()); err == nil || st.Status != StatusError {
		t.Fatalf("expected Download to reject redirect to untrusted host, got state=%+v err=%v", st, err)
	}
	if evilHit.Load() {
		t.Fatal("manager followed redirect to untrusted host")
	}

	// Same-origin redirect on allowed host should still succeed.
	redirectTarget = srv.URL + "/final/pkg.zip"
	if st, err := mgr.Download(context.Background()); err != nil || st.Status != StatusReady {
		t.Fatalf("expected same-origin allowed redirect to succeed, got state=%+v err=%v", st, err)
	}

	// 2. HTTPS -> HTTP downgrade redirect must be rejected (both to HTTP CDN and to HTTP override/dynamic host).
	var tlsManifest Manifest
	var tlsRedirectTarget string
	tlsSrv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/latest/release/linux-x64.json":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(tlsManifest)
		case "/pkg.zip":
			http.Redirect(w, r, tlsRedirectTarget, http.StatusFound)
		default:
			http.NotFound(w, r)
		}
	}))
	defer tlsSrv.Close()

	tlsManifest = makeSignedManifest(t, priv, ChannelRelease, "linux-x64", "1.0.2", 1000002, 100, payload, tlsSrv.URL+"/pkg.zip")
	mgrTLS, err := NewManager(Options{
		AppConfigDir:       filepath.Join(tmpDir, "cfg-tls"),
		CacheDir:           filepath.Join(tmpDir, "cache-tls"),
		CurrentVersion:     "1.0.0",
		CurrentVersionCode: 1000000,
		Platform:           "linux-x64",
		BaseURLOverride:    tlsSrv.URL,
		PublicKeyOverride:  pubB64,
		DisableAutoCheck:   true,
		HTTPClient:         tlsSrv.Client(),
	})
	if err != nil {
		t.Fatalf("NewManager tls: %v", err)
	}
	defer mgrTLS.Close()

	if st, err := mgrTLS.Check(context.Background(), true); err != nil || st.Status != StatusAvailable {
		t.Fatalf("Check tls: state=%+v err=%v", st, err)
	}

	tlsRedirectTarget = "http://dl.lazycat.cloud/lzc-browser/pkg.zip"
	if st, err := mgrTLS.Download(context.Background()); err == nil || st.Status != StatusError || !strings.Contains(err.Error(), "downgraded") {
		t.Fatalf("expected HTTPS->HTTP redirect downgrade error, got state=%+v err=%v", st, err)
	}
}
