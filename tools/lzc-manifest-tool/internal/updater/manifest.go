package updater

import (
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"fmt"
	"runtime"
	"strconv"
	"strings"
)

const (
	// SigningDomain binds every manifest signature to LazyCat Browser updates.
	SigningDomain = "lzc-browser-update-v1"

	ChannelRelease = "release"
	ChannelBeta    = "beta"
	ChannelNightly = "nightly"
)

// DefaultPublicKeyBase64 holds the production Ed25519 public key(s) (base64,
// 32 bytes each). Multiple comma-separated base64 public keys may be specified
// to support seamless key rotation. It can be injected at build time via:
//   -ldflags "-X lzc-bridge/internal/updater.DefaultPublicKeyBase64=..."
// When empty, only an explicit Options.PublicKeyOverride can verify manifests;
// manifests are never accepted without signature verification.
var DefaultPublicKeyBase64 = ""

type ManifestPackage struct {
	Filename    string `json:"filename"`
	URL         string `json:"url"`
	Size        int64  `json:"size"`
	SHA512      string `json:"sha512"`
	SHA256      string `json:"sha256"`
	BlockmapURL string `json:"blockmapUrl,omitempty"`
}

type Manifest struct {
	SchemaVersion      int             `json:"schemaVersion"`
	Channel            string          `json:"channel"`
	Platform           string          `json:"platform"`
	Version            string          `json:"version"`
	VersionCode        int64           `json:"versionCode"`
	GitCommit          string          `json:"gitCommit,omitempty"`
	PublishedAt        string          `json:"publishedAt"`
	RolloutPercent     int             `json:"rolloutPercent"`
	MinRequiredVersion string          `json:"minRequiredVersion,omitempty"`
	ReleaseNotesZh     string          `json:"releaseNotesZh,omitempty"`
	ReleaseNotesEn     string          `json:"releaseNotesEn,omitempty"`
	ReleaseNotesURL    string          `json:"releaseNotesUrl,omitempty"`
	Package            ManifestPackage `json:"package"`
	Signature          string          `json:"signature"`
}

// CurrentPlatform returns the canonical update platform string for runtime.GOOS/GOARCH.
func CurrentPlatform() string {
	return PlatformFor(runtime.GOOS, runtime.GOARCH)
}

func PlatformFor(goos, goarch string) string {
	osName := strings.ToLower(strings.TrimSpace(goos))
	arch := strings.ToLower(strings.TrimSpace(goarch))
	switch osName {
	case "linux":
		switch arch {
		case "amd64":
			return "linux-x64"
		case "arm64":
			return "linux-arm64"
		case "386":
			return "linux-x86"
		default:
			return "linux-" + arch
		}
	case "android":
		switch arch {
		case "arm64":
			return "android-arm64"
		case "arm":
			return "android-arm"
		case "amd64":
			return "android-x64"
		case "386":
			return "android-x86"
		default:
			return "android-" + arch
		}
	case "windows":
		switch arch {
		case "amd64":
			return "win-x64"
		case "386":
			return "win-x86"
		case "arm64":
			return "win-arm64"
		default:
			return "win-" + arch
		}
	case "darwin":
		switch arch {
		case "arm64":
			return "mac-arm64"
		case "amd64":
			return "mac-x64"
		default:
			return "mac-" + arch
		}
	case "ios":
		if arch == "arm64" {
			return "ios-arm64"
		}
		return "ios-" + arch
	default:
		return osName + "-" + arch
	}
}

var supportedUpdatePlatforms = []string{
	"linux-x64",
	"linux-arm64",
	"win-x64",
	"win-x86",
	"win-arm64",
	"mac-arm64",
	"mac-x64",
	"mac-universal",
	"android-arm64",
	"android-arm",
	"android-x64",
	"android-x86",
}

// SupportedUpdatePlatforms returns the 12 self-update platforms for the given channel.
func SupportedUpdatePlatforms(channel string) []string {
	_ = NormalizeChannel(channel)
	out := make([]string, len(supportedUpdatePlatforms))
	copy(out, supportedUpdatePlatforms)
	return out
}

// SupportedReleasePlatforms returns all release platforms for the given channel,
// including ios-arm64 on release and beta (but not nightly).
func SupportedReleasePlatforms(channel string) []string {
	ch := NormalizeChannel(channel)
	out := SupportedUpdatePlatforms(ch)
	if ch == ChannelRelease || ch == ChannelBeta {
		out = append(out, "ios-arm64")
	}
	return out
}

// IsSupportedPlatformForChannel reports whether platform is supported for channel.
func IsSupportedPlatformForChannel(platform, channel string) bool {
	p := strings.TrimSpace(platform)
	for _, candidate := range SupportedReleasePlatforms(channel) {
		if candidate == p {
			return true
		}
	}
	return false
}

func NormalizeChannel(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case ChannelBeta, "testing":
		return ChannelBeta
	case ChannelNightly, "canary", "dev", "development":
		return ChannelNightly
	case ChannelRelease, "stable":
		return ChannelRelease
	default:
		return ChannelRelease
	}
}

func ParsePublicKeyBase64(b64 string) (ed25519.PublicKey, error) {
	trimmed := strings.TrimSpace(b64)
	if trimmed == "" {
		return nil, errors.New("update public key is not configured")
	}
	raw, err := base64.StdEncoding.DecodeString(trimmed)
	if err != nil {
		return nil, fmt.Errorf("decode public key: %w", err)
	}
	if len(raw) != ed25519.PublicKeySize {
		return nil, fmt.Errorf("invalid ed25519 public key length: %d", len(raw))
	}
	return ed25519.PublicKey(raw), nil
}

// ParsePublicKeysBase64 parses one or more comma-separated base64 Ed25519
// public keys for signature verification and key rotation.
func ParsePublicKeysBase64(spec string) ([]ed25519.PublicKey, error) {
	trimmed := strings.TrimSpace(spec)
	if trimmed == "" {
		return nil, errors.New("update public key is not configured")
	}
	parts := strings.Split(trimmed, ",")
	keys := make([]ed25519.PublicKey, 0, len(parts))
	seen := make(map[string]struct{}, len(parts))
	for _, part := range parts {
		p := strings.TrimSpace(part)
		if p == "" {
			continue
		}
		key, err := ParsePublicKeyBase64(p)
		if err != nil {
			return nil, err
		}
		kStr := string(key)
		if _, dup := seen[kStr]; dup {
			continue
		}
		seen[kStr] = struct{}{}
		keys = append(keys, key)
	}
	if len(keys) == 0 {
		return nil, errors.New("update public key is not configured")
	}
	return keys, nil
}

func ParsePrivateKeyBase64(b64 string) (ed25519.PrivateKey, error) {
	trimmed := strings.TrimSpace(b64)
	if trimmed == "" {
		return nil, errors.New("update private key is empty")
	}
	raw, err := base64.StdEncoding.DecodeString(trimmed)
	if err != nil {
		return nil, fmt.Errorf("decode private key: %w", err)
	}
	switch len(raw) {
	case ed25519.SeedSize:
		return ed25519.NewKeyFromSeed(raw), nil
	case ed25519.PrivateKeySize:
		return ed25519.PrivateKey(raw), nil
	default:
		return nil, fmt.Errorf("invalid ed25519 private key length: %d", len(raw))
	}
}

// CanonicalSigningPayload builds the deterministic payload signed by CI.
// All critical control fields are serialized in a fixed line-delimited layout;
// empty optional strings deterministically produce empty lines.
func CanonicalSigningPayload(m Manifest) []byte {
	var b strings.Builder
	b.WriteString(SigningDomain)
	b.WriteByte('\n')
	b.WriteString(strconv.Itoa(m.SchemaVersion))
	b.WriteByte('\n')
	b.WriteString(strings.TrimSpace(m.Channel))
	b.WriteByte('\n')
	b.WriteString(strings.TrimSpace(m.Platform))
	b.WriteByte('\n')
	b.WriteString(strings.TrimSpace(m.Version))
	b.WriteByte('\n')
	b.WriteString(strconv.FormatInt(m.VersionCode, 10))
	b.WriteByte('\n')
	b.WriteString(strings.TrimSpace(m.GitCommit))
	b.WriteByte('\n')
	b.WriteString(strings.TrimSpace(m.PublishedAt))
	b.WriteByte('\n')
	b.WriteString(strings.TrimSpace(m.MinRequiredVersion))
	b.WriteByte('\n')
	b.WriteString(strconv.Itoa(m.RolloutPercent))
	b.WriteByte('\n')
	b.WriteString(strings.TrimSpace(m.Package.URL))
	b.WriteByte('\n')
	b.WriteString(strings.TrimSpace(m.Package.Filename))
	b.WriteByte('\n')
	b.WriteString(strconv.FormatInt(m.Package.Size, 10))
	b.WriteByte('\n')
	b.WriteString(strings.ToLower(strings.TrimSpace(m.Package.SHA512)))
	b.WriteByte('\n')
	b.WriteString(strings.ToLower(strings.TrimSpace(m.Package.SHA256)))
	b.WriteByte('\n')
	return []byte(b.String())
}

func SignManifest(m *Manifest, privKey ed25519.PrivateKey) error {
	if m == nil {
		return errors.New("manifest is nil")
	}
	if len(privKey) != ed25519.PrivateKeySize {
		return errors.New("invalid ed25519 private key")
	}
	if err := validateManifestFields(*m); err != nil {
		return err
	}
	sig := ed25519.Sign(privKey, CanonicalSigningPayload(*m))
	m.Signature = base64.StdEncoding.EncodeToString(sig)
	return nil
}

func VerifyManifestSignature(m Manifest, pubKey ed25519.PublicKey) error {
	if len(pubKey) != ed25519.PublicKeySize {
		return errors.New("update public key is invalid or unconfigured")
	}
	return VerifyManifestSignatureAny(m, []ed25519.PublicKey{pubKey})
}

// VerifyManifestSignatureAny succeeds if any trusted Ed25519 public key in
// pubKeys validates the manifest signature.
func VerifyManifestSignatureAny(m Manifest, pubKeys []ed25519.PublicKey) error {
	if len(pubKeys) == 0 {
		return errors.New("update public key is invalid or unconfigured")
	}
	for _, pubKey := range pubKeys {
		if len(pubKey) != ed25519.PublicKeySize {
			return errors.New("update public key is invalid or unconfigured")
		}
	}
	if err := validateManifestFields(m); err != nil {
		return err
	}
	sig, err := base64.StdEncoding.DecodeString(strings.TrimSpace(m.Signature))
	if err != nil {
		return fmt.Errorf("decode manifest signature: %w", err)
	}
	if len(sig) != ed25519.SignatureSize {
		return errors.New("invalid manifest signature size")
	}
	payload := CanonicalSigningPayload(m)
	for _, pubKey := range pubKeys {
		if ed25519.Verify(pubKey, payload, sig) {
			return nil
		}
	}
	return errors.New("manifest ed25519 signature verification failed")
}

func validateManifestFields(m Manifest) error {
	if m.SchemaVersion != 1 {
		return fmt.Errorf("unsupported manifest schemaVersion: %d", m.SchemaVersion)
	}
	if strings.TrimSpace(m.Channel) == "" {
		return errors.New("manifest channel is empty")
	}
	if strings.TrimSpace(m.Platform) == "" {
		return errors.New("manifest platform is empty")
	}
	if strings.TrimSpace(m.Version) == "" {
		return errors.New("manifest version is empty")
	}
	if m.VersionCode <= 0 {
		return fmt.Errorf("manifest versionCode must be > 0, got %d", m.VersionCode)
	}
	if m.RolloutPercent < 0 || m.RolloutPercent > 100 {
		return fmt.Errorf("manifest rolloutPercent must be in 0..100, got %d", m.RolloutPercent)
	}
	if strings.TrimSpace(m.Package.Filename) == "" {
		return errors.New("manifest package.filename is empty")
	}
	if strings.TrimSpace(m.Package.URL) == "" {
		return errors.New("manifest package.url is empty")
	}
	if m.Package.Size <= 0 {
		return fmt.Errorf("manifest package.size must be > 0, got %d", m.Package.Size)
	}
	if len(strings.TrimSpace(m.Package.SHA512)) != 128 {
		return errors.New("manifest package.sha512 must be 128 hex chars")
	}
	if len(strings.TrimSpace(m.Package.SHA256)) != 64 {
		return errors.New("manifest package.sha256 must be 64 hex chars")
	}
	for _, field := range []struct {
		name string
		val  string
	}{
		{"channel", m.Channel},
		{"platform", m.Platform},
		{"version", m.Version},
		{"gitCommit", m.GitCommit},
		{"publishedAt", m.PublishedAt},
		{"minRequiredVersion", m.MinRequiredVersion},
		{"package.url", m.Package.URL},
		{"package.filename", m.Package.Filename},
		{"package.sha512", m.Package.SHA512},
		{"package.sha256", m.Package.SHA256},
	} {
		if strings.ContainsAny(field.val, "\r\n") {
			return fmt.Errorf("manifest %s contains newline characters", field.name)
		}
	}
	return nil
}

// CompareVersions returns:
//   -1 if current < target
//    0 if current == target
//   +1 if current > target
func CompareVersions(currentVer string, currentCode int64, target Manifest) int {
	if strings.HasPrefix(target.Platform, "android-") {
		if currentCode > 0 && target.VersionCode > 0 {
			switch {
			case currentCode < target.VersionCode:
				return -1
			case currentCode > target.VersionCode:
				return 1
			default:
				return 0
			}
		}
	}

	if cmp, ok := compareSemver(currentVer, target.Version); ok {
		if cmp != 0 {
			return cmp
		}
		if currentCode > 0 && target.VersionCode > 0 && currentCode != target.VersionCode {
			if currentCode < target.VersionCode {
				return -1
			}
			return 1
		}
		return 0
	}

	if currentCode > 0 && target.VersionCode > 0 {
		if currentCode < target.VersionCode {
			return -1
		}
		if currentCode > target.VersionCode {
			return 1
		}
		return 0
	}
	return strings.Compare(strings.TrimSpace(currentVer), strings.TrimSpace(target.Version))
}

type semverParts struct {
	nums       []int
	prerelease string
}

func parseSemver(raw string) (semverParts, bool) {
	s := strings.TrimSpace(raw)
	if fields := strings.Fields(s); len(fields) > 0 {
		s = fields[0]
	}
	s = strings.TrimPrefix(s, "v")
	if s == "" {
		return semverParts{}, false
	}
	if idx := strings.IndexByte(s, '+'); idx >= 0 {
		s = s[:idx]
	}
	prerelease := ""
	if idx := strings.IndexByte(s, '-'); idx >= 0 {
		prerelease = s[idx+1:]
		s = s[:idx]
	}
	parts := strings.Split(s, ".")
	if len(parts) < 3 || len(parts) > 4 {
		return semverParts{}, false
	}
	nums := make([]int, len(parts))
	for i, p := range parts {
		v, err := strconv.Atoi(p)
		if err != nil || v < 0 {
			return semverParts{}, false
		}
		nums[i] = v
	}
	return semverParts{nums: nums, prerelease: prerelease}, true
}

func compareSemver(a, b string) (int, bool) {
	pa, ok := parseSemver(a)
	if !ok {
		return 0, false
	}
	pb, ok := parseSemver(b)
	if !ok {
		return 0, false
	}
	maxLen := len(pa.nums)
	if len(pb.nums) > maxLen {
		maxLen = len(pb.nums)
	}
	for i := 0; i < maxLen; i++ {
		var va, vb int
		if i < len(pa.nums) {
			va = pa.nums[i]
		}
		if i < len(pb.nums) {
			vb = pb.nums[i]
		}
		if va < vb {
			return -1, true
		}
		if va > vb {
			return 1, true
		}
	}
	if pa.prerelease == "" && pb.prerelease == "" {
		return 0, true
	}
	if pa.prerelease == "" {
		return 1, true
	}
	if pb.prerelease == "" {
		return -1, true
	}
	return strings.Compare(pa.prerelease, pb.prerelease), true
}
