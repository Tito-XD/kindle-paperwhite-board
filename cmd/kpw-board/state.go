package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

type boardConfig struct {
	Title                 string      `json:"title"`
	LocationName          string      `json:"location_name,omitempty"`
	Latitude              float64     `json:"latitude,omitempty"`
	Longitude             float64     `json:"longitude,omitempty"`
	Timezone              string      `json:"timezone,omitempty"`
	WeatherEnabled        bool        `json:"weather_enabled"`
	RotationMinutes       int         `json:"rotation_minutes"`
	WeatherRefreshMinutes int         `json:"weather_refresh_minutes"`
	FocusRules            []focusRule `json:"focus_rules"`
}

type focusRule struct {
	ID      string `json:"id"`
	Text    string `json:"text"`
	Start   string `json:"start"`
	End     string `json:"end"`
	Enabled bool   `json:"enabled"`
}

type focusPresentation struct {
	Key      string `json:"key"`
	Text     string `json:"text"`
	Detail   string `json:"detail,omitempty"`
	Source   string `json:"source"`
	RuleID   string `json:"rule_id,omitempty"`
	Inverted bool   `json:"inverted,omitempty"`
}

type memo struct {
	ID          string     `json:"id"`
	Text        string     `json:"text"`
	Priority    int        `json:"priority"`
	CreatedAt   time.Time  `json:"created_at"`
	StartsAt    *time.Time `json:"starts_at,omitempty"`
	ExpiresAt   *time.Time `json:"expires_at,omitempty"`
	ActivatedAt *time.Time `json:"activated_at,omitempty"`
	DisplayTime string     `json:"display_time,omitempty"`
}

type forecastDay struct {
	Date             string  `json:"date"`
	WeatherCode      int     `json:"weather_code"`
	TemperatureMax   float64 `json:"temperature_max"`
	TemperatureMin   float64 `json:"temperature_min"`
	PrecipitationMax int     `json:"precipitation_probability_max"`
}

type forecastHour struct {
	Time          string  `json:"time"`
	Temperature   float64 `json:"temperature"`
	WeatherCode   int     `json:"weather_code"`
	Precipitation int     `json:"precipitation_probability"`
}

type weatherSnapshot struct {
	Temperature         float64        `json:"temperature"`
	ApparentTemperature float64        `json:"apparent_temperature"`
	WeatherCode         int            `json:"weather_code"`
	Hours               []forecastHour `json:"hours,omitempty"`
	Days                []forecastDay  `json:"days,omitempty"`
	CheckedAt           time.Time      `json:"checked_at,omitempty"`
	UpdatedAt           time.Time      `json:"updated_at,omitempty"`
	LastError           string         `json:"last_error,omitempty"`
}

type cloudSyncState struct {
	Enabled        bool      `json:"enabled"`
	Cursor         int64     `json:"cursor"`
	ServerRevision int64     `json:"server_revision,omitempty"`
	LastAttempt    time.Time `json:"last_attempt,omitempty"`
	LastSuccess    time.Time `json:"last_success,omitempty"`
	LastError      string    `json:"last_error,omitempty"`
}

type boardState struct {
	Config       boardConfig     `json:"config"`
	Memos        []memo          `json:"memos"`
	ActiveMemoID string          `json:"active_memo_id,omitempty"`
	Weather      weatherSnapshot `json:"weather"`
	Cloud        cloudSyncState  `json:"cloud"`
	UpdatedAt    time.Time       `json:"updated_at"`
}

type publicBoardState struct {
	Version       string             `json:"version"`
	IP            string             `json:"ip"`
	Config        boardConfig        `json:"config"`
	Memos         []memo             `json:"memos"`
	ActiveMemoID  string             `json:"active_memo_id,omitempty"`
	ActiveMemo    *memo              `json:"active_memo,omitempty"`
	EligibleCount int                `json:"eligible_count"`
	Weather       weatherSnapshot    `json:"weather"`
	Cloud         cloudSyncState     `json:"cloud"`
	Focus         *focusPresentation `json:"focus,omitempty"`
	UpdatedAt     time.Time          `json:"updated_at"`
}

type messageRequest struct {
	Text      string     `json:"text"`
	Priority  int        `json:"priority,omitempty"`
	RemindAt  *time.Time `json:"remind_at,omitempty"`
	ExpiresAt *time.Time `json:"expires_at,omitempty"`
}

type configRequest struct {
	Title                 *string      `json:"title,omitempty"`
	RotationMinutes       *int         `json:"rotation_minutes,omitempty"`
	WeatherRefreshMinutes *int         `json:"weather_refresh_minutes,omitempty"`
	WeatherEnabled        *bool        `json:"weather_enabled,omitempty"`
	FocusRules            *[]focusRule `json:"focus_rules,omitempty"`
}

func defaultBoardConfig() boardConfig {
	return boardConfig{
		Title:                 "Tito KPW Board",
		RotationMinutes:       5,
		WeatherRefreshMinutes: 30,
		FocusRules:            defaultFocusRules(),
	}
}

func defaultFocusRules() []focusRule {
	return []focusRule{
		{ID: "morning", Text: "早上好", Start: "07:00", End: "08:30", Enabled: true},
		{ID: "evening", Text: "今天辛苦了", Start: "18:30", End: "19:30", Enabled: true},
	}
}

func (a *app) loadState() error {
	data, err := os.ReadFile(a.cfg.stateFile)
	if err == nil {
		var loaded boardState
		if err := json.Unmarshal(data, &loaded); err != nil {
			return fmt.Errorf("decode state: %w", err)
		}
		normalizeBoardConfig(&loaded.Config)
		a.stateMu.Lock()
		a.state = loaded
		a.stateMu.Unlock()
		return nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return err
	}

	// Preserve the memo created by the v0.1 prototype when upgrading.
	legacy, legacyErr := os.ReadFile(a.cfg.legacyStateFile)
	if legacyErr == nil && strings.TrimSpace(string(legacy)) != "" {
		now := time.Now()
		a.state.Memos = []memo{{
			ID:          strconv.FormatInt(now.UnixNano(), 36),
			Text:        strings.TrimSpace(string(legacy)),
			CreatedAt:   now,
			ActivatedAt: &now,
		}}
		a.state.ActiveMemoID = a.state.Memos[0].ID
		a.state.UpdatedAt = now
	}
	return a.saveState()
}

func normalizeBoardConfig(cfg *boardConfig) {
	defaults := defaultBoardConfig()
	if strings.TrimSpace(cfg.Title) == "" {
		cfg.Title = defaults.Title
	} else if cfg.Title == "TITO / BOARD" || cfg.Title == "TITO KPW BOARD" || cfg.Title == "KPW Board" {
		cfg.Title = defaults.Title
	}
	if cfg.RotationMinutes < 1 || cfg.RotationMinutes > 1440 {
		cfg.RotationMinutes = defaults.RotationMinutes
	}
	if cfg.WeatherRefreshMinutes < 10 || cfg.WeatherRefreshMinutes > 1440 {
		cfg.WeatherRefreshMinutes = defaults.WeatherRefreshMinutes
	}
	if cfg.FocusRules == nil {
		cfg.FocusRules = defaultFocusRules()
	}
}

func (a *app) snapshot() boardState {
	a.stateMu.RLock()
	defer a.stateMu.RUnlock()
	return cloneState(a.state)
}

func cloneState(source boardState) boardState {
	clone := source
	clone.Config.FocusRules = append([]focusRule(nil), source.Config.FocusRules...)
	clone.Memos = append([]memo(nil), source.Memos...)
	clone.Weather.Hours = append([]forecastHour(nil), source.Weather.Hours...)
	clone.Weather.Days = append([]forecastDay(nil), source.Weather.Days...)
	return clone
}

func (a *app) saveState() error {
	a.stateMu.RLock()
	snapshot := cloneState(a.state)
	a.stateMu.RUnlock()
	return saveStateFile(a.cfg.stateFile, snapshot)
}

func (a *app) saveStateLocked() error {
	return saveStateFile(a.cfg.stateFile, cloneState(a.state))
}

func saveStateFile(filename string, state boardState) error {
	data, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return fmt.Errorf("encode state: %w", err)
	}
	return writeFileAtomic(filename, data)
}

func (a *app) addMemo(request messageRequest, now time.Time) (memo, error) {
	request.Text = strings.TrimSpace(request.Text)
	if request.Text == "" {
		return memo{}, errors.New("text is required")
	}
	if !utf8.ValidString(request.Text) {
		return memo{}, errors.New("text must be valid UTF-8")
	}
	if len([]rune(request.Text)) > 2000 {
		return memo{}, errors.New("text is too long (maximum 2000 characters)")
	}
	if request.Priority < 0 || request.Priority > 2 {
		return memo{}, errors.New("priority must be 0, 1 or 2")
	}
	if request.ExpiresAt != nil {
		if !request.ExpiresAt.After(now) {
			return memo{}, errors.New("expires_at must be in the future")
		}
		if request.RemindAt != nil && !request.ExpiresAt.After(*request.RemindAt) {
			return memo{}, errors.New("expires_at must be after remind_at")
		}
	}

	created := memo{
		ID:        strconv.FormatInt(now.UnixNano(), 36),
		Text:      request.Text,
		Priority:  request.Priority,
		CreatedAt: now,
		StartsAt:  request.RemindAt,
		ExpiresAt: request.ExpiresAt,
	}
	immediate := request.RemindAt == nil || !request.RemindAt.After(now)
	if immediate {
		activated := now
		created.ActivatedAt = &activated
	}

	a.stateMu.Lock()
	a.state.Memos = append(a.state.Memos, created)
	if immediate {
		a.state.ActiveMemoID = created.ID
		a.nextRotate = now.Add(time.Duration(a.state.Config.RotationMinutes) * time.Minute)
	}
	a.state.UpdatedAt = now
	err := a.saveStateLocked()
	a.stateMu.Unlock()
	return created, err
}

func (a *app) deleteMemo(id string, now time.Time) bool {
	a.stateMu.Lock()
	defer a.stateMu.Unlock()
	found := false
	kept := a.state.Memos[:0]
	for _, item := range a.state.Memos {
		if item.ID == id {
			found = true
			continue
		}
		kept = append(kept, item)
	}
	if !found {
		return false
	}
	a.state.Memos = kept
	if a.state.ActiveMemoID == id {
		a.state.ActiveMemoID = ""
		ensureActiveMemoLocked(&a.state, now)
	}
	a.state.UpdatedAt = now
	if err := a.saveStateLocked(); err != nil {
		log.Printf("delete memo state: %v", err)
	}
	return true
}

func (a *app) clearMemos() error {
	a.stateMu.Lock()
	a.state.Memos = nil
	a.state.ActiveMemoID = ""
	a.state.UpdatedAt = time.Now()
	a.nextRotate = time.Time{}
	err := a.saveStateLocked()
	a.stateMu.Unlock()
	return err
}

func (a *app) advanceMemo(now time.Time) {
	a.stateMu.Lock()
	advanceMemoLocked(&a.state, now)
	a.state.UpdatedAt = now
	a.nextRotate = now.Add(time.Duration(a.state.Config.RotationMinutes) * time.Minute)
	if err := a.saveStateLocked(); err != nil {
		log.Printf("advance memo state: %v", err)
	}
	a.stateMu.Unlock()
}

func eligibleMemos(state boardState, now time.Time) []memo {
	items := make([]memo, 0, len(state.Memos))
	for _, item := range state.Memos {
		if item.StartsAt != nil && item.StartsAt.After(now) {
			continue
		}
		if item.ExpiresAt != nil && !item.ExpiresAt.After(now) {
			continue
		}
		items = append(items, item)
	}
	sort.SliceStable(items, func(i, j int) bool {
		if items[i].Priority != items[j].Priority {
			return items[i].Priority > items[j].Priority
		}
		return items[i].CreatedAt.Before(items[j].CreatedAt)
	})
	return items
}

func ensureActiveMemoLocked(state *boardState, now time.Time) bool {
	eligible := eligibleMemos(*state, now)
	if len(eligible) == 0 {
		changed := state.ActiveMemoID != ""
		state.ActiveMemoID = ""
		return changed
	}
	for _, item := range eligible {
		if item.ID == state.ActiveMemoID {
			return false
		}
	}
	state.ActiveMemoID = eligible[0].ID
	return true
}

func advanceMemoLocked(state *boardState, now time.Time) bool {
	eligible := eligibleMemos(*state, now)
	if len(eligible) == 0 {
		changed := state.ActiveMemoID != ""
		state.ActiveMemoID = ""
		return changed
	}
	for index, item := range eligible {
		if item.ID == state.ActiveMemoID {
			state.ActiveMemoID = eligible[(index+1)%len(eligible)].ID
			return len(eligible) > 1
		}
	}
	state.ActiveMemoID = eligible[0].ID
	return true
}

func activeMemo(state boardState, now time.Time) (*memo, int) {
	eligible := eligibleMemos(state, now)
	for index := range eligible {
		if eligible[index].ID == state.ActiveMemoID {
			item := eligible[index]
			return &item, len(eligible)
		}
	}
	if len(eligible) == 0 {
		return nil, 0
	}
	item := eligible[0]
	return &item, len(eligible)
}

func (a *app) publicState() publicBoardState {
	snapshot := a.snapshot()
	now := time.Now()
	current, count := activeMemo(snapshot, now)
	publicMemos := append([]memo(nil), snapshot.Memos...)
	for index := range publicMemos {
		publicMemos[index].DisplayTime = memoDisplayTime(publicMemos[index], now, snapshot.Config.Timezone)
	}
	if current != nil {
		current.DisplayTime = memoDisplayTime(*current, now, snapshot.Config.Timezone)
	}
	return publicBoardState{
		Version:       version,
		IP:            lanIPv4(),
		Config:        snapshot.Config,
		Memos:         publicMemos,
		ActiveMemoID:  snapshot.ActiveMemoID,
		ActiveMemo:    current,
		EligibleCount: count,
		Weather:       snapshot.Weather,
		Cloud:         snapshot.Cloud,
		Focus:         selectFocus(snapshot, now),
		UpdatedAt:     snapshot.UpdatedAt,
	}
}

func memoDisplayTime(item memo, now time.Time, timezone string) string {
	value := item.CreatedAt
	if item.StartsAt != nil {
		value = *item.StartsAt
	}
	if value.IsZero() {
		return "备忘"
	}
	localNow := localBoardTime(now, timezone)
	localValue := localBoardTime(value, timezone)
	clock := fmt.Sprintf("%02d:%02d", localValue.Hour(), localValue.Minute())
	if sameCalendarDay(localValue, localNow) {
		return clock
	}
	if sameCalendarDay(localValue, localNow.AddDate(0, 0, -1)) {
		return "昨天 " + clock
	}
	if localValue.Year() == localNow.Year() {
		return fmt.Sprintf("%d月%d日 %s", localValue.Month(), localValue.Day(), clock)
	}
	return fmt.Sprintf("%d年%d月%d日 %s", localValue.Year(), localValue.Month(), localValue.Day(), clock)
}

func sameCalendarDay(left, right time.Time) bool {
	return left.Year() == right.Year() && left.YearDay() == right.YearDay()
}

func (a *app) updateConfig(request configRequest) error {
	a.stateMu.Lock()
	defer a.stateMu.Unlock()
	if request.Title != nil {
		title := strings.TrimSpace(*request.Title)
		if title == "" || len([]rune(title)) > 32 {
			return errors.New("title must contain 1 to 32 characters")
		}
		a.state.Config.Title = title
	}
	if request.RotationMinutes != nil {
		if *request.RotationMinutes < 1 || *request.RotationMinutes > 1440 {
			return errors.New("rotation_minutes must be between 1 and 1440")
		}
		a.state.Config.RotationMinutes = *request.RotationMinutes
		a.nextRotate = time.Now().Add(time.Duration(*request.RotationMinutes) * time.Minute)
	}
	if request.WeatherRefreshMinutes != nil {
		if *request.WeatherRefreshMinutes < 10 || *request.WeatherRefreshMinutes > 1440 {
			return errors.New("weather_refresh_minutes must be between 10 and 1440")
		}
		a.state.Config.WeatherRefreshMinutes = *request.WeatherRefreshMinutes
	}
	if request.WeatherEnabled != nil {
		a.state.Config.WeatherEnabled = *request.WeatherEnabled
	}
	if request.FocusRules != nil {
		rules, err := validateFocusRules(*request.FocusRules)
		if err != nil {
			return err
		}
		a.state.Config.FocusRules = rules
	}
	a.state.UpdatedAt = time.Now()
	return a.saveStateLocked()
}

func validateFocusRules(rules []focusRule) ([]focusRule, error) {
	if len(rules) > 20 {
		return nil, errors.New("focus_rules supports at most 20 rules")
	}
	validated := make([]focusRule, 0, len(rules))
	seen := make(map[string]bool, len(rules))
	for index, rule := range rules {
		rule.ID = strings.TrimSpace(rule.ID)
		rule.Text = strings.TrimSpace(rule.Text)
		rule.Start = strings.TrimSpace(rule.Start)
		rule.End = strings.TrimSpace(rule.End)
		if rule.ID == "" {
			rule.ID = fmt.Sprintf("rule-%d", index+1)
		}
		if seen[rule.ID] {
			return nil, fmt.Errorf("focus rule id %q is duplicated", rule.ID)
		}
		seen[rule.ID] = true
		if rule.Text == "" || len([]rune(rule.Text)) > 80 {
			return nil, errors.New("focus rule text must contain 1 to 80 characters")
		}
		start, err := parseClock(rule.Start)
		if err != nil {
			return nil, fmt.Errorf("focus rule %q start: %w", rule.Text, err)
		}
		end, err := parseClock(rule.End)
		if err != nil {
			return nil, fmt.Errorf("focus rule %q end: %w", rule.Text, err)
		}
		if start == end {
			return nil, fmt.Errorf("focus rule %q start and end must differ", rule.Text)
		}
		validated = append(validated, rule)
	}
	return validated, nil
}

func parseClock(value string) (int, error) {
	parsed, err := time.Parse("15:04", value)
	if err != nil {
		return 0, errors.New("time must use HH:MM")
	}
	return parsed.Hour()*60 + parsed.Minute(), nil
}

func localBoardTime(now time.Time, timezone string) time.Time {
	timezone = strings.TrimSpace(timezone)
	if timezone == "" {
		return now.In(time.Local)
	}
	if location, err := time.LoadLocation(timezone); err == nil {
		return now.In(location)
	}
	return now.In(time.Local)
}

func activeFocusRule(rules []focusRule, now time.Time, timezone string) *focusRule {
	local := localBoardTime(now, timezone)
	minute := local.Hour()*60 + local.Minute()
	for index := range rules {
		rule := rules[index]
		if !rule.Enabled {
			continue
		}
		start, startErr := parseClock(rule.Start)
		end, endErr := parseClock(rule.End)
		if startErr != nil || endErr != nil || start == end {
			continue
		}
		active := minute >= start && minute < end
		if start > end {
			active = minute >= start || minute < end
		}
		if active {
			return &rule
		}
	}
	return nil
}

func selectFocus(state boardState, now time.Time) *focusPresentation {
	rule := activeFocusRule(state.Config.FocusRules, now, state.Config.Timezone)
	important := importantFocusMemo(state, now)
	weatherHeadline, weatherDetail, severeWeather := weatherFocus(state)

	var focus focusPresentation
	switch {
	case important != nil && important.Priority >= 2:
		focus = focusPresentation{Text: focusText(important.Text), Source: "urgent_memo", Inverted: true}
	case severeWeather:
		focus = focusPresentation{Text: weatherHeadline, Source: "weather", Inverted: true}
	case important != nil:
		focus = focusPresentation{Text: focusText(important.Text), Source: "important_memo"}
	case rule != nil:
		focus = focusPresentation{Text: rule.Text, Source: "schedule", RuleID: rule.ID}
	case weatherDetail != "":
		focus = focusPresentation{Text: "出门记得带伞呀～", Source: "weather"}
	default:
		return nil
	}

	details := make([]string, 0, 2)
	if rule != nil && focus.Source != "schedule" {
		details = append(details, rule.Text)
	}
	if weatherDetail != "" && focus.Source != "weather" {
		details = append(details, weatherDetail)
	} else if focus.Source == "weather" && severeWeather && weatherDetail != "" {
		details = append(details, weatherDetail)
	} else if focus.Source == "weather" && !severeWeather {
		details = append(details, weatherDetail)
	}
	focus.Detail = strings.Join(details, " · ")
	focus.Key = fmt.Sprintf("%s|%s|%s|%t", focus.Source, focus.Text, focus.Detail, focus.Inverted)
	return &focus
}

func importantFocusMemo(state boardState, now time.Time) *memo {
	var selected *memo
	for _, item := range eligibleMemos(state, now) {
		if item.Priority < 1 {
			continue
		}
		if selected == nil || item.Priority > selected.Priority ||
			(item.Priority == selected.Priority && item.CreatedAt.After(selected.CreatedAt)) {
			candidate := item
			selected = &candidate
		}
	}
	return selected
}

func focusText(value string) string {
	value = strings.Join(strings.Fields(value), " ")
	runes := []rune(value)
	if len(runes) > 72 {
		return string(runes[:71]) + "…"
	}
	return value
}

func weatherFocus(state boardState) (headline, detail string, severe bool) {
	if !state.Config.WeatherEnabled || state.Weather.UpdatedAt.IsZero() {
		return "", "", false
	}
	maxRain := 0
	thunderstorm := false
	heavyRain := false
	for index, hour := range state.Weather.Hours {
		if index >= 12 {
			break
		}
		if hour.Precipitation > maxRain {
			maxRain = hour.Precipitation
		}
		if hour.WeatherCode >= 95 {
			thunderstorm = true
		}
		if hour.WeatherCode == 65 || hour.WeatherCode == 67 || hour.WeatherCode == 82 {
			heavyRain = true
		}
	}
	if thunderstorm {
		headline, severe = "雷雨天气，尽量减少户外活动", true
	} else if heavyRain {
		headline, severe = "强降雨天气，注意道路积水", true
	} else if len(state.Weather.Days) > 0 && state.Weather.Days[0].TemperatureMax >= 37 {
		headline, severe = "今天高温，记得防暑补水", true
	}
	if maxRain >= 50 || isRainWeatherCode(state.Weather.WeatherCode) {
		detail = fmt.Sprintf("未来 12 小时降雨 %d%%，出门记得带伞", maxRain)
	}
	return headline, detail, severe
}

func isRainWeatherCode(code int) bool {
	return (code >= 51 && code <= 67) || (code >= 80 && code <= 82) || code >= 95
}

func (a *app) runScheduler(ctx context.Context) {
	select {
	case <-time.After(a.cfg.startDelay):
	case <-ctx.Done():
		return
	}

	if a.cloudEnabled() {
		if _, err := a.syncCloud(ctx); err != nil {
			log.Printf("initial cloud sync: %v", err)
		}
	}
	if err := a.refreshWeather(ctx, false); err != nil && !errors.Is(err, errWeatherDisabled) {
		log.Printf("initial weather: %v", err)
	}
	if err := a.renderCurrent(ctx); err != nil {
		log.Printf("initial render: %v", err)
	}
	lastIP := lanIPv4()

	ticker := time.NewTicker(15 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case now := <-ticker.C:
			needsRender := a.schedulerStep(now)
			if a.cloudEnabled() {
				changed, _, err := a.syncCloudIfDue(ctx, now)
				if err != nil {
					log.Printf("cloud sync: %v", err)
				}
				if changed {
					needsRender = true
				}
			}
			currentIP := lanIPv4()
			if currentIP != lastIP {
				lastIP = currentIP
				needsRender = true
			}
			if needsRender {
				if err := a.renderCurrent(ctx); err != nil {
					log.Printf("scheduled render: %v", err)
				}
			}
			if err := a.refreshWeather(ctx, false); err == nil {
				if err := a.renderCurrent(ctx); err != nil {
					log.Printf("weather render: %v", err)
				}
			} else if !errors.Is(err, errWeatherDisabled) && !errors.Is(err, errWeatherFresh) {
				log.Printf("weather refresh: %v", err)
			}
		case <-ctx.Done():
			return
		}
	}
}

func (a *app) handleMaintenance(w http.ResponseWriter, r *http.Request) {
	now := time.Now()
	needsRender := a.schedulerStep(now)
	cloudChanged, cloudSynced, cloudErr := false, false, error(nil)
	if a.cloudEnabled() {
		cloudChanged, cloudSynced, cloudErr = a.syncCloudIfDue(r.Context(), now)
		if cloudChanged {
			needsRender = true
		}
	}

	weatherUpdated := false
	if err := a.refreshWeather(r.Context(), false); err == nil {
		weatherUpdated = true
		needsRender = true
	} else if !errors.Is(err, errWeatherDisabled) && !errors.Is(err, errWeatherFresh) {
		log.Printf("maintenance weather: %v", err)
	}
	if needsRender {
		if err := a.renderCurrent(r.Context()); err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{
				"error": err.Error(), "state": a.publicState(),
			})
			return
		}
	}
	if cloudErr != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error": cloudErr.Error(), "cloud_synced": cloudSynced,
			"weather_updated": weatherUpdated, "state": a.publicState(),
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok": true, "changed": needsRender, "cloud_synced": cloudSynced,
		"weather_updated": weatherUpdated, "state": a.publicState(),
	})
}

func (a *app) schedulerStep(now time.Time) bool {
	a.stateMu.Lock()
	defer a.stateMu.Unlock()
	changed := false

	kept := a.state.Memos[:0]
	for _, item := range a.state.Memos {
		if item.ExpiresAt != nil && !item.ExpiresAt.After(now) {
			changed = true
			continue
		}
		kept = append(kept, item)
	}
	a.state.Memos = kept

	// A scheduled memo takes the screen as soon as it becomes due.
	for index := range a.state.Memos {
		item := &a.state.Memos[index]
		if item.ActivatedAt == nil && (item.StartsAt == nil || !item.StartsAt.After(now)) {
			activated := now
			item.ActivatedAt = &activated
			a.state.ActiveMemoID = item.ID
			a.nextRotate = now.Add(time.Duration(a.state.Config.RotationMinutes) * time.Minute)
			changed = true
			break
		}
	}

	if ensureActiveMemoLocked(&a.state, now) {
		changed = true
	}
	if a.nextRotate.IsZero() {
		a.nextRotate = now.Add(time.Duration(a.state.Config.RotationMinutes) * time.Minute)
	}
	if !now.Before(a.nextRotate) {
		if advanceMemoLocked(&a.state, now) {
			changed = true
		}
		a.nextRotate = now.Add(time.Duration(a.state.Config.RotationMinutes) * time.Minute)
	}
	if changed {
		a.state.UpdatedAt = now
		if err := a.saveStateLocked(); err != nil {
			log.Printf("scheduler state: %v", err)
			return false
		}
	}
	return changed
}
