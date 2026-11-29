package core

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/chethober/xtune/pkg/protocols"
	"github.com/chethober/xtune/pkg/remote"
)

// Tuning a server from the app. The server starts its test matrix (`xtune tune --prepare`) and
// hands it over as a client profile, one config per variant; this device measures every one
// from its own network, which is the network that matters; the server then deploys the best
// (`xtune deploy REPORT`), keeping users and their links.

// TuneOptions is what the operator chose.
type TuneOptions struct {
	Protocols []string `json:"protocols,omitempty"` // ssh, dnstt, mtproto, awg, trojan, worker (with the deployed ones)
	Depth     string   `json:"depth,omitempty"`     // smart (default) | deep
	DNSDomain string   `json:"dnsDomain,omitempty"` // the DNS tunnel's zone, delegated to the server
	Zone      string   `json:"zone,omitempty"`      // a Cloudflare zone: the direct and CDN domains get names in it
	Network   string   `json:"network,omitempty"`   // this network's name in the rankings
	Seconds   int      `json:"seconds,omitempty"`   // throughput test of the contenders (default 6)
	Join      bool     `json:"join,omitempty"`      // measure the tune already waiting on the server
}

// testProfile is xtune's TestProfile: the prepared tune as the app measures it.
type testProfile struct {
	ID      string   `json:"id"`
	Expires int64    `json:"expires"`
	Profile Profile  `json:"profile"`
	Skipped []string `json:"skipped,omitempty"`
}

// TuneView is a tune as the app shows it.
type TuneView struct {
	ID       string    `json:"id"`
	Server   string    `json:"server"` // the server's host
	Phase    string    `json:"phase"`  // preparing | measuring | measured | deploying | done | failed | cancelled
	Error    string    `json:"error,omitempty"`
	Failed   string    `json:"failed,omitempty"` // the phase it failed in
	Started  int64     `json:"started"`
	Expires  int64     `json:"expires,omitempty"`
	Total    int       `json:"total"`
	Done     int       `json:"done"`
	Estimate int       `json:"estimateSec,omitempty"`
	Stage    string    `json:"stage,omitempty"`   // scanning | screening | benchmark
	Results  []Result  `json:"results,omitempty"` // best first once measured
	Scores   []float64 `json:"scores,omitempty"`  // Results' scores, same order
	Picks    []Pick    `json:"picks,omitempty"`   // one config per entry, simplest within 10%
	Networks []TuneNet `json:"networks,omitempty"`
	Skipped  []string  `json:"skipped,omitempty"`
	Output   string    `json:"output,omitempty"` // the deploy's
}

// Pick is the variant of one config the deploy would keep: the simplest within 10% of its best.
type Pick struct {
	ID     string  `json:"id"`
	Label  string  `json:"label"`
	Name   string  `json:"name"`
	Family string  `json:"family"`
	State  string  `json:"state"`
	Score  float64 `json:"score"`
	On     bool    `json:"on"`
}

// TuneNet is a network that has already measured the tune waiting on the server.
type TuneNet struct {
	Name string `json:"name"`
	ASN  string `json:"asn,omitempty"`
}

type tuneJob struct {
	mu     sync.Mutex
	view   TuneView
	conn   ServerConn
	opts   TuneOptions
	tp     *testProfile
	cancel context.CancelFunc
}

var (
	tunesMu sync.Mutex
	tunes   = map[string]*tuneJob{}
	tuneSeq int
)

func (t *tuneJob) set(f func(v *TuneView)) {
	t.mu.Lock()
	f(&t.view)
	t.mu.Unlock()
}

func (t *tuneJob) snapshot() TuneView {
	t.mu.Lock()
	defer t.mu.Unlock()
	v := t.view
	v.Results = append([]Result(nil), t.view.Results...)
	v.Scores = append([]float64(nil), t.view.Scores...)
	v.Picks = append([]Pick(nil), t.view.Picks...)
	v.Networks = append([]TuneNet(nil), t.view.Networks...)
	return v
}

var protoOK = map[string]bool{"ssh": true, "dnstt": true, "mtproto": true, "awg": true, "trojan": true, "worker": true}

// prepareArgs is the server command that prepares the tune.
func prepareArgs(o TuneOptions) ([]string, error) {
	if o.Join {
		return []string{"tune", "--attach"}, nil
	}
	args := []string{"tune", "--prepare"}
	depth := o.Depth
	if depth == "" {
		depth = "smart"
	}
	if depth != "smart" && depth != "deep" {
		return nil, fmt.Errorf("depth: smart or deep")
	}
	args = append(args, "--depth", depth)
	var ps []string
	for _, p := range o.Protocols {
		if !protoOK[p] {
			return nil, fmt.Errorf("unknown protocol %q", p)
		}
		ps = append(ps, p)
	}
	if len(ps) > 0 {
		args = append(args, "--protocols", strings.Join(ps, ","))
	}
	if o.DNSDomain != "" {
		if strings.ContainsAny(o.DNSDomain, " /\\'\"") || strings.HasPrefix(o.DNSDomain, "-") {
			return nil, errors.New("the DNS tunnel's zone is a domain name")
		}
		args = append(args, "--dns-domain", o.DNSDomain)
	}
	if o.Zone != "" {
		if strings.ContainsAny(o.Zone, " /\\'\"") || strings.HasPrefix(o.Zone, "-") || !strings.Contains(o.Zone, ".") {
			return nil, errors.New("the Cloudflare zone is a domain name, like example.com")
		}
		args = append(args, "--zone", o.Zone)
	}
	return args, nil
}

// StartTune prepares a tune on c's server and measures it from here. Measuring done, the tune
// waits in "measured" for DeployTune or CancelTune.
func StartTune(c ServerConn, o TuneOptions) (TuneView, error) {
	args, err := prepareArgs(o)
	if err != nil {
		return TuneView{}, err
	}
	if !o.Join && c.Host != "" {
		args = append(args, "--address", c.Host)
	}
	if _, err := server(c); err != nil {
		return TuneView{}, err
	}
	tunesMu.Lock()
	for _, t := range tunes {
		v := t.snapshot()
		if v.Server == c.Host && (v.Phase == "preparing" || v.Phase == "measuring" || v.Phase == "deploying") {
			tunesMu.Unlock()
			return v, errors.New("a tune of this server is already running")
		}
	}
	tuneSeq++
	t := &tuneJob{conn: c, opts: o, view: TuneView{ID: "t" + strconv.Itoa(tuneSeq), Server: c.Host, Phase: "preparing", Started: time.Now().Unix()}}
	tunes[t.view.ID] = t
	tunesMu.Unlock()
	go t.run(args)
	return t.snapshot(), nil
}

func (t *tuneJob) fail(err error) {
	t.set(func(v *TuneView) { v.Failed, v.Phase, v.Error = v.Phase, "failed", err.Error() })
	t.save()
}

func (t *tuneJob) run(args []string) {
	out, err := xtune(t.conn, args...)
	if t.snapshot().Phase == "cancelled" {
		return
	}
	if err != nil {
		t.fail(fmt.Errorf("preparing the test on the server: %w", err))
		return
	}
	var tp testProfile
	line := strings.TrimSpace(out)
	if i := strings.LastIndex(line, "\n{"); i >= 0 {
		line = line[i+1:]
	}
	if err := json.Unmarshal([]byte(line), &tp); err != nil || tp.ID == "" {
		t.fail(errors.New("the server's xtune cannot prepare a tune for the app: update it first (Update → xtune)"))
		return
	}
	if len(tp.Profile.Configs) == 0 {
		t.fail(errors.New("the server prepared nothing this app can measure"))
		xtune(t.conn, "tune", "--discard")
		return
	}
	t.measure(&tp)
}

// measure screens every config, skips the rest of a family once a sample of it fails, then
// benchmarks only the contenders. Clean addresses are scanned from this device first.
func (t *tuneJob) measure(tp *testProfile) {
	ctx, cancel := context.WithCancel(context.Background())
	t.mu.Lock()
	t.tp, t.cancel = tp, cancel
	t.view.Expires, t.view.Skipped = tp.Expires, tp.Skipped
	t.mu.Unlock()
	defer cancel()

	t.set(func(v *TuneView) { v.Phase, v.Stage = "measuring", "scanning" })
	if extra := addCleanIPConfigs(ctx, &tp.Profile); len(extra) > 0 && t.snapshot().Phase != "cancelled" {
		tp.Profile.Configs = append(tp.Profile.Configs, extra...)
	}
	if t.snapshot().Phase == "cancelled" {
		return
	}
	secs := t.opts.Seconds
	if secs == 0 {
		secs = 6
	}
	total := 0
	for _, c := range tp.Profile.Configs {
		if usable(c) || reachOnly(c) {
			total++
		}
	}
	est := total/2 + 12*secs
	if est < 30 {
		est = 30
	}
	t.set(func(v *TuneView) {
		v.Stage, v.Total, v.Estimate, v.Done = "screening", len(tp.Profile.Configs), est, 0
	})
	opts := ProbeOptions{Probes: 3, Seconds: -1, Parallel: 4, TimeoutMs: 8000}
	results := screenConfigs(ctx, &tp.Profile, opts, func(done int, rs []Result) {
		if t.snapshot().Phase == "cancelled" {
			return
		}
		t.set(func(v *TuneView) {
			v.Results, v.Done = append([]Result(nil), rs...), done
		})
	})
	if t.snapshot().Phase == "cancelled" || ctx.Err() != nil {
		return
	}
	t.set(func(v *TuneView) { v.Stage = "benchmark" })
	bench := promote(results)
	var wg sync.WaitGroup
	var mu sync.Mutex
	sem := make(chan struct{}, 3)
	byID := map[string]protocols.ClientEntry{}
	for _, c := range tp.Profile.Configs {
		byID[c.ID] = c
	}
	for _, i := range bench {
		wg.Add(1)
		sem <- struct{}{}
		go func(i int) {
			defer wg.Done()
			defer func() { <-sem }()
			if ctx.Err() != nil {
				return
			}
			mu.Lock()
			base := results[i]
			mu.Unlock()
			r := addThroughput(ctx, &tp.Profile, byID[base.ID], secs, base)
			mu.Lock()
			results[i] = r
			cp := append([]Result(nil), results...)
			mu.Unlock()
			t.set(func(v *TuneView) { v.Results = cp })
		}(i)
	}
	wg.Wait()
	mu.Lock()
	results = append([]Result(nil), results...)
	mu.Unlock()
	if t.snapshot().Phase == "cancelled" {
		return
	}
	sortByScore(results)
	scores := make([]float64, len(results))
	for i, r := range results {
		scores[i] = Score(r)
	}
	picks := picksFrom(tp.Profile.Configs, results)
	t.set(func(v *TuneView) {
		v.Results, v.Done, v.Scores, v.Picks = results, len(results), scores, picks
	})
	t.noteReport()
	if t.snapshot().Phase == "cancelled" {
		return
	}
	t.set(func(v *TuneView) { v.Phase, v.Stage = "measured", "" })
	t.save()
}

// Score is how xtune ranks a measured config: reliability first, then speed and latency.
func Score(r Result) float64 {
	if r.Ok == 0 || r.N == 0 {
		return 0
	}
	rel := float64(r.Ok) / float64(r.N)
	warm := float64(r.Warm)
	if r.Warm < 0 {
		warm = 3000
	}
	return round2(rel * rel * (r.Down + 0.5*r.Up + 3000/(warm+100)))
}

func sortByScore(rs []Result) {
	for i := 1; i < len(rs); i++ { // insertion sort: small, and stable
		for j := i; j > 0 && Score(rs[j]) > Score(rs[j-1]); j-- {
			rs[j], rs[j-1] = rs[j-1], rs[j]
		}
	}
}

// netReport is xtune's NetReport.
type netReport struct {
	ID      string        `json:"id"`
	Network string        `json:"network"`
	ASN     string        `json:"asn,omitempty"`
	ASName  string        `json:"asName,omitempty"`
	Time    int64         `json:"time"`
	Results []checkResult `json:"results"`
	Keep    []string      `json:"keep,omitempty"`
}

type checkResult struct {
	ID    string  `json:"id"`
	Label string  `json:"label"`
	Ok    int     `json:"ok"`
	N     int     `json:"n"`
	Warm  int     `json:"warmMs"`
	Down  float64 `json:"downMbps"`
	Score float64 `json:"score,omitempty"`
}

// report is the measurements as the server's deploy reads them.
func report(id string, n Network, name string, rs []Result, keep []string) netReport {
	rep := netReport{ID: id, Network: orStr(name, orStr(n.Name, "xtune app")), ASN: trimAS(n.ASN), ASName: n.Name, Time: time.Now().Unix(), Keep: keep}
	for _, r := range rs {
		if r.State == "skipped" || r.State == "testing" {
			continue
		}
		entry, _, _ := strings.Cut(r.ID, "#")
		rep.Results = append(rep.Results, checkResult{ID: entry, Label: r.Key, Ok: r.Ok, N: r.N, Warm: r.Warm, Down: r.Down, Score: Score(r)})
	}
	return rep
}

const appReport = remote.Dir + "/app-report.json"

// DeployTune deploys a measured tune. keep lists the variant labels to deploy; empty keep uses n,
// and the server still adds a config for any other network those labels miss.
func DeployTune(id string, n int, keep []string, c ServerConn) (TuneView, error) {
	t := getTune(id)
	if t == nil {
		t = loadTune(id, c.Host)
	}
	if t == nil {
		return TuneView{}, errors.New("no such tune")
	}
	if c.Host != "" {
		t.conn = c
	}
	v := t.snapshot()
	if v.Phase != "measured" {
		return v, fmt.Errorf("the tune is %s, not measured", v.Phase)
	}
	if time.Now().Unix() > v.Expires {
		return v, errors.New("the test on the server expired (it runs for two hours): start a new tune")
	}
	if n <= 0 {
		n = 3
	}
	t.set(func(v *TuneView) { v.Phase = "deploying" })
	go func() {
		defer recovered("deploy a tune")
		netw, _ := CurrentNetwork()
		rep := report(t.tp.ID, netw, t.opts.Network, v.Results, keep)
		b, _ := json.Marshal(rep)
		r, err := server(t.conn)
		if err == nil {
			_, _, err = r.Transport.Exec("umask 077; cat > "+appReport, string(b), true)
		}
		if err != nil {
			t.fail(fmt.Errorf("sending the measurements to the server: %w", err))
			return
		}
		out, err := xtune(t.conn, "deploy", "-n", strconv.Itoa(n), appReport)
		r.Transport.Exec("rm -f "+appReport, "", true)
		t.set(func(v *TuneView) {
			v.Output = out
			if err != nil {
				v.Failed, v.Phase, v.Error = v.Phase, "failed", err.Error()
			} else {
				v.Phase = "done"
			}
		})
		if t.snapshot().Phase == "done" {
			t.forget()
		} else {
			t.save()
		}
	}()
	return t.snapshot(), nil
}

// CancelTune stops a tune and the test on the server.
func CancelTune(id string) error {
	t := getTune(id)
	if t == nil {
		return errors.New("no such tune")
	}
	v := t.snapshot()
	if v.Phase == "deploying" {
		return errors.New("the deploy has started; it cannot be cancelled now")
	}
	t.set(func(v *TuneView) { v.Phase = "cancelled" })
	if t.cancel != nil {
		t.cancel()
	}
	t.forget()
	if v.Phase != "done" && v.Phase != "failed" {
		go xtune(t.conn, "tune", "--discard")
	}
	return nil
}

func getTune(id string) *tuneJob {
	tunesMu.Lock()
	defer tunesMu.Unlock()
	return tunes[id]
}

// TuneStatus is tune id, or with no id the latest tune of host ("" phase when there is none).
// A tune the app closed on is read back, so a measured one can still be deployed.
func TuneStatus(id, host string) TuneView {
	if id != "" {
		if t := getTune(id); t != nil {
			return t.snapshot()
		}
		if t := loadTune(id, ""); t != nil {
			return t.snapshot()
		}
		return TuneView{}
	}
	tunesMu.Lock()
	var last *tuneJob
	for _, t := range tunes {
		if t.view.Server == host && (last == nil || t.view.Started >= last.view.Started) {
			last = t
		}
	}
	tunesMu.Unlock()
	if last == nil {
		if t := loadTune("", host); t != nil {
			return t.snapshot()
		}
		return TuneView{}
	}
	return last.snapshot()
}

// screenConfigs measures whether each config answers. Once a sample of one config fails, the rest
// of its fingerprint sweep is skipped.
func screenConfigs(ctx context.Context, p *Profile, o ProbeOptions, on func(done int, rs []Result)) []Result {
	o.Seconds = -1
	if o.Parallel <= 0 {
		o.Parallel = 4
	}
	if o.Probes <= 0 {
		o.Probes = 3
	}
	results := make([]Result, len(p.Configs))
	groups := map[string][]int{}
	var order []string
	for i, c := range p.Configs {
		results[i] = Result{ID: c.ID, Key: c.Key, Name: c.Name, State: "testing", N: o.Probes, Warm: -1}
		if !usable(c) && !reachOnly(c) {
			results[i].State, results[i].Detail = "skipped", "runs in another app"
			continue
		}
		k := groupKey(c.ID)
		if _, ok := groups[k]; !ok {
			order = append(order, k)
		}
		groups[k] = append(groups[k], i)
	}
	var mu sync.Mutex
	publish := func() {
		if on == nil {
			return
		}
		mu.Lock()
		cp := append([]Result(nil), results...)
		done := 0
		for _, r := range cp {
			if r.State != "testing" {
				done++
			}
		}
		mu.Unlock()
		on(done, cp)
	}
	sem := make(chan struct{}, o.Parallel)
	var wg sync.WaitGroup
	for _, key := range order {
		idxs := groups[key]
		wg.Add(1)
		go func(idxs []int) {
			defer wg.Done()
			n := len(idxs)
			sample := n
			if n > 3 {
				sample = 2
			}
			var inner sync.WaitGroup
			run := func(i int, skip bool) {
				inner.Add(1)
				sem <- struct{}{}
				go func() {
					defer inner.Done()
					defer func() { <-sem }()
					var r Result
					if skip || ctx.Err() != nil {
						mu.Lock()
						r = results[i]
						mu.Unlock()
						r.State, r.Detail = "skipped", "nothing in this family answered"
					} else {
						r = safeProbe(ctx, p, p.Configs[i], o)
					}
					mu.Lock()
					results[i] = r
					mu.Unlock()
					publish()
				}()
			}
			for _, i := range idxs[:sample] {
				run(i, false)
			}
			inner.Wait()
			rest := idxs[sample:]
			skip := len(rest) > 0
			if skip {
				mu.Lock()
				for _, i := range idxs[:sample] {
					if results[i].Ok > 0 {
						skip = false
					}
				}
				mu.Unlock()
			}
			for _, i := range rest {
				run(i, skip)
			}
			inner.Wait()
		}(idxs)
	}
	wg.Wait()
	mu.Lock()
	defer mu.Unlock()
	return append([]Result(nil), results...)
}

func groupKey(id string) string {
	base := entryOf(id)
	if i := strings.Index(id, "@"); i >= 0 {
		return base + id[i:]
	}
	return base
}

// promote is the contenders that get a throughput test: one per config, fragment and mode.
func promote(rs []Result) []int {
	type best struct {
		i, simple, warm int
	}
	g := map[string]best{}
	for i, r := range rs {
		if r.Ok == 0 || r.State == "skipped" {
			continue
		}
		k := benchKey(r.Key)
		s := labelSimple(r.Key)
		warm := r.Warm
		if warm < 0 {
			warm = 1 << 30
		}
		cur, ok := g[k]
		if !ok || warm < cur.warm || (warm == cur.warm && s < cur.simple) {
			g[k] = best{i, s, warm}
		}
	}
	var idxs []int
	for _, b := range g {
		idxs = append(idxs, b.i)
	}
	for i := 1; i < len(idxs); i++ {
		for j := i; j > 0 && rs[idxs[j]].Warm >= 0 && (rs[idxs[j-1]].Warm < 0 || rs[idxs[j]].Warm < rs[idxs[j-1]].Warm); j-- {
			idxs[j], idxs[j-1] = idxs[j-1], idxs[j]
		}
	}
	if len(idxs) > 12 {
		idxs = idxs[:12]
	}
	return idxs
}

func benchKey(label string) string {
	var parts []string
	for _, p := range strings.Fields(label) {
		if strings.HasPrefix(p, "fp=") {
			continue
		}
		parts = append(parts, p)
	}
	return strings.Join(parts, " ")
}

// picksFrom chooses, per config, the simplest variant within 10% of that config's best score.
// The first three, plus one of each family and a CDN config, start selected.
func picksFrom(cfgs []protocols.ClientEntry, rs []Result) []Pick {
	kind := map[string]string{}
	for _, c := range cfgs {
		kind[c.ID] = c.Kind
	}
	best := map[string]float64{}
	grouped := map[string][]Result{}
	var order []string
	for _, r := range rs {
		if r.Ok == 0 {
			continue
		}
		id := entryOf(r.ID)
		if _, ok := grouped[id]; !ok {
			order = append(order, id)
		}
		grouped[id] = append(grouped[id], r)
		if s := Score(r); s > best[id] {
			best[id] = s
		}
	}
	var picks []Pick
	for _, id := range order {
		var chosen Result
		chosenS := 0
		for _, r := range grouped[id] {
			if Score(r) < 0.9*best[id] {
				continue
			}
			s := labelSimple(r.Key)
			if chosen.Key == "" || s < chosenS || (s == chosenS && Score(r) > Score(chosen)) {
				chosen, chosenS = r, s
			}
		}
		if chosen.Key == "" {
			continue
		}
		picks = append(picks, Pick{ID: id, Label: chosen.Key, Name: orStr(chosen.Name, chosen.Key), Family: familyName(kind[chosen.ID], id), State: chosen.State, Score: Score(chosen)})
	}
	for i := 1; i < len(picks); i++ {
		for j := i; j > 0 && picks[j].Score > picks[j-1].Score; j-- {
			picks[j], picks[j-1] = picks[j-1], picks[j]
		}
	}
	seen := map[string]bool{}
	for i := range picks {
		if i < 3 || !seen[picks[i].Family] || picks[i].Family == "cdn" {
			picks[i].On = true
		}
		seen[picks[i].Family] = true
	}
	return picks
}

func familyName(kind, id string) string {
	switch {
	case strings.HasPrefix(kind, "cdn") || strings.HasPrefix(id, "cdn"):
		return "cdn"
	case strings.HasPrefix(kind, "worker") || strings.HasPrefix(id, "worker"):
		return "worker"
	case strings.HasPrefix(kind, "reality") || strings.HasPrefix(id, "r-"):
		return "reality"
	case strings.HasPrefix(kind, "ssh") || strings.HasPrefix(id, "ssh"):
		return "ssh"
	case kind == "hysteria2" || strings.HasPrefix(id, "hy2"):
		return "hysteria2"
	case kind != "":
		return kind
	default:
		return id
	}
}

// noteReport stores this network's measurements on the server so another phone can see them
// before anyone deploys. A server that does not know the command yet is left as it is.
func (t *tuneJob) noteReport() {
	if t.tp == nil {
		return
	}
	v := t.snapshot()
	netw, _ := CurrentNetwork()
	b, _ := json.Marshal(report(t.tp.ID, netw, t.opts.Network, v.Results, nil))
	xtuneIn(t.conn, string(b), "tune", "--save-report")
	if w, err := WaitingTune(t.conn); err == nil && w.ID != "" {
		t.set(func(v *TuneView) { v.Networks = w.Networks })
	}
}

// WaitingTune is the tune a server is holding open, and the networks that have measured it.
func WaitingTune(c ServerConn) (tuneWait, error) {
	out, err := xtune(c, "tune", "--waiting")
	if err != nil {
		return tuneWait{}, err
	}
	line := strings.TrimSpace(out)
	if i := strings.LastIndex(line, "\n{"); i >= 0 {
		line = line[i+1:]
	}
	var w tuneWait
	if err := json.Unmarshal([]byte(line), &w); err != nil || w.ID == "" && !strings.Contains(line, `"id"`) {
		return tuneWait{}, errors.New("no tune is waiting")
	}
	return w, nil
}

type tuneWait struct {
	ID       string    `json:"id"`
	Expires  int64     `json:"expires"`
	Networks []TuneNet `json:"networks"`
}

type storedTune struct {
	View    TuneView    `json:"view"`
	Opts    TuneOptions `json:"opts"`
	Profile testProfile `json:"profile"`
	Host    string      `json:"host"`
}

func tunesPath() string {
	if dataDir == "" {
		return ""
	}
	return filepath.Join(dataDir, "tunes.json")
}

func readStored() []storedTune {
	path := tunesPath()
	if path == "" {
		return nil
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var all []storedTune
	json.Unmarshal(b, &all)
	return all
}

func writeStored(all []storedTune) {
	path := tunesPath()
	if path == "" {
		return
	}
	b, _ := json.Marshal(all)
	os.WriteFile(path, b, 0o600)
}

func (t *tuneJob) save() {
	if tunesPath() == "" || t.tp == nil {
		return
	}
	t.mu.Lock()
	st := storedTune{View: t.view, Opts: t.opts, Profile: *t.tp, Host: t.conn.Host}
	t.mu.Unlock()
	all := readStored()
	replaced := false
	for i := range all {
		if all[i].View.ID == st.View.ID {
			all[i] = st
			replaced = true
		}
	}
	if !replaced {
		all = append(all, st)
	}
	writeStored(all)
}

func (t *tuneJob) forget() {
	if tunesPath() == "" {
		return
	}
	var keep []storedTune
	for _, s := range readStored() {
		if s.View.ID != t.view.ID {
			keep = append(keep, s)
		}
	}
	writeStored(keep)
}

// loadTune reads a tune the process no longer has in memory. One that was still running is
// marked failed: the measurements did not finish, but the server's test is still up to join.
func loadTune(id, host string) *tuneJob {
	var found *storedTune
	for _, s := range readStored() {
		if id != "" && s.View.ID == id || id == "" && host != "" && s.Host == host {
			c := s
			if found == nil || c.View.Started >= found.View.Started {
				found = &c
			}
		}
	}
	if found == nil {
		return nil
	}
	switch found.View.Phase {
	case "preparing", "measuring", "deploying":
		found.View.Failed, found.View.Phase = found.View.Phase, "failed"
		found.View.Error = "the app closed before this finished. The test on the server stays up for two hours: measure this network again."
	}
	tp := found.Profile
	t := &tuneJob{view: found.View, opts: found.Opts, tp: &tp, conn: ServerConn{Host: found.Host}}
	tunesMu.Lock()
	if old := tunes[t.view.ID]; old != nil {
		tunesMu.Unlock()
		return old
	}
	tunes[t.view.ID] = t
	tunesMu.Unlock()
	t.save()
	return t
}

// Update updates xtune or Xray on the server.
func Update(c ServerConn, what string) (string, error) {
	switch what {
	case "xtune":
		return xtune(c, "self-update")
	case "xray":
		return xtune(c, "xray", "update")
	}
	return "", fmt.Errorf("update xtune or xray, not %q", what)
}
