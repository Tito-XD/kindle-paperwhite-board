package main

import (
	"context"
	"fmt"
	"math"
	"os"
	"os/exec"
	"strings"
	"time"
	_ "time/tzdata"
)

func (a *app) renderCurrent(ctx context.Context) error {
	if a.cfg.headless {
		return nil
	}
	a.renderMu.Lock()
	defer a.renderMu.Unlock()
	snapshot := a.snapshot()
	now := displayTime(time.Now(), snapshot.Config.Timezone)
	display := buildDisplay(snapshot, now, lanIPv4(), readBattery(ctx))
	return a.render(ctx, display)
}

func (a *app) render(ctx context.Context, display string) error {
	if _, err := os.Stat(a.cfg.fbinkPath); err != nil {
		return fmt.Errorf("FBInk unavailable: %w", err)
	}
	clear := exec.CommandContext(ctx, a.cfg.fbinkPath, "-k")
	if output, err := clear.CombinedOutput(); err != nil {
		return fmt.Errorf("FBInk clear: %w (%s)", err, strings.TrimSpace(string(output)))
	}

	var args []string
	if a.cfg.fontPath != "" {
		fontSpec := fmt.Sprintf("regular=%s,size=22,top=30,bottom=25,left=28,right=28", a.cfg.fontPath)
		args = []string{"-m", "-t", fontSpec, display}
	} else {
		args = []string{"-m", "-S", "3", display}
	}
	command := exec.CommandContext(ctx, a.cfg.fbinkPath, args...)
	if output, err := command.CombinedOutput(); err != nil {
		return fmt.Errorf("FBInk render: %w (%s)", err, strings.TrimSpace(string(output)))
	}
	return nil
}

func buildDisplay(state boardState, now time.Time, ip, battery string) string {
	separator := "--------------------------------"
	weekday := []string{"日", "一", "二", "三", "四", "五", "六"}[now.Weekday()]
	lines := []string{
		state.Config.Title,
		fmt.Sprintf("%02d月%02d日  周%s  %02d:%02d", now.Month(), now.Day(), weekday, now.Hour(), now.Minute()),
		separator,
	}

	if state.Config.WeatherEnabled {
		if !state.Weather.UpdatedAt.IsZero() && len(state.Weather.Days) > 0 {
			today := state.Weather.Days[0]
			lines = append(lines,
				fmt.Sprintf("%s  %s°C  %s", state.Config.LocationName, rounded(state.Weather.Temperature), weatherDescription(state.Weather.WeatherCode)),
				fmt.Sprintf("体感 %s°C  今日 %s–%s°C  降雨 %d%%", rounded(state.Weather.ApparentTemperature), rounded(today.TemperatureMin), rounded(today.TemperatureMax), today.PrecipitationMax),
			)
			if len(state.Weather.Days) > 1 {
				tomorrow := state.Weather.Days[1]
				lines = append(lines, fmt.Sprintf("明日 %s–%s°C  %s  降雨 %d%%", rounded(tomorrow.TemperatureMin), rounded(tomorrow.TemperatureMax), weatherDescription(tomorrow.WeatherCode), tomorrow.PrecipitationMax))
			}
		} else {
			lines = append(lines, fmt.Sprintf("天气 · %s · 等待首次更新", state.Config.LocationName))
		}
	} else {
		lines = append(lines, "天气尚未设置 · 请在网页面板搜索城市")
	}
	lines = append(lines, separator)

	eligible := eligibleMemos(state, now)
	current, _ := activeMemo(state, now)
	if current == nil {
		lines = append(lines,
			"MEMO · 暂无备忘",
			"",
			"从手机或电脑打开：",
			boardURL(ip),
		)
	} else {
		position := 1
		for index := range eligible {
			if eligible[index].ID == current.ID {
				position = index + 1
				break
			}
		}
		lines = append(lines,
			fmt.Sprintf("MEMO  %d / %d  %s", position, len(eligible), priorityLabel(current.Priority)),
			"",
			truncateRunes(current.Text, 520),
		)
		if current.ExpiresAt != nil {
			expires := displayTime(*current.ExpiresAt, state.Config.Timezone)
			lines = append(lines, "", fmt.Sprintf("有效至 %02d月%02d日 %02d:%02d", expires.Month(), expires.Day(), expires.Hour(), expires.Minute()))
		}
	}

	lines = append(lines, "", separator)
	if len(eligible) > 1 {
		lines = append(lines, fmt.Sprintf("每 %d 分钟轮换 · 网页面板可立即切换", state.Config.RotationMinutes))
	}
	statusParts := []string{boardURL(ip)}
	if battery != "" {
		statusParts = append(statusParts, "电量 "+battery+"%")
	}
	lines = append(lines, strings.Join(statusParts, " · "), fmt.Sprintf("屏幕更新 %02d:%02d", now.Hour(), now.Minute()))
	return strings.Join(lines, "\n")
}

func displayTime(value time.Time, timezone string) time.Time {
	if timezone == "" {
		return value
	}
	location, err := time.LoadLocation(timezone)
	if err != nil {
		return value
	}
	return value.In(location)
}

func rounded(value float64) string {
	return fmt.Sprintf("%.0f", math.Round(value))
}

func priorityLabel(priority int) string {
	switch priority {
	case 2:
		return "[紧急]"
	case 1:
		return "[重要]"
	default:
		return "[普通]"
	}
}

func truncateRunes(value string, maximum int) string {
	runes := []rune(value)
	if len(runes) <= maximum {
		return value
	}
	return string(runes[:maximum]) + "…"
}

func boardURL(ip string) string {
	if ip == "" {
		return "Wi-Fi 正在连接"
	}
	return "http://" + ip + ":8787"
}

func readBattery(parent context.Context) string {
	ctx, cancel := context.WithTimeout(parent, 2*time.Second)
	defer cancel()
	output, err := exec.CommandContext(ctx, "lipc-get-prop", "com.lab126.powerd", "battLevel").Output()
	if err != nil {
		return ""
	}
	value := strings.TrimSpace(string(output))
	for _, char := range value {
		if char < '0' || char > '9' {
			return ""
		}
	}
	return value
}

func (a *app) returnToKindleHome() {
	// Give the HTTP response enough time to reach the browser before this
	// process removes its own firewall rule and exits.
	time.Sleep(time.Second)
	_ = exec.Command("iptables", "-D", "INPUT", "-i", "wlan0", "-p", "tcp", "--dport", "8787", "-j", "ACCEPT").Run()
	_ = exec.Command("lipc-set-prop", "com.lab126.powerd", "preventScreenSaver", "0").Run()
	_ = exec.Command(a.cfg.fbinkPath, "-k").Run()
	_ = os.Remove(a.cfg.pidFile)

	command := exec.Command("start", "lab126_gui")
	command.Dir = "/"
	output, err := command.CombinedOutput()
	if err != nil && !strings.Contains(strings.ToLower(string(output)), "already") {
		// Legacy fallback; PW2 firmware 5.12 uses Upstart, but retaining this
		// path makes recovery safer if the service name differs.
		fallback := exec.Command("/etc/init.d/framework", "start")
		fallback.Dir = "/"
		if fallbackErr := fallback.Run(); fallbackErr != nil {
			_ = a.render(context.Background(), "Tito KPW Board\n\n返回首页失败\n请长按电源键重启 Kindle")
			return
		}
	}
	os.Exit(0)
}
