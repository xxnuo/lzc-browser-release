package updater

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"sync"
	"time"
)

const UpdaterTokenHeader = "X-Lzc-Updater-Token"

type ServerOptions struct {
	ListenAddr string
	AuthToken  string
	Manager    *Manager
}

type Server struct {
	listener  net.Listener
	httpSrv   *http.Server
	manager   *Manager
	authToken string
	closeOnce sync.Once
}

func StartServer(opts ServerOptions) (*Server, error) {
	if opts.Manager == nil {
		return nil, errors.New("updater manager is required")
	}
	addr := opts.ListenAddr
	if addr == "" {
		addr = "127.0.0.1:0"
	}
	token := opts.AuthToken
	if token == "" {
		b := make([]byte, 32)
		if _, err := rand.Read(b); err != nil {
			return nil, fmt.Errorf("generate updater auth token: %w", err)
		}
		token = hex.EncodeToString(b)
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return nil, fmt.Errorf("listen updater server %s: %w", addr, err)
	}

	s := &Server{
		listener:  ln,
		manager:   opts.Manager,
		authToken: token,
	}
	s.httpSrv = &http.Server{
		Handler:           s,
		ReadHeaderTimeout: 15 * time.Second,
	}
	go func() {
		_ = s.httpSrv.Serve(ln)
	}()
	return s, nil
}

func (s *Server) BaseURL() string {
	return "http://" + s.listener.Addr().String() + "/updater"
}

func (s *Server) AuthToken() string {
	return s.authToken
}

func (s *Server) Close() error {
	var err error
	s.closeOnce.Do(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		err = s.httpSrv.Shutdown(ctx)
		_ = s.listener.Close()
	})
	return err
}

func (s *Server) requireAuth(w http.ResponseWriter, r *http.Request) bool {
	got := r.Header.Get(UpdaterTokenHeader)
	if len(got) != len(s.authToken) || subtle.ConstantTimeCompare([]byte(got), []byte(s.authToken)) != 1 {
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
		return false
	}
	return true
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	switch {
	case r.URL.Path == "/updater/status" && r.Method == http.MethodGet:
		writeJSON(w, http.StatusOK, s.manager.State())
	case r.URL.Path == "/updater/check" && r.Method == http.MethodPost:
		var body struct {
			Manual bool `json:"manual"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		st, err := s.manager.Check(r.Context(), body.Manual)
		if err != nil {
			writeJSON(w, http.StatusOK, st)
			return
		}
		writeJSON(w, http.StatusOK, st)
	case r.URL.Path == "/updater/download" && r.Method == http.MethodPost:
		go func() {
			_, _ = s.manager.Download(context.Background())
		}()
		writeJSON(w, http.StatusAccepted, s.manager.State())
	case r.URL.Path == "/updater/cancel" && r.Method == http.MethodPost:
		writeJSON(w, http.StatusOK, s.manager.Cancel())
	case r.URL.Path == "/updater/ignore" && r.Method == http.MethodPost:
		var body struct {
			Version string `json:"version"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		st, err := s.manager.IgnoreVersion(body.Version)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, st)
	case r.URL.Path == "/updater/set-channel" && r.Method == http.MethodPost:
		var body struct {
			Channel string `json:"channel"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		st, err := s.manager.SetChannel(body.Channel)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, st)
	default:
		http.NotFound(w, r)
	}
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}
