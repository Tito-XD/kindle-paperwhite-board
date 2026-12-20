package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

type cloudEvent struct {
	ID        int64           `json:"id"`
	Kind      string          `json:"kind"`
	Payload   json.RawMessage `json:"payload"`
	CreatedAt time.Time       `json:"created_at"`
}

type cloudSyncResponse struct {
	OK         bool         `json:"ok"`
	Revision   int64        `json:"revision"`
	NextCursor int64        `json:"next_cursor"`
	HasMore    bool         `json:"has_more"`
	Events     []cloudEvent `json:"events"`
	ServerTime time.Time    `json:"server_time"`
}

type cloudMemo struct {
	ID        string     `json:"id"`
	Text      string     `json:"text"`
	Priority  int        `json:"priority"`
	RemindAt  *time.Time `json:"remind_at"`
	ExpiresAt *time.Time `json:"expires_at"`
	CreatedAt time.Time  `json:"created_at"`
}

func (a *app) cloudEnabled() bool {
	return a.cfg.cloudURL != "" && a.cfg.cloudToken != ""
}

func (a *app) handleCloudSync(w http.ResponseWriter, r *http.Request) {
	if !a.cloudEnabled() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"error": "cloud sync is not configured",
			"state": a.publicState(),
		})
		return
	}
	changed, err := a.syncCloud(r.Context())
	if changed {
		if renderErr := a.renderCurrent(r.Context()); renderErr != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{
				"error": renderErr.Error(), "changed": true, "state": a.publicState(),
			})
			return
		}
	}
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error": err.Error(), "changed": changed, "state": a.publicState(),
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok": true, "changed": changed, "state": a.publicState(),
	})
}

func (a *app) syncCloud(ctx context.Context) (bool, error) {
	a.cloudMu.Lock()
	defer a.cloudMu.Unlock()
	return a.syncCloudLocked(ctx)
}

func (a *app) syncCloudIfDue(ctx context.Context, now time.Time) (changed, performed bool, err error) {
	a.cloudMu.Lock()
	defer a.cloudMu.Unlock()
	if !a.nextCloud.IsZero() && now.Before(a.nextCloud) {
		return false, false, nil
	}
	changed, err = a.syncCloudLocked(ctx)
	return changed, true, err
}

func (a *app) syncCloudLocked(ctx context.Context) (changed bool, err error) {
	defer func() {
		delay := a.cfg.cloudInterval
		if err != nil {
			// A maintenance wake retries shortly after Wi-Fi comes up instead
			// of postponing a failed battery ACK for another half hour.
			delay = 5 * time.Second
		}
		a.nextCloud = time.Now().Add(delay)
	}()

	if !a.cloudEnabled() {
		return false, errors.New("cloud sync is not configured")
	}

	attemptedAt := time.Now()
	a.updateCloudStatus(func(status *cloudSyncState) {
		status.Enabled = true
		status.LastAttempt = attemptedAt
		status.LastError = ""
	})

	cursor := a.snapshot().Cloud.Cursor
	serverRevision := cursor
	for {
		response, err := a.pullCloudEvents(ctx, cursor)
		if err != nil {
			a.recordCloudError(err)
			return changed, err
		}
		serverRevision = response.Revision
		if len(response.Events) > 0 {
			if err := a.applyCloudEvents(response.Events, response.NextCursor, response.Revision, time.Now()); err != nil {
				a.recordCloudError(err)
				return changed, err
			}
			changed = true
		}
		cursor = response.NextCursor
		if !response.HasMore {
			break
		}
	}

	if err := a.ackCloudEvents(ctx, cursor); err != nil {
		a.recordCloudError(err)
		return changed, err
	}
	completedAt := time.Now()
	a.updateCloudStatus(func(status *cloudSyncState) {
		status.Enabled = true
		status.Cursor = cursor
		status.ServerRevision = serverRevision
		status.LastSuccess = completedAt
		status.LastError = ""
	})
	return changed, nil
}

func (a *app) cloudSyncDue(now time.Time) bool {
	a.cloudMu.Lock()
	defer a.cloudMu.Unlock()
	return a.nextCloud.IsZero() || !now.Before(a.nextCloud)
}

func (a *app) pullCloudEvents(ctx context.Context, cursor int64) (cloudSyncResponse, error) {
	endpoint, err := url.Parse(a.cfg.cloudURL + "/api/v1/device/sync")
	if err != nil {
		return cloudSyncResponse{}, fmt.Errorf("cloud URL: %w", err)
	}
	query := endpoint.Query()
	query.Set("device_id", a.cfg.cloudDeviceID)
	query.Set("after", strconv.FormatInt(cursor, 10))
	endpoint.RawQuery = query.Encode()

	request, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint.String(), nil)
	if err != nil {
		return cloudSyncResponse{}, err
	}
	request.Header.Set("Authorization", "Bearer "+a.cfg.cloudToken)
	request.Header.Set("Accept", "application/json")
	var response cloudSyncResponse
	if err := a.doCloudJSON(request, &response); err != nil {
		return cloudSyncResponse{}, fmt.Errorf("pull cloud events: %w", err)
	}
	if response.NextCursor < cursor {
		return cloudSyncResponse{}, errors.New("cloud returned a stale cursor")
	}
	return response, nil
}

func (a *app) ackCloudEvents(ctx context.Context, cursor int64) error {
	snapshot := a.snapshot()
	payload := map[string]any{
		"device_id":       a.cfg.cloudDeviceID,
		"cursor":          cursor,
		"battery":         batteryCapacity(),
		"charging":        batteryCharging(),
		"service_version": version,
		"state": map[string]any{
			"memo_count": len(snapshot.Memos),
			"updated_at": snapshot.UpdatedAt,
			"ip":         lanIPv4(),
		},
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, a.cfg.cloudURL+"/api/v1/device/ack", bytes.NewReader(body))
	if err != nil {
		return err
	}
	request.Header.Set("Authorization", "Bearer "+a.cfg.cloudToken)
	request.Header.Set("Content-Type", "application/json")
	var response struct {
		OK bool `json:"ok"`
	}
	if err := a.doCloudJSON(request, &response); err != nil {
		return fmt.Errorf("ack cloud events: %w", err)
	}
	return nil
}

func (a *app) doCloudJSON(request *http.Request, target any) error {
	response, err := a.client.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	body, err := io.ReadAll(io.LimitReader(response.Body, maxRequestSize+1))
	if err != nil {
		return err
	}
	if len(body) > maxRequestSize {
		return errors.New("cloud response is too large")
	}
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		var failure struct {
			Error string `json:"error"`
		}
		_ = json.Unmarshal(body, &failure)
		if failure.Error == "" {
			failure.Error = strings.TrimSpace(string(body))
		}
		return fmt.Errorf("HTTP %d: %s", response.StatusCode, failure.Error)
	}
	if err := json.Unmarshal(body, target); err != nil {
		return fmt.Errorf("decode cloud response: %w", err)
	}
	return nil
}

func (a *app) applyCloudEvents(events []cloudEvent, cursor, revision int64, now time.Time) error {
	a.stateMu.Lock()
	defer a.stateMu.Unlock()

	changed := false
	for _, event := range events {
		if event.ID <= a.state.Cloud.Cursor {
			continue
		}
		switch event.Kind {
		case "memo.upsert":
			var payload struct {
				Memo cloudMemo `json:"memo"`
			}
			if err := json.Unmarshal(event.Payload, &payload); err != nil {
				return fmt.Errorf("event %d memo.upsert: %w", event.ID, err)
			}
			if err := validateCloudMemo(payload.Memo); err != nil {
				return fmt.Errorf("event %d memo.upsert: %w", event.ID, err)
			}
			item := memo{
				ID: payload.Memo.ID, Text: payload.Memo.Text, Priority: payload.Memo.Priority,
				CreatedAt: payload.Memo.CreatedAt, StartsAt: payload.Memo.RemindAt, ExpiresAt: payload.Memo.ExpiresAt,
			}
			if item.StartsAt == nil || !item.StartsAt.After(now) {
				activated := now
				item.ActivatedAt = &activated
				a.state.ActiveMemoID = item.ID
				a.nextRotate = now.Add(time.Duration(a.state.Config.RotationMinutes) * time.Minute)
			}
			replaced := false
			for index := range a.state.Memos {
				if a.state.Memos[index].ID == item.ID {
					if a.state.Memos[index].ActivatedAt != nil {
						item.ActivatedAt = a.state.Memos[index].ActivatedAt
					}
					a.state.Memos[index] = item
					replaced = true
					break
				}
			}
			if !replaced {
				a.state.Memos = append(a.state.Memos, item)
			}
			changed = true
		case "memo.delete":
			var payload struct {
				ID string `json:"id"`
			}
			if err := json.Unmarshal(event.Payload, &payload); err != nil || strings.TrimSpace(payload.ID) == "" {
				return fmt.Errorf("event %d memo.delete: invalid payload", event.ID)
			}
			kept := a.state.Memos[:0]
			for _, item := range a.state.Memos {
				if item.ID != payload.ID {
					kept = append(kept, item)
				} else {
					changed = true
				}
			}
			a.state.Memos = kept
			if a.state.ActiveMemoID == payload.ID {
				a.state.ActiveMemoID = ""
			}
		case "config.replace":
			var payload struct {
				Config boardConfig `json:"config"`
			}
			if err := json.Unmarshal(event.Payload, &payload); err != nil {
				return fmt.Errorf("event %d config.replace: %w", event.ID, err)
			}
			normalizeBoardConfig(&payload.Config)
			rules, err := validateFocusRules(payload.Config.FocusRules)
			if err != nil {
				return fmt.Errorf("event %d config.replace: %w", event.ID, err)
			}
			payload.Config.FocusRules = rules
			a.state.Config = mergeCloudConfig(a.state.Config, payload.Config)
			a.nextRotate = now.Add(time.Duration(a.state.Config.RotationMinutes) * time.Minute)
			changed = true
		default:
			// Unknown events are acknowledged so a newer client can add optional
			// event kinds without permanently blocking older Kindles.
		}
		a.state.Cloud.Cursor = event.ID
	}
	a.state.Cloud.Enabled = true
	a.state.Cloud.Cursor = cursor
	a.state.Cloud.ServerRevision = revision
	if changed {
		ensureActiveMemoLocked(&a.state, now)
		a.state.UpdatedAt = now
	}
	return a.saveStateLocked()
}

func mergeCloudConfig(current, incoming boardConfig) boardConfig {
	// An untouched cloud weather form has no location. Treat those missing
	// optional fields as "keep the Kindle setting" so saving an unrelated
	// title or focus rule cannot silently erase a working local forecast.
	if strings.TrimSpace(incoming.LocationName) == "" && strings.TrimSpace(current.LocationName) != "" {
		incoming.LocationName = current.LocationName
		incoming.Latitude = current.Latitude
		incoming.Longitude = current.Longitude
		incoming.Timezone = current.Timezone
		incoming.WeatherEnabled = current.WeatherEnabled
	}
	return incoming
}

func validateCloudMemo(item cloudMemo) error {
	if strings.TrimSpace(item.ID) == "" || len(item.ID) > 100 {
		return errors.New("invalid id")
	}
	if strings.TrimSpace(item.Text) == "" || len([]rune(item.Text)) > 2000 {
		return errors.New("invalid text")
	}
	if item.Priority < 0 || item.Priority > 2 {
		return errors.New("invalid priority")
	}
	if item.CreatedAt.IsZero() {
		return errors.New("invalid created_at")
	}
	return nil
}

func (a *app) updateCloudStatus(update func(*cloudSyncState)) {
	a.stateMu.Lock()
	update(&a.state.Cloud)
	_ = a.saveStateLocked()
	a.stateMu.Unlock()
}

func (a *app) recordCloudError(err error) {
	a.updateCloudStatus(func(status *cloudSyncState) {
		status.Enabled = true
		status.LastError = err.Error()
	})
}

func batteryCapacity() *int {
	for _, path := range []string{
		"/sys/devices/system/wario_battery/wario_battery0/battery_capacity",
		"/sys/class/power_supply/battery/capacity",
	} {
		data, err := os.ReadFile(path)
		if err != nil {
			continue
		}
		value, err := strconv.Atoi(strings.TrimSpace(strings.TrimSuffix(string(data), "%")))
		if err == nil && value >= 0 && value <= 100 {
			return &value
		}
	}
	return nil
}

func batteryCharging() *bool {
	for _, path := range []string{
		"/sys/devices/system/wario_charger/wario_charger0/charging",
		"/sys/class/power_supply/battery/status",
	} {
		data, err := os.ReadFile(path)
		if err != nil {
			continue
		}
		value := strings.ToLower(strings.TrimSpace(string(data)))
		charging := value == "1" || value == "charging" || value == "full"
		return &charging
	}
	return nil
}
