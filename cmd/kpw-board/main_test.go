package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func newTestApp(t *testing.T) *app {
	t.Helper()
	temporary := t.TempDir()
	fbink := filepath.Join(temporary, "fbink")
	if err := os.WriteFile(fbink, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	a := newApp(config{
		token:           "secret",
		stateFile:       filepath.Join(temporary, "state", "board.json"),
		legacyStateFile: filepath.Join(temporary, "state", "message.txt"),
		fbinkPath:       fbink,
		startDelay:      time.Millisecond,
	})
	if err := a.loadState(); err != nil {
		t.Fatal(err)
	}
	return a
}

func TestMissingTokenDoesNotExposeAPI(t *testing.T) {
	a := newTestApp(t)
	a.cfg.token = ""
	response := httptest.NewRecorder()
	a.auth(a.handleState)(response, httptest.NewRequest(http.MethodGet, "/api/v1/state", nil))
	if response.Code != http.StatusUnauthorized {
		t.Fatalf("unexpected status with no configured token: %d", response.Code)
	}
}

func TestMessageRequiresTokenAndPersistsQueue(t *testing.T) {
	a := newTestApp(t)
	handler := a.auth(a.handleMessage)

	unauthorized := httptest.NewRequest(http.MethodPost, "/api/v1/message", strings.NewReader(`{"text":"hello"}`))
	unauthorized.Header.Set("Content-Type", "application/json")
	unauthorizedResponse := httptest.NewRecorder()
	handler(unauthorizedResponse, unauthorized)
	if unauthorizedResponse.Code != http.StatusUnauthorized {
		t.Fatalf("unauthorized status = %d", unauthorizedResponse.Code)
	}

	request := httptest.NewRequest(http.MethodPost, "/api/v1/message", strings.NewReader(`{"text":"今晚记得关窗","priority":1}`))
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Authorization", "Bearer secret")
	response := httptest.NewRecorder()
	handler(response, request)
	if response.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", response.Code, response.Body.String())
	}

	data, err := os.ReadFile(a.cfg.stateFile)
	if err != nil {
		t.Fatal(err)
	}
	var saved boardState
	if err := json.Unmarshal(data, &saved); err != nil {
		t.Fatal(err)
	}
	if len(saved.Memos) != 1 || saved.Memos[0].Text != "今晚记得关窗" || saved.Memos[0].Priority != 1 {
		t.Fatalf("saved memos = %#v", saved.Memos)
	}
	if saved.ActiveMemoID != saved.Memos[0].ID {
		t.Fatalf("active memo = %q", saved.ActiveMemoID)
	}
}

func TestScheduledMemoActivatesWhenDue(t *testing.T) {
	a := newTestApp(t)
	now := time.Date(2026, 8, 30, 8, 0, 0, 0, time.UTC)
	remindAt := now.Add(time.Minute)
	created, err := a.addMemo(messageRequest{Text: "一分钟后出现", RemindAt: &remindAt}, now)
	if err != nil {
		t.Fatal(err)
	}
	if a.snapshot().ActiveMemoID != "" {
		t.Fatal("future memo became active too early")
	}
	if !a.schedulerStep(remindAt.Add(time.Second)) {
		t.Fatal("scheduler did not report a due memo")
	}
	if a.snapshot().ActiveMemoID != created.ID {
		t.Fatalf("active = %q, want %q", a.snapshot().ActiveMemoID, created.ID)
	}
}

func TestMemoRotationUsesPriorityOrder(t *testing.T) {
	a := newTestApp(t)
	now := time.Date(2026, 8, 30, 8, 0, 0, 0, time.UTC)
	normal, err := a.addMemo(messageRequest{Text: "普通"}, now)
	if err != nil {
		t.Fatal(err)
	}
	urgent, err := a.addMemo(messageRequest{Text: "紧急", Priority: 2}, now.Add(time.Second))
	if err != nil {
		t.Fatal(err)
	}
	if a.snapshot().ActiveMemoID != urgent.ID {
		t.Fatal("new urgent memo should take the screen")
	}
	a.advanceMemo(now.Add(2 * time.Second))
	if a.snapshot().ActiveMemoID != normal.ID {
		t.Fatalf("next memo = %q, want %q", a.snapshot().ActiveMemoID, normal.ID)
	}
}

func TestScheduledFocusRuleUsesConfiguredWindow(t *testing.T) {
	location := time.FixedZone("CST", 8*60*60)
	state := boardState{Config: boardConfig{
		FocusRules: []focusRule{
			{ID: "morning", Text: "早上好", Start: "07:00", End: "08:30", Enabled: true},
			{ID: "evening", Text: "今天辛苦了", Start: "18:30", End: "19:30", Enabled: true},
		},
	}}

	morning := selectFocus(state, time.Date(2026, 8, 31, 7, 15, 0, 0, location))
	if morning == nil || morning.Text != "早上好" || morning.Source != "schedule" {
		t.Fatalf("morning focus = %#v", morning)
	}
	evening := selectFocus(state, time.Date(2026, 8, 31, 18, 45, 0, 0, location))
	if evening == nil || evening.Text != "今天辛苦了" {
		t.Fatalf("evening focus = %#v", evening)
	}
	if focus := selectFocus(state, time.Date(2026, 8, 31, 12, 0, 0, 0, location)); focus != nil {
		t.Fatalf("midday focus = %#v, want nil", focus)
	}
}

func TestImportantMemoOverridesScheduleAndUrgentIsInverted(t *testing.T) {
	location := time.FixedZone("CST", 8*60*60)
	now := time.Date(2026, 8, 31, 7, 15, 0, 0, location)
	state := boardState{
		Config: boardConfig{FocusRules: []focusRule{{ID: "morning", Text: "早上好", Start: "07:00", End: "08:30", Enabled: true}}},
		Memos:  []memo{{ID: "milk", Text: "记得带伞", Priority: 1, CreatedAt: now}},
	}
	focus := selectFocus(state, now)
	if focus == nil || focus.Text != "记得带伞" || focus.Source != "important_memo" || focus.Detail != "早上好" {
		t.Fatalf("important focus = %#v", focus)
	}

	state.Memos = append(state.Memos, memo{ID: "urgent", Text: "出门前关火", Priority: 2, CreatedAt: now.Add(time.Second)})
	focus = selectFocus(state, now.Add(time.Second))
	if focus == nil || focus.Source != "urgent_memo" || !focus.Inverted || focus.Text != "出门前关火" {
		t.Fatalf("urgent focus = %#v", focus)
	}
}

func TestRainAdviceIsCombinedWithScheduledFocus(t *testing.T) {
	location := time.FixedZone("CST", 8*60*60)
	now := time.Date(2026, 8, 31, 7, 15, 0, 0, location)
	state := boardState{
		Config: boardConfig{
			WeatherEnabled: true,
			FocusRules:     []focusRule{{ID: "morning", Text: "早上好", Start: "07:00", End: "08:30", Enabled: true}},
		},
		Weather: weatherSnapshot{
			UpdatedAt: now,
			Hours:     []forecastHour{{Precipitation: 20}, {WeatherCode: 61, Precipitation: 70}},
		},
	}
	focus := selectFocus(state, now)
	if focus == nil || focus.Text != "早上好" || !strings.Contains(focus.Detail, "70%") || !strings.Contains(focus.Detail, "带伞") {
		t.Fatalf("rain focus = %#v", focus)
	}
}

func TestValidateFocusRules(t *testing.T) {
	rules, err := validateFocusRules([]focusRule{{Text: "夜间提醒", Start: "23:30", End: "00:30", Enabled: true}})
	if err != nil {
		t.Fatal(err)
	}
	if rules[0].ID != "rule-1" {
		t.Fatalf("generated id = %q", rules[0].ID)
	}
	if _, err := validateFocusRules([]focusRule{{Text: "坏规则", Start: "07:00", End: "07:00", Enabled: true}}); err == nil {
		t.Fatal("equal start and end should be rejected")
	}
}

func TestNormalizeBoardConfigRenamesLegacyDefault(t *testing.T) {
	config := boardConfig{Title: "TITO / BOARD"}
	normalizeBoardConfig(&config)
	if config.Title != "Tito KPW Board" {
		t.Fatalf("normalized title = %q", config.Title)
	}
}

func TestMemoDisplayTimeUsesBoardTimezoneAndRelativeDate(t *testing.T) {
	location := time.FixedZone("CST", 8*60*60)
	originalLocal := time.Local
	time.Local = location
	t.Cleanup(func() { time.Local = originalLocal })
	now := time.Date(2026, 9, 1, 10, 58, 0, 0, location)
	created := time.Date(2026, 8, 31, 15, 8, 0, 0, time.UTC)
	item := memo{CreatedAt: created}
	if got := memoDisplayTime(item, now, "Asia/Shanghai"); got != "昨天 23:08" {
		t.Fatalf("display time = %q", got)
	}
	item.CreatedAt = time.Date(2026, 9, 1, 0, 15, 0, 0, location)
	if got := memoDisplayTime(item, now, "Asia/Shanghai"); got != "00:15" {
		t.Fatalf("same-day display time = %q", got)
	}
	item.CreatedAt = created
	if got := memoDisplayTime(item, now, ""); got != "昨天 23:08" {
		t.Fatalf("local fallback display time = %q", got)
	}
}

func TestWeatherCacheIsNeverFreshAcrossLocalDay(t *testing.T) {
	location := time.FixedZone("CST", 8*60*60)
	now := time.Date(2026, 9, 1, 0, 5, 0, 0, location)
	state := boardState{
		Config: boardConfig{Timezone: "Asia/Shanghai"},
		Weather: weatherSnapshot{
			CheckedAt: now.Add(-10 * time.Minute),
			Days:      []forecastDay{{Date: "2026-08-31"}},
			Hours:     []forecastHour{{Time: "2026-09-01T17:00"}},
		},
	}
	if weatherCacheFresh(state, now, 30*time.Minute) {
		t.Fatal("previous-day weather cache reported fresh")
	}
	state.Weather.Days[0].Date = "2026-09-01"
	if !weatherCacheFresh(state, now, 30*time.Minute) {
		t.Fatal("current weather cache reported stale")
	}
}

func TestCloudConfigWithoutLocationKeepsLocalWeather(t *testing.T) {
	current := boardConfig{
		LocationName: "武汉 · 湖北", Latitude: 30.59, Longitude: 114.30,
		Timezone: "Asia/Shanghai", WeatherEnabled: true,
	}
	incoming := boardConfig{Title: "Tito KPW Board", WeatherRefreshMinutes: 30}
	merged := mergeCloudConfig(current, incoming)
	if merged.LocationName != current.LocationName || merged.Latitude != current.Latitude ||
		merged.Longitude != current.Longitude || merged.Timezone != current.Timezone || !merged.WeatherEnabled {
		t.Fatalf("merged config = %#v", merged)
	}
}

func TestBuildDisplayContainsWeatherMemoAndPanelURL(t *testing.T) {
	now := time.Date(2026, 8, 30, 9, 5, 0, 0, time.FixedZone("SGT", 8*60*60))
	state := boardState{
		Config:       boardConfig{Title: "Tito KPW Board", LocationName: "新加坡", WeatherEnabled: true, RotationMinutes: 5},
		Memos:        []memo{{ID: "one", Text: "下午提交报销", Priority: 1, CreatedAt: now}},
		ActiveMemoID: "one",
		Weather: weatherSnapshot{
			Temperature: 29.4, ApparentTemperature: 33.1, WeatherCode: 2, UpdatedAt: now,
			Days: []forecastDay{{TemperatureMin: 26, TemperatureMax: 31, PrecipitationMax: 60}, {TemperatureMin: 25, TemperatureMax: 30, WeatherCode: 80, PrecipitationMax: 70}},
		},
	}
	display := buildDisplay(state, now, "192.0.2.20", "40")
	for _, expected := range []string{"新加坡", "29°C", "下午提交报销", "[重要]", "http://192.0.2.20:8787", "电量 40%"} {
		if !strings.Contains(display, expected) {
			t.Fatalf("display missing %q:\n%s", expected, display)
		}
	}
}

func TestFetchWeather(t *testing.T) {
	a := newTestApp(t)
	a.cfg.weatherURL = "https://weather.test/v1/forecast"
	a.client = &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		if r.URL.Query().Get("forecast_days") != "5" {
			t.Fatalf("forecast_days = %q", r.URL.Query().Get("forecast_days"))
		}
		if r.URL.Query().Get("forecast_hours") != "24" {
			t.Fatalf("forecast_hours = %q", r.URL.Query().Get("forecast_hours"))
		}
		if !strings.Contains(r.URL.Query().Get("hourly"), "precipitation_probability") {
			t.Fatalf("hourly = %q", r.URL.Query().Get("hourly"))
		}
		body := `{
          "current":{"temperature_2m":28.5,"apparent_temperature":31.2,"weather_code":2},
		  "hourly":{"time":["2026-08-30T09:00","2026-08-30T10:00"],"temperature_2m":[28.5,29.1],"weather_code":[2,61],"precipitation_probability":[20,60]},
          "daily":{"time":["2026-08-30","2026-08-31"],"weather_code":[2,80],"temperature_2m_max":[31,30],"temperature_2m_min":[26,25],"precipitation_probability_max":[50,70]}
		}`
		return &http.Response{
			StatusCode: http.StatusOK,
			Header:     make(http.Header),
			Body:       io.NopCloser(strings.NewReader(body)),
			Request:    r,
		}, nil
	})}
	weather, err := a.fetchWeather(context.Background(), boardConfig{Latitude: 1.35, Longitude: 103.82})
	if err != nil {
		t.Fatal(err)
	}
	if weather.Temperature != 28.5 || len(weather.Hours) != 2 || weather.Hours[1].Precipitation != 60 || len(weather.Days) != 2 || weather.Days[1].WeatherCode != 80 {
		t.Fatalf("weather = %#v", weather)
	}
}

func TestHeadlessRenderSkipsFBInk(t *testing.T) {
	a := newTestApp(t)
	a.cfg.headless = true
	a.cfg.fbinkPath = filepath.Join(t.TempDir(), "missing-fbink")
	if err := a.renderCurrent(context.Background()); err != nil {
		t.Fatalf("headless render = %v", err)
	}
}

func TestCloudSyncAppliesEventsAndAcknowledges(t *testing.T) {
	var acknowledged int64
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer device-secret" {
			http.Error(w, `{"error":"unauthorized"}`, http.StatusUnauthorized)
			return
		}
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/device/sync":
			after := r.URL.Query().Get("after")
			w.Header().Set("Content-Type", "application/json")
			if after == "0" {
				_, _ = io.WriteString(w, `{
                  "ok":true,"revision":2,"next_cursor":2,"has_more":false,
                  "server_time":"2026-08-31T08:00:00Z",
                  "events":[
                    {"id":1,"kind":"memo.upsert","created_at":"2026-08-31T08:00:00Z","payload":{"memo":{"id":"cloud-milk","text":"记得喝鲜牛奶","priority":1,"remind_at":null,"expires_at":null,"created_at":"2026-08-31T08:00:00Z"}}},
                    {"id":2,"kind":"config.replace","created_at":"2026-08-31T08:00:01Z","payload":{"config":{"title":"TITO CLOUD","rotation_minutes":9,"weather_refresh_minutes":30,"weather_enabled":false,"focus_rules":[{"id":"morning","text":"早早～","start":"07:00","end":"08:30","enabled":true}]}}}
                  ]
                }`)
				return
			}
			_, _ = io.WriteString(w, `{"ok":true,"revision":2,"next_cursor":2,"has_more":false,"events":[],"server_time":"2026-08-31T08:01:00Z"}`)
		case r.Method == http.MethodPost && r.URL.Path == "/api/v1/device/ack":
			var body struct {
				Cursor int64 `json:"cursor"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			acknowledged = body.Cursor
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"ok":true}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	a := newTestApp(t)
	a.cfg.cloudURL = server.URL
	a.cfg.cloudToken = "device-secret"
	a.cfg.cloudDeviceID = "kpw2-test"
	a.cfg.cloudInterval = 30 * time.Minute

	changed, err := a.syncCloud(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if !changed {
		t.Fatal("first cloud sync did not report a change")
	}
	state := a.snapshot()
	if state.Cloud.Cursor != 2 || acknowledged != 2 {
		t.Fatalf("cursor = %d, acknowledged = %d", state.Cloud.Cursor, acknowledged)
	}
	if len(state.Memos) != 1 || state.Memos[0].ID != "cloud-milk" || state.Memos[0].Text != "记得喝鲜牛奶" {
		t.Fatalf("memos = %#v", state.Memos)
	}
	if state.Config.Title != "TITO CLOUD" || state.Config.RotationMinutes != 9 {
		t.Fatalf("config = %#v", state.Config)
	}
	if state.Cloud.LastSuccess.IsZero() || state.Cloud.LastError != "" {
		t.Fatalf("cloud state = %#v", state.Cloud)
	}

	changed, err = a.syncCloud(context.Background())
	if err != nil || changed {
		t.Fatalf("second sync: changed=%v err=%v", changed, err)
	}
}

func TestCloudSyncIfDueSkipsDuplicateMaintenanceRequest(t *testing.T) {
	requests := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/device/sync":
			requests++
			_, _ = io.WriteString(w, `{"ok":true,"revision":0,"next_cursor":0,"has_more":false,"events":[],"server_time":"2026-09-03T14:00:00Z"}`)
		case r.Method == http.MethodPost && r.URL.Path == "/api/v1/device/ack":
			_, _ = io.WriteString(w, `{"ok":true}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	a := newTestApp(t)
	a.cfg.cloudURL = server.URL
	a.cfg.cloudToken = "device-secret"
	a.cfg.cloudDeviceID = "kpw2-test"
	a.cfg.cloudInterval = 30 * time.Minute

	_, performed, err := a.syncCloudIfDue(context.Background(), time.Now())
	if err != nil || !performed {
		t.Fatalf("first maintenance sync: performed=%v err=%v", performed, err)
	}
	_, performed, err = a.syncCloudIfDue(context.Background(), time.Now())
	if err != nil || performed {
		t.Fatalf("duplicate maintenance sync: performed=%v err=%v", performed, err)
	}
	if requests != 1 {
		t.Fatalf("cloud pull requests = %d, want 1", requests)
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (function roundTripFunc) RoundTrip(request *http.Request) (*http.Response, error) {
	return function(request)
}

func TestPlainTextMessageCompatibility(t *testing.T) {
	request := httptest.NewRequest(http.MethodPost, "/api/v1/message", strings.NewReader("simple push"))
	response := httptest.NewRecorder()
	var message messageRequest
	if err := decodeRequest(response, request, &message); err != nil {
		t.Fatal(err)
	}
	if message.Text != "simple push" {
		t.Fatalf("text = %q", message.Text)
	}
}
