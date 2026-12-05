package updater

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const (
	StatusIdle        = "idle"
	StatusChecking    = "checking"
	StatusAvailable   = "available"
	StatusDownloading = "downloading"
	StatusVerifying   = "verifying"
	StatusReady       = "ready"
	StatusApplying    = "applying"
	StatusUpToDate    = "up_to_date"
	StatusError       = "error"

	defaultCheckInitialDelay = 3 * time.Minute
	defaultCheckInterval     = 6 * time.Hour
)

var DefaultBaseURLs = []string{
	"https://dl.lazycat.cloud/lzc-browser",
	"https://dl.lazycatmicroserver.com/lzc-browser",
}

var trustedCDNHosts = map[string]struct{}{
	"dl.lazycat.cloud":          {},
	"dl.lazycatcloud.com":       {},
	"dl.lazycatmicroserver.com": {},
}

type QueryDlDomainFunc func(ctx context.Context) (string, error)
type OnStateChangedFunc func(st State)

type Options struct {
	AppConfigDir       string
	CacheDir           string
	CurrentVersion     string
	CurrentVersionCode int64
	BuildChannel       string
	CurrentGitCommit   string
	Platform           string
	InitialChannel     string
	ChannelLocked      bool
	BaseURLOverride    string
	PublicKeyOverride  string
	DisableAutoCheck   bool
	CanAutoApply       bool
	HTTPClient         *http.Client
	QueryDlDomain      QueryDlDomainFunc
	OnStateChanged     OnStateChangedFunc
}

type State struct {
	Status             string    `json:"status"`
	Channel            string    `json:"channel"`
	CurrentVersion     string    `json:"currentVersion"`
	CurrentVersionCode int64     `json:"currentVersionCode"`
	CurrentChannel     string    `json:"currentChannel,omitempty"`
	CurrentGitCommit   string    `json:"currentGitCommit,omitempty"`
	ChannelLocked      bool      `json:"channelLocked,omitempty"`
	Platform           string    `json:"platform"`
	Latest             *Manifest `json:"latest,omitempty"`
	DownloadedPath     string    `json:"downloadedPath,omitempty"`
	DownloadedBytes    int64     `json:"downloadedBytes"`
	TotalBytes         int64     `json:"totalBytes"`
	Progress           int       `json:"progress"`
	IgnoredVersion     string    `json:"ignoredVersion,omitempty"`
	LastCheckedAt      string    `json:"lastCheckedAt,omitempty"`
	Error              string    `json:"error,omitempty"`
	CanAutoApply       bool      `json:"canAutoApply"`
	DownloadDomain     string    `json:"downloadDomain,omitempty"`
	Mandatory          bool      `json:"mandatory,omitempty"`
}

type persistedState struct {
	Cohort         int    `json:"cohort"`
	Channel        string `json:"channel,omitempty"`
	IgnoredVersion string `json:"ignoredVersion,omitempty"`
	LastCheckedAt  string `json:"lastCheckedAt,omitempty"`
}

type Manager struct {
	opts       Options
	httpClient *http.Client
	stateFile  string

	rootCtx    context.Context
	rootCancel context.CancelFunc
	wg         sync.WaitGroup

	mu             sync.Mutex
	state          State
	cohort         int
	dynamicOrigins map[string]struct{}
	downloadCancel context.CancelFunc
	closed         bool
}

func NewManager(opts Options) (*Manager, error) {
	if strings.TrimSpace(opts.AppConfigDir) == "" {
		return nil, errors.New("updater AppConfigDir is required")
	}
	if strings.TrimSpace(opts.CacheDir) == "" {
		opts.CacheDir = filepath.Join(opts.AppConfigDir, "cache")
	}
	if strings.TrimSpace(opts.Platform) == "" {
		opts.Platform = CurrentPlatform()
	}
	if strings.TrimSpace(opts.CurrentVersion) == "" {
		opts.CurrentVersion = "0.0.0"
	}
	client := opts.HTTPClient
	if client == nil {
		client = &http.Client{Timeout: 30 * time.Second}
	}

	if err := os.MkdirAll(opts.AppConfigDir, 0o700); err != nil {
		return nil, fmt.Errorf("mkdir updater config dir: %w", err)
	}
	if err := os.MkdirAll(filepath.Join(opts.CacheDir, "updates"), 0o700); err != nil {
		return nil, fmt.Errorf("mkdir updater cache dir: %w", err)
	}

	stateFile := filepath.Join(opts.AppConfigDir, "updater_state.json")
	persisted, loaded := loadPersistedState(stateFile)
	if !loaded {
		persisted.Cohort = randomCohort()
	}
	buildChannel := strings.ToLower(strings.TrimSpace(opts.BuildChannel))
	defaultForBuild := ChannelRelease
	if buildChannel != "" {
		defaultForBuild = NormalizeChannel(buildChannel)
	}
	var channel string
	switch {
	case strings.TrimSpace(opts.InitialChannel) != "":
		channel = NormalizeChannel(opts.InitialChannel)
	case opts.ChannelLocked:
		channel = defaultForBuild
	case strings.TrimSpace(persisted.Channel) != "":
		channel = NormalizeChannel(persisted.Channel)
	default:
		channel = defaultForBuild
	}
	persisted.Channel = channel
	_ = savePersistedState(stateFile, persisted)

	rootCtx, rootCancel := context.WithCancel(context.Background())
	m := &Manager{
		opts:           opts,
		httpClient:     client,
		stateFile:      stateFile,
		rootCtx:        rootCtx,
		rootCancel:     rootCancel,
		cohort:         persisted.Cohort,
		dynamicOrigins: make(map[string]struct{}),
		state: State{
			Status:             StatusIdle,
			Channel:            channel,
			CurrentVersion:     opts.CurrentVersion,
			CurrentVersionCode: opts.CurrentVersionCode,
			CurrentChannel:     buildChannel,
			CurrentGitCommit:   strings.TrimSpace(opts.CurrentGitCommit),
			ChannelLocked:      opts.ChannelLocked,
			Platform:           opts.Platform,
			IgnoredVersion:     persisted.IgnoredVersion,
			LastCheckedAt:      persisted.LastCheckedAt,
			CanAutoApply:       opts.CanAutoApply,
		},
	}

	if !opts.DisableAutoCheck {
		m.wg.Add(1)
		go m.autoCheckLoop()
	}
	return m, nil
}

func (m *Manager) Close() {
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return
	}
	m.closed = true
	if m.downloadCancel != nil {
		m.downloadCancel()
		m.downloadCancel = nil
	}
	m.mu.Unlock()

	m.rootCancel()
	m.wg.Wait()
}

func (m *Manager) State() State {
	m.mu.Lock()
	defer m.mu.Unlock()
	return cloneState(m.state)
}

func (m *Manager) Cohort() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.cohort
}

func (m *Manager) SetChannel(channel string) (State, error) {
	normalized := NormalizeChannel(channel)
	m.mu.Lock()
	if m.opts.ChannelLocked && m.state.Channel != normalized {
		st := cloneState(m.state)
		m.mu.Unlock()
		return st, fmt.Errorf("update channel is locked to %q for the installed build", m.state.Channel)
	}
	if m.state.Channel != normalized {
		m.state.Channel = normalized
		if m.state.Status != StatusDownloading && m.state.Status != StatusVerifying {
			m.state.Status = StatusIdle
			m.state.Latest = nil
			m.state.Mandatory = false
			m.state.DownloadedPath = ""
			m.state.DownloadedBytes = 0
			m.state.TotalBytes = 0
			m.state.Progress = 0
			m.state.Error = ""
		}
		m.persistLocked()
	}
	st := cloneState(m.state)
	m.mu.Unlock()
	m.notify(st)
	return st, nil
}

func (m *Manager) IgnoreVersion(version string) (State, error) {
	trimmed := strings.TrimSpace(version)
	m.mu.Lock()
	m.state.IgnoredVersion = trimmed
	if !m.state.Mandatory && m.state.Latest != nil && m.state.Latest.Version == trimmed &&
		(m.state.Status == StatusAvailable || m.state.Status == StatusUpToDate) {
		m.state.Status = StatusUpToDate
	}
	m.persistLocked()
	st := cloneState(m.state)
	m.mu.Unlock()
	m.notify(st)
	return st, nil
}

func (m *Manager) Cancel() State {
	m.mu.Lock()
	if m.downloadCancel != nil {
		m.downloadCancel()
		m.downloadCancel = nil
	}
	if m.state.Status == StatusDownloading || m.state.Status == StatusVerifying {
		if m.state.Latest != nil {
			m.state.Status = StatusAvailable
		} else {
			m.state.Status = StatusIdle
		}
		m.state.DownloadedBytes = 0
		m.state.TotalBytes = 0
		m.state.Progress = 0
		m.state.Error = ""
	}
	st := cloneState(m.state)
	m.mu.Unlock()
	m.notify(st)
	return st
}

func (m *Manager) autoCheckLoop() {
	defer m.wg.Done()
	timer := time.NewTimer(defaultCheckInitialDelay)
	defer timer.Stop()

	for {
		select {
		case <-m.rootCtx.Done():
			return
		case <-timer.C:
			_, _ = m.Check(m.rootCtx, false)
			timer.Reset(defaultCheckInterval)
		}
	}
}

func (m *Manager) ResolveBaseURLs(ctx context.Context, channel string) []string {
	if override := strings.TrimRight(strings.TrimSpace(m.opts.BaseURLOverride), "/"); override != "" {
		return []string{override}
	}

	var urls []string
	seen := make(map[string]struct{})
	add := func(raw string) {
		trimmed := strings.TrimRight(strings.TrimSpace(raw), "/")
		if trimmed == "" {
			return
		}
		if !strings.HasPrefix(trimmed, "http://") && !strings.HasPrefix(trimmed, "https://") {
			trimmed = "https://" + trimmed
		}
		if !strings.HasSuffix(trimmed, "/lzc-browser") {
			trimmed += "/lzc-browser"
		}
		if _, ok := seen[trimmed]; !ok {
			seen[trimmed] = struct{}{}
			urls = append(urls, trimmed)
		}
	}

	if m.opts.QueryDlDomain != nil {
		qCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		domain, err := m.opts.QueryDlDomain(qCtx)
		cancel()
		if err == nil && strings.TrimSpace(domain) != "" {
			normalized := strings.TrimRight(strings.TrimSpace(domain), "/")
			if !strings.HasPrefix(normalized, "http://") && !strings.HasPrefix(normalized, "https://") {
				normalized = "https://" + normalized
			}
			host := ""
			if _, parsedHost, origin, oErr := canonicalOrigin(normalized); oErr == nil {
				host = parsedHost
				m.mu.Lock()
				m.dynamicOrigins[origin] = struct{}{}
				m.mu.Unlock()
			}
			// Keep dl.lazycat.cloud primary when hportal returns its legacy overseas default.
			if host != "dl.lazycatmicroserver.com" {
				add(domain)
			}
		}
	}
	for _, fallback := range DefaultBaseURLs {
		add(fallback)
	}
	return urls
}

func (m *Manager) resolvePublicKeys() ([]ed25519.PublicKey, error) {
	keyStr := strings.TrimSpace(m.opts.PublicKeyOverride)
	if keyStr == "" {
		keyStr = DefaultPublicKeyBase64
	}
	return ParsePublicKeysBase64(keyStr)
}

func canonicalOrigin(rawURL string) (scheme, host, origin string, err error) {
	u, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil {
		return "", "", "", err
	}
	scheme = strings.ToLower(u.Scheme)
	if scheme != "http" && scheme != "https" {
		return "", "", "", fmt.Errorf("unsupported scheme %q", u.Scheme)
	}
	if u.User != nil {
		return "", "", "", errors.New("userinfo in URL is not allowed")
	}
	hostname := strings.ToLower(u.Hostname())
	if hostname == "" {
		return "", "", "", errors.New("URL host is empty")
	}
	port := u.Port()
	if (scheme == "https" && port == "443") || (scheme == "http" && port == "80") {
		port = ""
	}
	if port == "" {
		host = hostname
	} else {
		host = net.JoinHostPort(hostname, port)
	}
	origin = scheme + "://" + host
	return scheme, host, origin, nil
}

func (m *Manager) validateDownloadURL(rawURL string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.validateDownloadURLLocked(rawURL)
}

func (m *Manager) validateDownloadURLLocked(rawURL string) error {
	scheme, host, origin, err := canonicalOrigin(rawURL)
	if err != nil {
		return fmt.Errorf("untrusted download URL %q: %w", rawURL, err)
	}
	if scheme == "https" {
		if _, ok := trustedCDNHosts[host]; ok {
			return nil
		}
	}
	if override := strings.TrimSpace(m.opts.BaseURLOverride); override != "" {
		if _, _, ovOrigin, oErr := canonicalOrigin(override); oErr == nil && origin == ovOrigin {
			return nil
		}
	}
	if _, ok := m.dynamicOrigins[origin]; ok {
		return nil
	}
	return fmt.Errorf("download URL %q is not on an allowed host/scheme", rawURL)
}

func isMandatoryUpdate(currentVer, minRequiredVer string) bool {
	minVer := strings.TrimSpace(minRequiredVer)
	if minVer == "" {
		return false
	}
	if cmp, ok := compareSemver(currentVer, minVer); ok {
		return cmp < 0
	}
	return strings.Compare(strings.TrimSpace(currentVer), minVer) < 0
}

func (m *Manager) Check(ctx context.Context, manual bool) (State, error) {
	pubKeys, err := m.resolvePublicKeys()
	if err != nil {
		return m.failCheck(err)
	}

	m.mu.Lock()
	if m.state.Status == StatusDownloading || m.state.Status == StatusVerifying {
		st := cloneState(m.state)
		m.mu.Unlock()
		return st, nil
	}
	channel := m.state.Channel
	platform := m.state.Platform
	currentVer := m.state.CurrentVersion
	currentCode := m.state.CurrentVersionCode
	ignoredVer := m.state.IgnoredVersion
	cohort := m.cohort
	m.state.Status = StatusChecking
	m.state.Error = ""
	checkingState := cloneState(m.state)
	m.mu.Unlock()
	m.notify(checkingState)

	baseURLs := m.ResolveBaseURLs(ctx, channel)
	var manifest Manifest
	var usedBase string
	var fetchErrs []string

	for _, base := range baseURLs {
		manifestURL := fmt.Sprintf("%s/latest/%s/%s.json", base, channel, platform)
		fetched, err := m.fetchManifest(ctx, manifestURL, pubKeys, channel, platform)
		if err == nil {
			manifest = fetched
			usedBase = base
			break
		}
		fetchErrs = append(fetchErrs, fmt.Sprintf("%s: %v", manifestURL, err))
	}

	if usedBase == "" {
		return m.failCheck(fmt.Errorf("check update failed: %s", strings.Join(fetchErrs, "; ")))
	}

	if parsedURL, err := url.Parse(usedBase); err == nil {
		usedBase = parsedURL.Host
	}

	cmp := CompareVersions(currentVer, currentCode, manifest)
	mandatory := cmp < 0 && isMandatoryUpdate(currentVer, manifest.MinRequiredVersion)
	nowStr := time.Now().UTC().Format(time.RFC3339)

	m.mu.Lock()
	m.state.LastCheckedAt = nowStr
	m.state.DownloadDomain = usedBase
	m.state.Error = ""

	switch {
	case cmp >= 0:
		m.state.Latest = &manifest
		m.state.Mandatory = false
		m.state.Status = StatusUpToDate
	case !mandatory && !manual && manifest.RolloutPercent < 100 && cohort >= manifest.RolloutPercent:
		m.state.Latest = &manifest
		m.state.Mandatory = false
		m.state.Status = StatusUpToDate
	case !mandatory && !manual && ignoredVer != "" && ignoredVer == manifest.Version:
		m.state.Latest = &manifest
		m.state.Mandatory = false
		m.state.Status = StatusUpToDate
	default:
		m.state.Latest = &manifest
		m.state.Mandatory = mandatory
		cached := m.expectedPackagePath(manifest)
		if info, statErr := os.Stat(cached); statErr == nil && info.Size() == manifest.Package.Size {
			if verifyFileHashes(cached, manifest.Package.SHA512, manifest.Package.SHA256) == nil {
				m.state.DownloadedPath = cached
				m.state.DownloadedBytes = manifest.Package.Size
				m.state.TotalBytes = manifest.Package.Size
				m.state.Progress = 100
				m.state.Status = StatusReady
				m.persistLocked()
				st := cloneState(m.state)
				m.mu.Unlock()
				m.notify(st)
				return st, nil
			}
		}
		m.state.DownloadedPath = ""
		m.state.DownloadedBytes = 0
		m.state.TotalBytes = manifest.Package.Size
		m.state.Progress = 0
		m.state.Status = StatusAvailable
	}

	m.persistLocked()
	st := cloneState(m.state)
	m.mu.Unlock()
	m.notify(st)
	return st, nil
}

func (m *Manager) failCheck(err error) (State, error) {
	m.mu.Lock()
	m.state.Status = StatusError
	m.state.Error = err.Error()
	st := cloneState(m.state)
	m.mu.Unlock()
	m.notify(st)
	return st, err
}

func (m *Manager) fetchManifest(
	ctx context.Context,
	manifestURL string,
	pubKeys []ed25519.PublicKey,
	expectedChannel string,
	expectedPlatform string,
) (Manifest, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, manifestURL, nil)
	if err != nil {
		return Manifest{}, err
	}
	req.Header.Set("Cache-Control", "no-cache")
	resp, err := m.httpClient.Do(req)
	if err != nil {
		return Manifest{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return Manifest{}, fmt.Errorf("unexpected HTTP %s", resp.Status)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1024*1024))
	if err != nil {
		return Manifest{}, err
	}
	var manifest Manifest
	if err := json.Unmarshal(body, &manifest); err != nil {
		return Manifest{}, fmt.Errorf("parse manifest JSON: %w", err)
	}
	if err := VerifyManifestSignatureAny(manifest, pubKeys); err != nil {
		return Manifest{}, err
	}
	if manifest.Channel != expectedChannel {
		return Manifest{}, fmt.Errorf("manifest channel %q mismatch (want %q)", manifest.Channel, expectedChannel)
	}
	if manifest.Platform != expectedPlatform {
		return Manifest{}, fmt.Errorf("manifest platform %q mismatch (want %q)", manifest.Platform, expectedPlatform)
	}
	return manifest, nil
}

func (m *Manager) Download(ctx context.Context) (State, error) {
	pubKeys, err := m.resolvePublicKeys()
	if err != nil {
		return m.failDownload(err)
	}

	m.mu.Lock()
	if m.state.Latest == nil {
		m.mu.Unlock()
		return State{}, errors.New("no update manifest available; call Check first")
	}
	if m.state.Status == StatusDownloading || m.state.Status == StatusVerifying {
		st := cloneState(m.state)
		m.mu.Unlock()
		return st, nil
	}
	manifest := *m.state.Latest
	if err := VerifyManifestSignatureAny(manifest, pubKeys); err != nil {
		m.mu.Unlock()
		return m.failDownload(err)
	}
	if err := m.validateDownloadURLLocked(manifest.Package.URL); err != nil {
		m.mu.Unlock()
		return m.failDownload(err)
	}

	destPath := m.expectedPackagePath(manifest)
	if info, statErr := os.Stat(destPath); statErr == nil && info.Size() == manifest.Package.Size {
		if verifyFileHashes(destPath, manifest.Package.SHA512, manifest.Package.SHA256) == nil {
			m.state.DownloadedPath = destPath
			m.state.DownloadedBytes = manifest.Package.Size
			m.state.TotalBytes = manifest.Package.Size
			m.state.Progress = 100
			m.state.Status = StatusReady
			m.state.Error = ""
			st := cloneState(m.state)
			m.mu.Unlock()
			m.notify(st)
			return st, nil
		}
		_ = os.Remove(destPath)
	}

	dlCtx, cancel := context.WithCancel(ctx)
	m.downloadCancel = cancel
	m.state.Status = StatusDownloading
	m.state.Error = ""
	m.state.TotalBytes = manifest.Package.Size
	m.state.DownloadedBytes = 0
	m.state.Progress = 0
	startState := cloneState(m.state)
	m.mu.Unlock()
	m.notify(startState)

	err = m.downloadWithResume(dlCtx, manifest, destPath)

	m.mu.Lock()
	if m.downloadCancel != nil {
		m.downloadCancel = nil
	}
	cancel()

	if err != nil {
		if errors.Is(err, context.Canceled) {
			if m.state.Latest != nil {
				m.state.Status = StatusAvailable
			} else {
				m.state.Status = StatusIdle
			}
			m.state.DownloadedBytes = 0
			m.state.Progress = 0
			m.state.Error = ""
			st := cloneState(m.state)
			m.mu.Unlock()
			m.notify(st)
			return st, err
		}
		m.state.Status = StatusError
		m.state.Error = err.Error()
		st := cloneState(m.state)
		m.mu.Unlock()
		m.notify(st)
		return st, err
	}

	m.state.Status = StatusReady
	m.state.DownloadedPath = destPath
	m.state.DownloadedBytes = manifest.Package.Size
	m.state.TotalBytes = manifest.Package.Size
	m.state.Progress = 100
	m.state.Error = ""
	st := cloneState(m.state)
	m.mu.Unlock()
	m.notify(st)
	return st, nil
}

func (m *Manager) failDownload(err error) (State, error) {
	m.mu.Lock()
	m.state.Status = StatusError
	m.state.Error = err.Error()
	st := cloneState(m.state)
	m.mu.Unlock()
	m.notify(st)
	return st, err
}

func (m *Manager) downloadWithResume(ctx context.Context, manifest Manifest, destPath string) error {
	if err := m.validateDownloadURL(manifest.Package.URL); err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(destPath), 0o700); err != nil {
		return err
	}
	partPath := destPath + ".part"

	var existingSize int64
	if info, err := os.Stat(partPath); err == nil {
		if info.Size() > 0 && info.Size() < manifest.Package.Size {
			existingSize = info.Size()
		} else if info.Size() >= manifest.Package.Size {
			_ = os.Remove(partPath)
		}
	}

	dlClient := &http.Client{
		Transport: m.httpClient.Transport,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 10 {
				return errors.New("stopped after 10 redirects")
			}
			if len(via) > 0 && strings.EqualFold(via[len(via)-1].URL.Scheme, "https") && !strings.EqualFold(req.URL.Scheme, "https") {
				return fmt.Errorf("download redirect downgraded from https to %q", req.URL.Scheme)
			}
			if err := m.validateDownloadURL(req.URL.String()); err != nil {
				return fmt.Errorf("download redirect rejected: %w", err)
			}
			if m.httpClient.CheckRedirect != nil {
				return m.httpClient.CheckRedirect(req, via)
			}
			return nil
		},
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, manifest.Package.URL, nil)
	if err != nil {
		return err
	}
	if existingSize > 0 {
		req.Header.Set("Range", fmt.Sprintf("bytes=%d-", existingSize))
	}

	resp, err := dlClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	var f *os.File
	var written int64
	if existingSize > 0 && resp.StatusCode == http.StatusPartialContent {
		f, err = os.OpenFile(partPath, os.O_WRONLY|os.O_APPEND, 0o600)
		if err != nil {
			return err
		}
		written = existingSize
	} else {
		if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusPartialContent {
			return fmt.Errorf("download returned HTTP %s", resp.Status)
		}
		f, err = os.OpenFile(partPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
		if err != nil {
			return err
		}
		written = 0
	}

	total := manifest.Package.Size
	lastNotify := time.Now()
	lastPct := -1
	buf := make([]byte, 64*1024)

	for {
		n, readErr := resp.Body.Read(buf)
		if n > 0 {
			if _, wErr := f.Write(buf[:n]); wErr != nil {
				_ = f.Close()
				return wErr
			}
			written += int64(n)
			pct := 0
			if total > 0 {
				pct = int(written * 100 / total)
				if pct > 100 {
					pct = 100
				}
			}
			now := time.Now()
			if pct != lastPct || now.Sub(lastNotify) >= 250*time.Millisecond {
				lastPct = pct
				lastNotify = now
				m.mu.Lock()
				m.state.DownloadedBytes = written
				m.state.TotalBytes = total
				m.state.Progress = pct
				progressState := cloneState(m.state)
				m.mu.Unlock()
				m.notify(progressState)
			}
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			_ = f.Close()
			return readErr
		}
	}

	if err := f.Close(); err != nil {
		return err
	}

	m.mu.Lock()
	m.state.Status = StatusVerifying
	m.state.DownloadedBytes = written
	m.state.Progress = 100
	verifyingState := cloneState(m.state)
	m.mu.Unlock()
	m.notify(verifyingState)

	if written != manifest.Package.Size {
		_ = os.Remove(partPath)
		return fmt.Errorf("downloaded size mismatch: got %d want %d", written, manifest.Package.Size)
	}
	if err := verifyFileHashes(partPath, manifest.Package.SHA512, manifest.Package.SHA256); err != nil {
		_ = os.Remove(partPath)
		return err
	}
	if err := os.Rename(partPath, destPath); err != nil {
		return err
	}
	return nil
}

func (m *Manager) expectedPackagePath(manifest Manifest) string {
	safeName := filepath.Base(strings.TrimSpace(manifest.Package.Filename))
	safeChannel := NormalizeChannel(manifest.Channel)
	safeVer := strings.ReplaceAll(strings.TrimSpace(manifest.Version), "/", "_")
	if safeVer == "" {
		safeVer = "unknown"
	}
	shaPrefix := strings.ToLower(strings.TrimSpace(manifest.Package.SHA256))
	if len(shaPrefix) >= 8 {
		shaPrefix = shaPrefix[:8]
	} else {
		shaPrefix = "default"
	}
	return filepath.Join(m.opts.CacheDir, "updates", safeChannel, safeVer, shaPrefix, safeName)
}

func (m *Manager) persistLocked() {
	p := persistedState{
		Cohort:         m.cohort,
		Channel:        m.state.Channel,
		IgnoredVersion: m.state.IgnoredVersion,
		LastCheckedAt:  m.state.LastCheckedAt,
	}
	_ = savePersistedState(m.stateFile, p)
}

func (m *Manager) notify(st State) {
	if m.opts.OnStateChanged != nil {
		m.opts.OnStateChanged(st)
	}
}

func verifyFileHashes(path, expectedSHA512, expectedSHA256 string) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()

	h512 := sha512.New()
	h256 := sha256.New()
	if _, err := io.Copy(io.MultiWriter(h512, h256), f); err != nil {
		return err
	}

	actual512 := hex.EncodeToString(h512.Sum(nil))
	if !strings.EqualFold(actual512, strings.TrimSpace(expectedSHA512)) {
		return fmt.Errorf("sha512 mismatch: got %s want %s", actual512, expectedSHA512)
	}
	actual256 := hex.EncodeToString(h256.Sum(nil))
	if !strings.EqualFold(actual256, strings.TrimSpace(expectedSHA256)) {
		return fmt.Errorf("sha256 mismatch: got %s want %s", actual256, expectedSHA256)
	}
	return nil
}

func loadPersistedState(path string) (persistedState, bool) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return persistedState{}, false
	}
	var st persistedState
	if err := json.Unmarshal(raw, &st); err != nil {
		return persistedState{}, false
	}
	if st.Cohort < 0 || st.Cohort >= 100 {
		st.Cohort = randomCohort()
	}
	return st, true
}

func savePersistedState(path string, st persistedState) error {
	data, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func randomCohort() int {
	n, err := rand.Int(rand.Reader, big.NewInt(100))
	if err != nil {
		return 0
	}
	return int(n.Int64())
}

func cloneState(st State) State {
	cp := st
	if st.Latest != nil {
		m := *st.Latest
		cp.Latest = &m
	}
	return cp
}
