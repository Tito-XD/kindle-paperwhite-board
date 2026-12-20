package main

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"html/template"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const (
	version        = "0.6.2"
	maxRequestSize = 64 << 10
)

type config struct {
	addr            string
	token           string
	stateFile       string
	legacyStateFile string
	pidFile         string
	fbinkPath       string
	fontPath        string
	weatherURL      string
	geocodingURL    string
	cloudURL        string
	cloudToken      string
	cloudDeviceID   string
	cloudInterval   time.Duration
	startDelay      time.Duration
	headless        bool
}

type app struct {
	cfg        config
	client     *http.Client
	stateMu    sync.RWMutex
	state      boardState
	renderMu   sync.Mutex
	cloudMu    sync.Mutex
	nextRotate time.Time
	nextCloud  time.Time
}

func main() {
	cfg := loadConfig()
	if cfg.token == "" {
		log.Fatal("KPW_BOARD_TOKEN is required")
	}
	a := newApp(cfg)
	if err := a.loadState(); err != nil {
		log.Printf("state: %v", err)
	}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /", a.handleIndex)
	mux.HandleFunc("GET /health", a.handleHealth)
	mux.HandleFunc("GET /api/v1/state", a.auth(a.handleState))
	mux.HandleFunc("POST /api/v1/message", a.auth(a.handleMessage))
	mux.HandleFunc("DELETE /api/v1/memos/{id}", a.auth(a.handleDeleteMemo))
	mux.HandleFunc("POST /api/v1/next", a.auth(a.handleNext))
	mux.HandleFunc("POST /api/v1/clear", a.auth(a.handleClear))
	mux.HandleFunc("POST /api/v1/config", a.auth(a.handleConfig))
	mux.HandleFunc("POST /api/v1/weather/location", a.auth(a.handleLocation))
	mux.HandleFunc("POST /api/v1/weather/refresh", a.auth(a.handleWeatherRefresh))
	mux.HandleFunc("POST /api/v1/cloud/sync", a.auth(a.handleCloudSync))
	mux.HandleFunc("POST /api/v1/maintenance", a.auth(a.handleMaintenance))
	mux.HandleFunc("POST /api/v1/home", a.auth(a.handleHome))

	server := &http.Server{
		Addr:              cfg.addr,
		Handler:           requestLog(mux),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       15 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	go a.runScheduler(context.Background())
	log.Printf("kpw-board %s listening on %s", version, cfg.addr)
	log.Fatal(server.ListenAndServe())
}

func newApp(cfg config) *app {
	return &app{
		cfg: cfg,
		client: &http.Client{
			Timeout: 20 * time.Second,
		},
		state: boardState{Config: defaultBoardConfig()},
	}
}

func loadConfig() config {
	delay := 4 * time.Second
	if raw := os.Getenv("KPW_BOARD_START_DELAY"); raw != "" {
		if parsed, err := time.ParseDuration(raw); err == nil {
			delay = parsed
		}
	}
	cloudInterval := 30 * time.Minute
	if raw := os.Getenv("KPW_BOARD_CLOUD_INTERVAL"); raw != "" {
		if parsed, err := time.ParseDuration(raw); err == nil && parsed >= time.Minute {
			cloudInterval = parsed
		}
	}
	return config{
		addr:            envOr("KPW_BOARD_ADDR", "0.0.0.0:8787"),
		token:           strings.TrimSpace(os.Getenv("KPW_BOARD_TOKEN")),
		stateFile:       envOr("KPW_BOARD_STATE", "/mnt/us/kpw-board/state/board.json"),
		legacyStateFile: envOr("KPW_BOARD_LEGACY_STATE", "/mnt/us/kpw-board/state/message.txt"),
		pidFile:         envOr("KPW_BOARD_PID", "/mnt/us/kpw-board/kpw-board.pid"),
		fbinkPath:       envOr("KPW_BOARD_FBINK", "/mnt/us/libkh/bin/fbink"),
		fontPath:        findFont(os.Getenv("KPW_BOARD_FONT")),
		weatherURL:      envOr("KPW_BOARD_WEATHER_URL", "https://api.open-meteo.com/v1/forecast"),
		geocodingURL:    envOr("KPW_BOARD_GEOCODING_URL", "https://geocoding-api.open-meteo.com/v1/search"),
		cloudURL:        strings.TrimRight(os.Getenv("KPW_BOARD_CLOUD_URL"), "/"),
		cloudToken:      os.Getenv("KPW_BOARD_CLOUD_TOKEN"),
		cloudDeviceID:   envOr("KPW_BOARD_CLOUD_DEVICE_ID", "kpw2"),
		cloudInterval:   cloudInterval,
		startDelay:      delay,
		headless:        envTruthy("KPW_BOARD_HEADLESS"),
	}
}

func envTruthy(name string) bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv(name))) {
	case "1", "true", "yes", "on":
		return true
	default:
		return false
	}
}

func envOr(name, fallback string) string {
	if value := os.Getenv(name); value != "" {
		return value
	}
	return fallback
}

func findFont(preferred string) string {
	candidates := []string{
		preferred,
		"/mnt/us/koreader/fonts/noto/NotoSansCJKsc-Regular.otf",
		"/usr/java/lib/fonts/DroidSansFallback.ttf",
		"/usr/java/lib/fonts/DroidSansFallbackFull.ttf",
		"/usr/java/lib/fonts/Hei.ttf",
		"/usr/java/lib/fonts/Caecilia_LT_65_Medium.ttf",
	}
	for _, candidate := range candidates {
		if candidate == "" {
			continue
		}
		if info, err := os.Stat(candidate); err == nil && !info.IsDir() {
			return candidate
		}
	}
	return ""
}

func lanIPv4() string {
	if wifi, err := net.InterfaceByName("wlan0"); err == nil {
		if ip := interfaceIPv4(wifi); ip != "" {
			return ip
		}
	}
	interfaces, err := net.Interfaces()
	if err != nil {
		return ""
	}
	for i := range interfaces {
		if interfaces[i].Flags&net.FlagLoopback != 0 || interfaces[i].Flags&net.FlagUp == 0 {
			continue
		}
		if ip := interfaceIPv4(&interfaces[i]); ip != "" {
			return ip
		}
	}
	return ""
}

func interfaceIPv4(networkInterface *net.Interface) string {
	addresses, err := networkInterface.Addrs()
	if err != nil {
		return ""
	}
	for _, address := range addresses {
		var ip net.IP
		switch value := address.(type) {
		case *net.IPNet:
			ip = value.IP
		case *net.IPAddr:
			ip = value.IP
		}
		if ip != nil && !ip.IsLoopback() && ip.To4() != nil {
			return ip.String()
		}
	}
	return ""
}

func (a *app) auth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		provided := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		if provided == "" {
			provided = r.Header.Get("X-KPW-Token")
		}
		if a.cfg.token == "" || subtle.ConstantTimeCompare([]byte(provided), []byte(a.cfg.token)) != 1 {
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
			return
		}
		next(w, r)
	}
}

func (a *app) handleIndex(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	if err := pageTemplate.Execute(w, map[string]string{"Version": version}); err != nil {
		log.Printf("template: %v", err)
	}
}

func (a *app) handleHealth(w http.ResponseWriter, _ *http.Request) {
	snapshot := a.snapshot()
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":              true,
		"version":         version,
		"memo_count":      len(snapshot.Memos),
		"weather_updated": snapshot.Weather.UpdatedAt,
	})
}

func (a *app) handleState(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, a.publicState())
}

func (a *app) handleMessage(w http.ResponseWriter, r *http.Request) {
	var request messageRequest
	if err := decodeRequest(w, r, &request); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	memo, err := a.addMemo(request, time.Now())
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	if err := a.renderCurrent(r.Context()); err != nil {
		log.Printf("render message: %v", err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error(), "memo": memo})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "memo": memo, "state": a.publicState()})
}

func (a *app) handleDeleteMemo(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "memo id is required"})
		return
	}
	if !a.deleteMemo(id, time.Now()) {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "memo not found"})
		return
	}
	if err := a.renderCurrent(r.Context()); err != nil {
		log.Printf("render delete: %v", err)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "state": a.publicState()})
}

func (a *app) handleNext(w http.ResponseWriter, r *http.Request) {
	a.advanceMemo(time.Now())
	if err := a.renderCurrent(r.Context()); err != nil {
		log.Printf("render next: %v", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "state": a.publicState()})
}

func (a *app) handleClear(w http.ResponseWriter, r *http.Request) {
	if err := a.clearMemos(); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	if err := a.renderCurrent(r.Context()); err != nil {
		log.Printf("render clear: %v", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "state": a.publicState()})
}

func (a *app) handleConfig(w http.ResponseWriter, r *http.Request) {
	var request configRequest
	if err := decodeRequest(w, r, &request); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	if err := a.updateConfig(request); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	if err := a.renderCurrent(r.Context()); err != nil {
		log.Printf("render config: %v", err)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "state": a.publicState()})
}

func (a *app) handleLocation(w http.ResponseWriter, r *http.Request) {
	var request locationRequest
	if err := decodeRequest(w, r, &request); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	request.Query = strings.TrimSpace(request.Query)
	if len([]rune(request.Query)) < 2 {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "请输入至少两个字的城市名"})
		return
	}
	location, err := a.lookupLocation(r.Context(), request.Query)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": err.Error()})
		return
	}
	if err := a.setLocation(location); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	if err := a.refreshWeather(r.Context(), true); err != nil {
		log.Printf("weather after location: %v", err)
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error(), "location": location, "state": a.publicState()})
		return
	}
	if err := a.renderCurrent(r.Context()); err != nil {
		log.Printf("render location: %v", err)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "location": location, "state": a.publicState()})
}

func (a *app) handleWeatherRefresh(w http.ResponseWriter, r *http.Request) {
	if err := a.refreshWeather(r.Context(), true); err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": err.Error()})
		return
	}
	if err := a.renderCurrent(r.Context()); err != nil {
		log.Printf("render weather: %v", err)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "state": a.publicState()})
}

func (a *app) handleHome(w http.ResponseWriter, _ *http.Request) {
	if a.cfg.headless {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":      true,
			"message": "headless service remains active; leave the dashboard from KOReader",
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "message": "returning to Kindle home"})
	if flusher, ok := w.(http.Flusher); ok {
		flusher.Flush()
	}
	go a.returnToKindleHome()
}

func decodeRequest(w http.ResponseWriter, r *http.Request, target any) error {
	r.Body = http.MaxBytesReader(w, r.Body, maxRequestSize)
	contentType := strings.ToLower(r.Header.Get("Content-Type"))
	if strings.Contains(contentType, "application/json") {
		decoder := json.NewDecoder(r.Body)
		decoder.DisallowUnknownFields()
		if err := decoder.Decode(target); err != nil {
			return fmt.Errorf("invalid JSON: %w", err)
		}
		return nil
	}
	if message, ok := target.(*messageRequest); ok {
		if strings.Contains(contentType, "application/x-www-form-urlencoded") {
			if err := r.ParseForm(); err != nil {
				return fmt.Errorf("invalid form: %w", err)
			}
			message.Text = r.FormValue("text")
			return nil
		}
		body, err := io.ReadAll(r.Body)
		if err != nil {
			return fmt.Errorf("read body: %w", err)
		}
		message.Text = string(body)
		return nil
	}
	return errors.New("Content-Type must be application/json")
}

func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	if err := json.NewEncoder(w).Encode(value); err != nil {
		log.Printf("JSON response: %v", err)
	}
}

func requestLog(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		log.Printf("%s %s from %s", r.Method, r.URL.Path, r.RemoteAddr)
		next.ServeHTTP(w, r)
	})
}

func writeFileAtomic(filename string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(filename), 0o755); err != nil {
		return fmt.Errorf("create state directory: %w", err)
	}
	temporary := filename + ".tmp"
	if err := os.WriteFile(temporary, data, 0o600); err != nil {
		return fmt.Errorf("write state: %w", err)
	}
	if err := os.Rename(temporary, filename); err != nil {
		return fmt.Errorf("commit state: %w", err)
	}
	return nil
}

var pageTemplate = template.Must(template.New("index").Parse(pageHTML))
