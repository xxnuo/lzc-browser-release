package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"lzc-bridge/internal/updater"
)

func usage() {
	fmt.Fprintln(os.Stderr, `Usage:
  lzc-manifest-tool keygen [--out-dir <dir>]
  lzc-manifest-tool sign --file <pkg> --version <ver> --version-code <code> --channel <release|beta|nightly> --platform <plat> --url <url> --privkey <b64|path> --out <manifest.json> [options]
  lzc-manifest-tool resign --in <manifest.json> --privkey <b64|path> --out <manifest.json> [--rollout <0..100>] [--min-required-version <ver> | --clear-min-required-version] [--url <url>] [--notes <text>]
  lzc-manifest-tool verify --manifest <manifest.json> --pubkey <b64[,b64...]|path>`)
}

func loadPrivateKey(spec string) (ed25519.PrivateKey, error) {
	trimmed := strings.TrimSpace(spec)
	if trimmed == "" {
		return nil, fmt.Errorf("private key is empty")
	}
	if data, err := os.ReadFile(trimmed); err == nil {
		return updater.ParsePrivateKeyBase64(string(data))
	} else {
		if key, parseErr := updater.ParsePrivateKeyBase64(trimmed); parseErr == nil {
			return key, nil
		} else if strings.ContainsAny(trimmed, "/\\") {
			return nil, fmt.Errorf("read private key file %q: %w", trimmed, err)
		} else {
			return nil, parseErr
		}
	}
}

func loadPublicKeys(spec string) ([]ed25519.PublicKey, error) {
	trimmed := strings.TrimSpace(spec)
	if trimmed == "" {
		return nil, fmt.Errorf("public key is empty")
	}
	if data, err := os.ReadFile(trimmed); err == nil {
		return updater.ParsePublicKeysBase64(string(data))
	} else {
		if keys, parseErr := updater.ParsePublicKeysBase64(trimmed); parseErr == nil {
			return keys, nil
		} else if strings.ContainsAny(trimmed, "/\\") {
			return nil, fmt.Errorf("read public key file %q: %w", trimmed, err)
		} else {
			return nil, parseErr
		}
	}
}

func atomicWriteFile(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".lzc-manifest-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}

func runKeygen(args []string) error {
	fs := flag.NewFlagSet("keygen", flag.ContinueOnError)
	outDir := fs.String("out-dir", "", "Optional directory to write update-ed25519.pub and update-ed25519.key")
	if err := fs.Parse(args); err != nil {
		return err
	}

	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return err
	}
	pubB64 := base64.StdEncoding.EncodeToString(pub)
	privB64 := base64.StdEncoding.EncodeToString(priv)
	if *outDir != "" {
		if err := os.MkdirAll(*outDir, 0o700); err != nil {
			return err
		}
		if err := os.WriteFile(filepath.Join(*outDir, "update-ed25519.pub"), []byte(pubB64+"\n"), 0o644); err != nil {
			return err
		}
		if err := os.WriteFile(filepath.Join(*outDir, "update-ed25519.key"), []byte(privB64+"\n"), 0o600); err != nil {
			return err
		}
	}
	fmt.Printf("PUBLIC_KEY_B64=%s\nPRIVATE_KEY_B64=%s\n", pubB64, privB64)
	return nil
}

func runSign(args []string) error {
	fs := flag.NewFlagSet("sign", flag.ContinueOnError)
	pkgFile := fs.String("file", "", "Path to package archive/apk")
	version := fs.String("version", "", "Version string, e.g. 1.0.1")
	versionCode := fs.Int64("version-code", 0, "Numeric version code")
	gitCommit := fs.String("git-commit", "", "Optional short git commit hash")
	channel := fs.String("channel", updater.ChannelRelease, "Release channel (release|beta|nightly)")
	platform := fs.String("platform", "", "Target platform (linux-x64|linux-arm64|win-x64|win-x86|win-arm64|mac-arm64|mac-x64|mac-universal|android-arm64|android-arm|android-x64|android-x86)")
	pkgURL := fs.String("url", "", "Public download URL")
	blockmapURL := fs.String("blockmap-url", "", "Optional blockmap URL")
	rollout := fs.Int("rollout", 100, "Rollout percentage 0..100")
	minRequired := fs.String("min-required", "", "Minimum required version")
	minRequiredVer := fs.String("min-required-version", "", "Alias for --min-required")
	notesZh := fs.String("notes-zh", "", "Chinese release notes")
	notesEn := fs.String("notes-en", "", "English release notes")
	notesURL := fs.String("notes-url", "https://lazycat.cloud/download", "Release notes URL")
	privSpec := fs.String("privkey", "", "Ed25519 private key base64 or file path")
	outPath := fs.String("out", "", "Output manifest JSON path")
	if err := fs.Parse(args); err != nil {
		return err
	}

	if *pkgFile == "" || *version == "" || *versionCode <= 0 || *platform == "" || *pkgURL == "" || *privSpec == "" || *outPath == "" {
		return fmt.Errorf("missing required flags for sign")
	}
	if *rollout < 0 || *rollout > 100 {
		return fmt.Errorf("--rollout must be in 0..100, got %d", *rollout)
	}
	resolvedMinReq := strings.TrimSpace(*minRequired)
	if v := strings.TrimSpace(*minRequiredVer); v != "" {
		if resolvedMinReq != "" && resolvedMinReq != v {
			return fmt.Errorf("--min-required and --min-required-version conflict")
		}
		resolvedMinReq = v
	}

	ch := updater.NormalizeChannel(*channel)
	plat := strings.TrimSpace(*platform)
	if !updater.IsSupportedPlatformForChannel(plat, ch) || !slices.Contains(updater.SupportedUpdatePlatforms(ch), plat) {
		return fmt.Errorf("unsupported platform %q for channel %q", plat, ch)
	}

	privKey, err := loadPrivateKey(*privSpec)
	if err != nil {
		return err
	}

	f, err := os.Open(*pkgFile)
	if err != nil {
		return err
	}
	defer f.Close()

	h512 := sha512.New()
	h256 := sha256.New()
	size, err := io.Copy(io.MultiWriter(h512, h256), f)
	if err != nil {
		return err
	}

	m := updater.Manifest{
		SchemaVersion:      1,
		Channel:            ch,
		Platform:           plat,
		Version:            strings.TrimSpace(*version),
		VersionCode:        *versionCode,
		GitCommit:          strings.TrimSpace(*gitCommit),
		PublishedAt:        time.Now().UTC().Format(time.RFC3339),
		RolloutPercent:     *rollout,
		MinRequiredVersion: resolvedMinReq,
		ReleaseNotesZh:     *notesZh,
		ReleaseNotesEn:     *notesEn,
		ReleaseNotesURL:    *notesURL,
		Package: updater.ManifestPackage{
			Filename:    filepath.Base(*pkgFile),
			URL:         strings.TrimSpace(*pkgURL),
			Size:        size,
			SHA512:      hex.EncodeToString(h512.Sum(nil)),
			SHA256:      hex.EncodeToString(h256.Sum(nil)),
			BlockmapURL: strings.TrimSpace(*blockmapURL),
		},
	}

	if err := updater.SignManifest(&m, privKey); err != nil {
		return err
	}

	data, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	return atomicWriteFile(*outPath, append(data, '\n'), 0o644)
}

func runResign(args []string) error {
	fs := flag.NewFlagSet("resign", flag.ContinueOnError)
	inPath := fs.String("in", "", "Input manifest JSON path")
	privSpec := fs.String("privkey", "", "Ed25519 private key base64 or file path")
	outPath := fs.String("out", "", "Output manifest JSON path (may equal --in)")
	rollout := fs.Int("rollout", -1, "Optional rollout percentage 0..100 (-1 keeps unchanged)")
	minRequiredVersion := fs.String("min-required-version", "", "Optional minimum required version")
	clearMinRequiredVersion := fs.Bool("clear-min-required-version", false, "Clear minRequiredVersion")
	pkgURL := fs.String("url", "", "Optional updated package.url")
	notes := fs.String("notes", "", "Optional updated release notes (updates releaseNotesZh and releaseNotesEn)")
	notesZh := fs.String("notes-zh", "", "Optional updated Chinese release notes")
	notesEn := fs.String("notes-en", "", "Optional updated English release notes")
	notesURL := fs.String("notes-url", "", "Optional updated releaseNotesUrl")
	if err := fs.Parse(args); err != nil {
		return err
	}

	visited := make(map[string]bool)
	fs.Visit(func(f *flag.Flag) {
		visited[f.Name] = true
	})

	if strings.TrimSpace(*inPath) == "" || strings.TrimSpace(*privSpec) == "" || strings.TrimSpace(*outPath) == "" {
		return fmt.Errorf("--in, --privkey, and --out are required for resign")
	}
	if visited["min-required-version"] && *clearMinRequiredVersion {
		return fmt.Errorf("--min-required-version and --clear-min-required-version cannot be used together")
	}

	privKey, err := loadPrivateKey(*privSpec)
	if err != nil {
		return err
	}

	raw, err := os.ReadFile(*inPath)
	if err != nil {
		return fmt.Errorf("read input manifest %q: %w", *inPath, err)
	}
	var m updater.Manifest
	if err := json.Unmarshal(raw, &m); err != nil {
		return fmt.Errorf("parse input manifest %q: %w", *inPath, err)
	}

	if *rollout != -1 {
		if *rollout < 0 || *rollout > 100 {
			return fmt.Errorf("--rollout must be in 0..100, got %d", *rollout)
		}
		m.RolloutPercent = *rollout
	}

	if *clearMinRequiredVersion {
		m.MinRequiredVersion = ""
	} else if visited["min-required-version"] {
		m.MinRequiredVersion = strings.TrimSpace(*minRequiredVersion)
	}

	if visited["url"] {
		trimmedURL := strings.TrimSpace(*pkgURL)
		if trimmedURL == "" {
			return fmt.Errorf("--url cannot be empty")
		}
		m.Package.URL = trimmedURL
	}

	if visited["notes"] {
		m.ReleaseNotesZh = *notes
		m.ReleaseNotesEn = *notes
	}
	if visited["notes-zh"] {
		m.ReleaseNotesZh = *notesZh
	}
	if visited["notes-en"] {
		m.ReleaseNotesEn = *notesEn
	}
	if visited["notes-url"] {
		m.ReleaseNotesURL = strings.TrimSpace(*notesURL)
	}

	if err := updater.SignManifest(&m, privKey); err != nil {
		return err
	}

	data, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	return atomicWriteFile(*outPath, append(data, '\n'), 0o644)
}

func runVerify(args []string) error {
	fs := flag.NewFlagSet("verify", flag.ContinueOnError)
	manifestPath := fs.String("manifest", "", "Manifest JSON path")
	pubSpec := fs.String("pubkey", "", "Ed25519 public key(s) base64 (comma-separated) or file path")
	if err := fs.Parse(args); err != nil {
		return err
	}

	if *manifestPath == "" || *pubSpec == "" {
		return fmt.Errorf("--manifest and --pubkey are required")
	}
	pubKeys, err := loadPublicKeys(*pubSpec)
	if err != nil {
		return err
	}
	raw, err := os.ReadFile(*manifestPath)
	if err != nil {
		return err
	}
	var m updater.Manifest
	if err := json.Unmarshal(raw, &m); err != nil {
		return err
	}
	if err := updater.VerifyManifestSignatureAny(m, pubKeys); err != nil {
		return err
	}
	fmt.Printf("OK: %s %s (%s)\n", m.Platform, m.Version, m.Channel)
	return nil
}

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "keygen":
		err = runKeygen(os.Args[2:])
	case "sign":
		err = runSign(os.Args[2:])
	case "resign":
		err = runResign(os.Args[2:])
	case "verify":
		err = runVerify(os.Args[2:])
	default:
		usage()
		os.Exit(2)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "ERROR: %v\n", err)
		os.Exit(1)
	}
}
