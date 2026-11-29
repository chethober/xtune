package core

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"net"
	"net/netip"
	"strings"
	"sync"
	"time"

	"github.com/chethober/xtune/pkg/protocols"
)

// Clean addresses: on many networks only some of Cloudflare's edge answers, and which part
// differs by ISP. A tune from this device scans from here — the network that matters — and
// measures the CDN and Worker configs through the best few, with the domain kept as SNI.

var cfRanges = []string{
	"173.245.48.0/20", "103.21.244.0/22", "103.22.200.0/22", "103.31.4.0/22", "141.101.64.0/18",
	"108.162.192.0/18", "190.93.240.0/20", "188.114.96.0/20", "197.234.240.0/22", "198.41.128.0/17",
	"162.158.0.0/15", "104.16.0.0/13", "104.24.0.0/14", "172.64.0.0/13", "131.0.72.0/22",
}

// edgeIP is one Cloudflare address that answered from this device.
type edgeIP struct {
	IP string
	Ms int
}

// scanEdges tries a sample of Cloudflare's ranges and returns the ones that answer best.
func scanEdges(ctx context.Context, host string, port, samples, keep int) []edgeIP {
	if samples <= 0 {
		samples = 48
	}
	if keep <= 0 {
		keep = 3
	}
	if port == 0 {
		port = 443
	}
	ips := sampleEdges(samples)
	first := probeEdges(ctx, host, port, ips, 1)
	if len(first) == 0 || ctx.Err() != nil {
		return nil
	}
	n := 3 * keep
	if n > len(first) {
		n = len(first)
	}
	var top []string
	for _, c := range first[:n] {
		top = append(top, c.IP)
	}
	best := probeEdges(ctx, host, port, top, 2)
	var out []edgeIP
	for _, c := range best {
		if len(out) >= keep {
			break
		}
		if c.Ms >= 0 {
			out = append(out, c)
		}
	}
	return out
}

func sampleEdges(n int) []string {
	var ps []netip.Prefix
	for _, r := range cfRanges {
		ps = append(ps, netip.MustParsePrefix(r))
	}
	rnd := rand.New(rand.NewPCG(uint64(time.Now().UnixNano()), 9))
	seen := map[[3]byte]bool{}
	var out []string
	for tries := 0; len(out) < n && tries < n*20; tries++ {
		p := ps[rnd.IntN(len(ps))]
		a := p.Addr().As4()
		base := uint32(a[0])<<24 | uint32(a[1])<<16 | uint32(a[2])<<8 | uint32(a[3])
		size := uint32(1) << (32 - p.Bits())
		v := base + rnd.Uint32N(size)
		if b := byte(v); b == 0 || b == 255 {
			continue
		}
		ip := netip.AddrFrom4([4]byte{byte(v >> 24), byte(v >> 16), byte(v >> 8), byte(v)})
		k := [3]byte{byte(v >> 24), byte(v >> 16), byte(v >> 8)}
		if seen[k] {
			continue
		}
		seen[k] = true
		out = append(out, ip.String())
	}
	return out
}

func probeEdges(ctx context.Context, host string, port int, ips []string, rounds int) []edgeIP {
	res := make([]edgeIP, len(ips))
	var wg sync.WaitGroup
	sem := make(chan struct{}, 16)
	for i, ip := range ips {
		wg.Add(1)
		sem <- struct{}{}
		go func(i int, ip string) {
			defer wg.Done()
			defer func() { <-sem }()
			c := edgeIP{IP: ip, Ms: -1}
			var sum, n int
			for range rounds {
				if ctx.Err() != nil {
					break
				}
				cctx, cancel := context.WithTimeout(ctx, 2*time.Second)
				t0 := time.Now()
				err := edgeProbe(cctx, ip, port, host)
				cancel()
				if err == nil {
					n++
					sum += int(time.Since(t0).Milliseconds())
				}
			}
			if n > 0 {
				c.Ms = sum / n
			}
			res[i] = c
		}(i, ip)
	}
	wg.Wait()
	var ok []edgeIP
	for _, c := range res {
		if c.Ms >= 0 {
			ok = append(ok, c)
		}
	}
	for i := 1; i < len(ok); i++ {
		for j := i; j > 0 && ok[j].Ms < ok[j-1].Ms; j-- {
			ok[j], ok[j-1] = ok[j-1], ok[j]
		}
	}
	return ok
}

func edgeProbe(ctx context.Context, ip string, port int, host string) error {
	var d net.Dialer
	c, err := d.DialContext(ctx, "tcp", net.JoinHostPort(ip, fmt.Sprint(port)))
	if err != nil {
		return err
	}
	defer c.Close()
	if dl, ok := ctx.Deadline(); ok {
		c.SetDeadline(dl)
	}
	tc := tls.Client(c, &tls.Config{ServerName: host, NextProtos: []string{"http/1.1"}, MinVersion: tls.VersionTLS12})
	if err := tc.HandshakeContext(ctx); err != nil {
		return err
	}
	fmt.Fprintf(tc, "GET /cdn-cgi/trace HTTP/1.1\r\nHost: %s\r\nUser-Agent: xtune\r\nConnection: close\r\n\r\n", host)
	return traceOK(io.LimitReader(tc, 8<<10))
}

func traceOK(r io.Reader) error {
	sc := bufio.NewScanner(r)
	first := true
	ok := false
	for sc.Scan() {
		line := sc.Text()
		if first && !strings.Contains(line, " 200 ") {
			return fmt.Errorf("answered %q", line)
		}
		first = false
		if strings.HasPrefix(line, "colo=") || strings.HasPrefix(line, "fl=") || strings.HasPrefix(line, "ip=") {
			ok = true
		}
	}
	if !ok {
		return errors.New("not a Cloudflare edge answer")
	}
	return nil
}

// addCleanIPConfigs clones the plainest CDN and Worker config through each edge that answered.
func addCleanIPConfigs(ctx context.Context, p *Profile) []protocols.ClientEntry {
	type dest struct {
		host, port string
		best       int
		simple     int
	}
	best := map[string]*dest{}
	for i, c := range p.Configs {
		host, port, ok := edgeOf(c)
		if !ok {
			continue
		}
		id := entryOf(c.ID)
		s := labelSimple(c.Key)
		d := best[id]
		if d == nil || s < d.simple {
			best[id] = &dest{host: host, port: port, best: i, simple: s}
		}
	}
	scanned := map[string][]edgeIP{}
	var out []protocols.ClientEntry
	for _, d := range best {
		k := d.host + ":" + d.port
		ips, ok := scanned[k]
		if !ok {
			port := 443
			fmt.Sscan(d.port, &port)
			ips = scanEdges(ctx, d.host, port, 48, 3)
			scanned[k] = ips
		}
		for _, ip := range ips {
			out = append(out, retarget(p.Configs[d.best], ip.IP))
		}
	}
	return out
}

func edgeOf(c protocols.ClientEntry) (host, port string, ok bool) {
	if !strings.HasPrefix(c.Kind, "cdn") && !strings.HasPrefix(c.Kind, "worker") {
		return "", "", false
	}
	if c.Server == "" || net.ParseIP(c.Server) != nil {
		return "", "", false
	}
	port = "443"
	if p := outboundPort(c.Outbound); p > 0 && !strings.HasPrefix(c.Kind, "worker") {
		port = fmt.Sprint(p)
	}
	return c.Server, port, true
}

func outboundPort(ob protocols.J) int {
	if ob == nil {
		return 0
	}
	settings, _ := ob["settings"].(map[string]any)
	if settings == nil {
		return 0
	}
	for _, key := range []string{"vnext", "servers"} {
		arr, _ := settings[key].([]any)
		if len(arr) == 0 {
			continue
		}
		m, _ := arr[0].(map[string]any)
		if m == nil {
			continue
		}
		switch p := m["port"].(type) {
		case float64:
			return int(p)
		case int:
			return p
		}
	}
	return 0
}

func retarget(c protocols.ClientEntry, ip string) protocols.ClientEntry {
	raw, _ := json.Marshal(c)
	var out protocols.ClientEntry
	json.Unmarshal(raw, &out)
	old := out.Server
	out.Server = ip
	out.ID += "@" + strings.ReplaceAll(ip, ".", "-")
	out.Key += " ip=" + ip
	out.Name = strings.TrimSpace(out.Name + " " + ip)
	rewriteDial(out.Outbound, old, ip)
	if out.SSH != nil && out.SSH.Host == old {
		out.SSH.Host = ip
	}
	return out
}

func rewriteDial(ob protocols.J, old, ip string) {
	if ob == nil {
		return
	}
	settings, _ := ob["settings"].(map[string]any)
	if settings == nil {
		return
	}
	for _, key := range []string{"vnext", "servers"} {
		arr, _ := settings[key].([]any)
		if len(arr) == 0 {
			continue
		}
		m, _ := arr[0].(map[string]any)
		if m == nil {
			continue
		}
		if addr, _ := m["address"].(string); old == "" || addr == old {
			m["address"] = ip
		}
	}
}

// labelSimple is the CLI's preference for plain settings, read back from a variant label.
func labelSimple(label string) int {
	s := 0
	if strings.Contains(label, "frag-") {
		s += 8
	}
	if strings.Contains(label, "fp=") && !strings.Contains(label, "fp=chrome") {
		s += 4
	}
	if strings.Contains(label, "mode=") && !strings.Contains(label, "mode=auto") {
		s += 2
	}
	if strings.Contains(label, "split=") {
		s += 8
	}
	if strings.Contains(label, "mtu=") && !strings.Contains(label, "mtu=1420") {
		s += 2
	}
	if strings.Contains(label, " ip=") || strings.Contains(label, "ip=") && strings.Contains(label, " ") {
		s += 4
	}
	if strings.Contains(label, " h3") || strings.HasSuffix(label, "h3") {
		s += 2
	}
	return s
}

func entryOf(id string) string {
	base, _, _ := strings.Cut(id, "#")
	base, _, _ = strings.Cut(base, "@")
	return base
}
