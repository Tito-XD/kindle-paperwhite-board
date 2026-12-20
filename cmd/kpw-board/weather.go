package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"time"
)

var (
	errWeatherDisabled = errors.New("weather is disabled")
	errWeatherFresh    = errors.New("weather cache is fresh")
)

type locationRequest struct {
	Query string `json:"query"`
}

type locationResult struct {
	Name      string  `json:"name"`
	Admin1    string  `json:"admin1,omitempty"`
	Country   string  `json:"country,omitempty"`
	Latitude  float64 `json:"latitude"`
	Longitude float64 `json:"longitude"`
	Timezone  string  `json:"timezone,omitempty"`
}

type geocodingResponse struct {
	Results []locationResult `json:"results"`
}

type forecastResponse struct {
	Current struct {
		Temperature         float64 `json:"temperature_2m"`
		ApparentTemperature float64 `json:"apparent_temperature"`
		WeatherCode         int     `json:"weather_code"`
	} `json:"current"`
	Hourly struct {
		Time          []string  `json:"time"`
		Temperature   []float64 `json:"temperature_2m"`
		WeatherCode   []int     `json:"weather_code"`
		Precipitation []int     `json:"precipitation_probability"`
	} `json:"hourly"`
	Daily struct {
		Time             []string  `json:"time"`
		WeatherCode      []int     `json:"weather_code"`
		TemperatureMax   []float64 `json:"temperature_2m_max"`
		TemperatureMin   []float64 `json:"temperature_2m_min"`
		PrecipitationMax []int     `json:"precipitation_probability_max"`
	} `json:"daily"`
}

func (a *app) lookupLocation(ctx context.Context, query string) (locationResult, error) {
	endpoint, err := url.Parse(a.cfg.geocodingURL)
	if err != nil {
		return locationResult{}, fmt.Errorf("geocoding URL: %w", err)
	}
	values := endpoint.Query()
	values.Set("name", query)
	values.Set("count", "1")
	values.Set("language", "zh")
	values.Set("format", "json")
	endpoint.RawQuery = values.Encode()

	request, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint.String(), nil)
	if err != nil {
		return locationResult{}, fmt.Errorf("create location request: %w", err)
	}
	request.Header.Set("User-Agent", "kpw-board/"+version)
	response, err := a.client.Do(request)
	if err != nil {
		return locationResult{}, fmt.Errorf("城市查询失败：%w", err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return locationResult{}, fmt.Errorf("城市查询返回 HTTP %d", response.StatusCode)
	}
	var result geocodingResponse
	if err := json.NewDecoder(response.Body).Decode(&result); err != nil {
		return locationResult{}, fmt.Errorf("读取城市结果失败：%w", err)
	}
	if len(result.Results) == 0 {
		return locationResult{}, errors.New("没有找到这个城市；可尝试“城市, 省份”")
	}
	return result.Results[0], nil
}

func (a *app) setLocation(location locationResult) error {
	a.stateMu.Lock()
	defer a.stateMu.Unlock()
	name := strings.TrimSpace(location.Name)
	if location.Admin1 != "" && location.Admin1 != name {
		name += " · " + location.Admin1
	}
	a.state.Config.LocationName = name
	a.state.Config.Latitude = location.Latitude
	a.state.Config.Longitude = location.Longitude
	a.state.Config.Timezone = location.Timezone
	a.state.Config.WeatherEnabled = true
	a.state.Weather = weatherSnapshot{}
	a.state.UpdatedAt = time.Now()
	return a.saveStateLocked()
}

func (a *app) refreshWeather(ctx context.Context, force bool) error {
	snapshot := a.snapshot()
	if !snapshot.Config.WeatherEnabled || snapshot.Config.LocationName == "" {
		return errWeatherDisabled
	}
	refreshAfter := time.Duration(snapshot.Config.WeatherRefreshMinutes) * time.Minute
	if snapshot.Weather.LastError != "" && refreshAfter > 5*time.Minute {
		refreshAfter = 5 * time.Minute
	}
	if !force && weatherCacheFresh(snapshot, time.Now(), refreshAfter) {
		return errWeatherFresh
	}

	weather, err := a.fetchWeather(ctx, snapshot.Config)
	if err != nil {
		a.stateMu.Lock()
		a.state.Weather.CheckedAt = time.Now()
		a.state.Weather.LastError = err.Error()
		if saveErr := a.saveStateLocked(); saveErr != nil {
			err = fmt.Errorf("%v; save error: %w", err, saveErr)
		}
		a.stateMu.Unlock()
		return err
	}

	a.stateMu.Lock()
	// Ignore an answer for an old location if the user changed it mid-request.
	if a.state.Config.Latitude == snapshot.Config.Latitude && a.state.Config.Longitude == snapshot.Config.Longitude {
		a.state.Weather = weather
		a.state.UpdatedAt = time.Now()
		err = a.saveStateLocked()
	}
	a.stateMu.Unlock()
	return err
}

func weatherCacheFresh(snapshot boardState, now time.Time, refreshAfter time.Duration) bool {
	checkedAt := snapshot.Weather.CheckedAt
	if checkedAt.IsZero() {
		return false
	}
	age := now.Sub(checkedAt)
	if age < 0 {
		return false
	}
	// A failed request keeps the last usable snapshot, but retries at the
	// shortened backoff instead of hammering the network every scheduler tick.
	if snapshot.Weather.LastError != "" {
		return age < refreshAfter
	}
	if age >= refreshAfter {
		return false
	}
	localNow := localBoardTime(now, snapshot.Config.Timezone)
	today := localNow.Format("2006-01-02")
	if len(snapshot.Weather.Days) == 0 || snapshot.Weather.Days[0].Date != today {
		return false
	}
	if len(snapshot.Weather.Hours) == 0 {
		return false
	}
	lastHour := snapshot.Weather.Hours[len(snapshot.Weather.Hours)-1].Time
	return lastHour >= localNow.Format("2006-01-02T15:04")
}

func (a *app) fetchWeather(ctx context.Context, cfg boardConfig) (weatherSnapshot, error) {
	endpoint, err := url.Parse(a.cfg.weatherURL)
	if err != nil {
		return weatherSnapshot{}, fmt.Errorf("weather URL: %w", err)
	}
	values := endpoint.Query()
	values.Set("latitude", fmt.Sprintf("%.6f", cfg.Latitude))
	values.Set("longitude", fmt.Sprintf("%.6f", cfg.Longitude))
	values.Set("current", "temperature_2m,apparent_temperature,weather_code")
	values.Set("hourly", "temperature_2m,weather_code,precipitation_probability")
	values.Set("daily", "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max")
	values.Set("timezone", "auto")
	values.Set("forecast_days", "5")
	// Hourly data should start at the current local hour. Keeping forecast_days
	// still provides the five-day daily forecast, while forecast_hours avoids
	// returning a series that starts at midnight and is already stale at night.
	values.Set("forecast_hours", "24")
	endpoint.RawQuery = values.Encode()

	request, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint.String(), nil)
	if err != nil {
		return weatherSnapshot{}, fmt.Errorf("create weather request: %w", err)
	}
	request.Header.Set("User-Agent", "kpw-board/"+version)
	response, err := a.client.Do(request)
	if err != nil {
		return weatherSnapshot{}, fmt.Errorf("天气请求失败：%w", err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return weatherSnapshot{}, fmt.Errorf("天气接口返回 HTTP %d", response.StatusCode)
	}

	var result forecastResponse
	if err := json.NewDecoder(response.Body).Decode(&result); err != nil {
		return weatherSnapshot{}, fmt.Errorf("读取天气失败：%w", err)
	}
	dayCount := minInt(
		len(result.Daily.Time),
		len(result.Daily.WeatherCode),
		len(result.Daily.TemperatureMax),
		len(result.Daily.TemperatureMin),
		len(result.Daily.PrecipitationMax),
	)
	if dayCount == 0 {
		return weatherSnapshot{}, errors.New("天气接口没有返回逐日预报")
	}
	days := make([]forecastDay, 0, dayCount)
	for index := 0; index < dayCount; index++ {
		days = append(days, forecastDay{
			Date:             result.Daily.Time[index],
			WeatherCode:      result.Daily.WeatherCode[index],
			TemperatureMax:   result.Daily.TemperatureMax[index],
			TemperatureMin:   result.Daily.TemperatureMin[index],
			PrecipitationMax: result.Daily.PrecipitationMax[index],
		})
	}
	hourCount := minInt(
		len(result.Hourly.Time),
		len(result.Hourly.Temperature),
		len(result.Hourly.WeatherCode),
		len(result.Hourly.Precipitation),
	)
	if hourCount > 24 {
		hourCount = 24
	}
	hours := make([]forecastHour, 0, hourCount)
	for index := 0; index < hourCount; index++ {
		hours = append(hours, forecastHour{
			Time:          result.Hourly.Time[index],
			Temperature:   result.Hourly.Temperature[index],
			WeatherCode:   result.Hourly.WeatherCode[index],
			Precipitation: result.Hourly.Precipitation[index],
		})
	}
	return weatherSnapshot{
		Temperature:         result.Current.Temperature,
		ApparentTemperature: result.Current.ApparentTemperature,
		WeatherCode:         result.Current.WeatherCode,
		Hours:               hours,
		Days:                days,
		CheckedAt:           time.Now(),
		UpdatedAt:           time.Now(),
	}, nil
}

func minInt(values ...int) int {
	if len(values) == 0 {
		return 0
	}
	minimum := values[0]
	for _, value := range values[1:] {
		if value < minimum {
			minimum = value
		}
	}
	return minimum
}

func weatherDescription(code int) string {
	switch {
	case code == 0:
		return "晴"
	case code == 1:
		return "大致晴朗"
	case code == 2:
		return "多云"
	case code == 3:
		return "阴"
	case code == 45 || code == 48:
		return "有雾"
	case code >= 51 && code <= 57:
		return "毛毛雨"
	case code >= 61 && code <= 67:
		return "下雨"
	case code >= 71 && code <= 77:
		return "下雪"
	case code >= 80 && code <= 82:
		return "阵雨"
	case code == 85 || code == 86:
		return "阵雪"
	case code >= 95:
		return "雷雨"
	default:
		return "天气变化"
	}
}
