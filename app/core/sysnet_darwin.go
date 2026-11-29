//go:build darwin

package core

import (
	"errors"
	"fmt"
	"net/netip"
	"os/exec"
	"strings"
)

func run(name string, args ...string) error {
	out, err := exec.Command(name, args...).CombinedOutput()
	if err != nil {
		return fmt.Errorf("%s: %v: %s", name, err, strings.TrimSpace(string(out)))
	}
	return nil
}

// setSystemProxy points every enabled network service at the local ports. The process is already
// running as root (the app asks once); turning the proxy off again restores each service's bypass list.
func setSystemProxy(httpPort, socksPort int) (func(), error) {
	out, err := exec.Command("networksetup", "-listallnetworkservices").Output()
	if err != nil {
		return nil, fmt.Errorf("networksetup: %w", err)
	}
	lines := strings.Split(strings.TrimSpace(string(out)), "\n")
	if len(lines) > 0 {
		lines = lines[1:] // the asterisk explanation
	}
	http, socks := fmt.Sprint(httpPort), fmt.Sprint(socksPort)
	type saved struct {
		name   string
		bypass string
	}
	var on []saved
	for _, s := range lines {
		s = strings.TrimSpace(s)
		if s == "" || strings.HasPrefix(s, "*") {
			continue
		}
		bypass, _ := exec.Command("networksetup", "-getproxybypassdomains", s).Output()
		if err := run("networksetup", "-setwebproxy", s, "127.0.0.1", http); err != nil {
			continue
		}
		if err := run("networksetup", "-setsecurewebproxy", s, "127.0.0.1", http); err != nil {
			continue
		}
		if err := run("networksetup", "-setsocksfirewallproxy", s, "127.0.0.1", socks); err != nil {
			continue
		}
		_ = run("networksetup", "-setwebproxystate", s, "on")
		_ = run("networksetup", "-setsecurewebproxystate", s, "on")
		_ = run("networksetup", "-setsocksfirewallproxystate", s, "on")
		_ = run("networksetup", "-setproxybypassdomains", s, "127.0.0.1", "localhost", "*.local")
		on = append(on, saved{s, string(bypass)})
	}
	if len(on) == 0 {
		return nil, errors.New("could not set the system proxy")
	}
	return func() {
		for _, s := range on {
			_ = run("networksetup", "-setwebproxystate", s.name, "off")
			_ = run("networksetup", "-setsecurewebproxystate", s.name, "off")
			_ = run("networksetup", "-setsocksfirewallproxystate", s.name, "off")
			restoreBypass(s.name, s.bypass)
		}
	}, nil
}

func restoreBypass(service, previous string) {
	if strings.Contains(previous, "aren't any") || strings.TrimSpace(previous) == "" {
		_ = run("networksetup", "-setproxybypassdomains", service, "Empty")
		return
	}
	var domains []string
	for _, line := range strings.Split(previous, "\n") {
		if line = strings.TrimSpace(line); line != "" {
			domains = append(domains, line)
		}
	}
	if len(domains) > 0 {
		_ = run("networksetup", append([]string{"-setproxybypassdomains", service}, domains...)...)
	}
}

func setRoutes(tun string, bypass []netip.Addr) (func(), error) {
	return nil, errors.New("whole-device mode is not available on macOS yet: use proxy mode")
}

func enableKillSwitch() (func(), error) {
	return nil, errors.New("the kill switch is not available on macOS yet")
}
