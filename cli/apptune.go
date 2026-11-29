package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/chethober/xtune/pkg/protocols"
	"github.com/chethober/xtune/pkg/remote"
	"github.com/chethober/xtune/pkg/state"
)

// Tuning from the xtune app: the app holds the server's SSH login but no Xray binary of its own to
// drive, and it is on the network that matters (its user's). So the server starts the test matrix
// itself (`xtune tune --prepare`, no measuring) and prints it as a client profile, one config per
// variant; the app measures every config with its own engine and sends back a report, which
// `xtune deploy REPORT` deploys as it would a tester's.

// TestProfile is a prepared tune as the app measures it. Each config's Key is its variant's label,
// which the report's results carry back.
type TestProfile struct {
	ID      string                  `json:"id"`
	Expires int64                   `json:"expires"`
	Profile protocols.ClientProfile `json:"profile"`
	Skipped []string                `json:"skipped,omitempty"` // variants an app cannot measure
}

// prepareTune runs on the server: it starts the test matrix for the protocols asked for (and the
// deployed ones) and prints its TestProfile on stdout. Progress goes to stderr.
func prepareTune(c connFlags, o TuneOpts, set map[string]bool) error {
	if *c.host != "" || *c.profile != "" || !remote.Installed() {
		return errors.New("tune --prepare runs on the server (the xtune app calls it over SSH); on a computer, run xtune tune")
	}
	r, err := remote.OpenLocal()
	if err != nil {
		return err
	}
	defer r.Close()
	old, err := state.Load(r)
	if err != nil {
		return err
	}
	if old != nil {
		r.Conn.Host = old.Host // the address clients reach, not this machine's host name
	} else if o.Address != "" {
		r.Conn.Host = o.Address // first tune: nothing is deployed yet, the app says where clients dial
	}
	o.inherit(old, set)
	o.Prepare, o.KeepTest = true, true
	o.CleanIPs = 0 // edge IPs are chosen from the measuring network, which is the app's
	o.Network = orStr(o.Network, "app")
	o.Out = filepath.Join(os.TempDir(), "xtune-prepare")
	o.Cloudflare = orStr(os.Getenv("XTUNE_CLOUDFLARE_TOKEN"), old.Cloudflare.Token)
	if o.Cloudflare == "" && slices.Contains(o.Protocols, "worker") {
		o.Protocols = slices.DeleteFunc(o.Protocols, func(p string) bool { return p == "worker" })
		fmt.Fprintln(os.Stderr, "[!] the Worker relay needs a Cloudflare token (xtune cloudflare token); skipping it")
	}
	o.XrayBin = remote.Dir + "/xray"
	if _, err := os.Stat(o.XrayBin); err != nil {
		if o.XrayBin, err = EnsureLocalXray("", r, func(s string) { fmt.Fprintln(os.Stderr, s) }); err != nil {
			return err
		}
	}
	// everything Tune and its helpers print is progress: keep stdout for the profile
	out := os.Stdout
	os.Stdout = os.Stderr
	defer func() { os.Stdout = out }()
	o.Log = func(s string) { fmt.Fprintln(os.Stderr, s) }
	res, err := Tune(r, o)
	if err != nil {
		r.Helper("stop-test")
		return err
	}
	tp, err := PrepareProfile(r, res, o)
	if err != nil {
		r.Helper("stop-test")
		return err
	}
	b, _ := json.Marshal(tp)
	_, err = fmt.Fprintln(out, string(b))
	return err
}

// PrepareProfile keeps the prepared tune on the server for the deploy, like Share, and returns
// what the app measures.
func PrepareProfile(r *remote.Server, res *TuneResult, o TuneOpts) (*TestProfile, error) {
	now := time.Now()
	p := Pending{ID: randHex(8), Created: now.Unix(), Network: o.Network, Prepared: true, State: res.State, Variants: res.All}
	b, _ := json.Marshal(p)
	if err := r.Upload(pendingFile, b, "600"); err != nil {
		return nil, err
	}
	tp := testProfile(p.ID, now.Add(testLifetime).Unix(), res.State, res.User, res.All)
	raw, _ := json.Marshal(tp)
	if err := r.Upload(profileFile, raw, "600"); err != nil {
		return nil, err
	}
	return tp, nil
}

// profileFile is the prepared tune as the app measures it, so another phone can join without
// starting the test again.
const profileFile = remote.Dir + "/test-profile.json"

// reportsFile is every network's report of the tune waiting on the server, until it is deployed.
const reportsFile = remote.Dir + "/tune-reports.json"

// testProfile is the variants as configs for user u (the test user), each keyed by its label.
func testProfile(id string, expires int64, st *state.State, u state.User, vs []*Variant) *TestProfile {
	tp := &TestProfile{ID: id, Expires: expires, Profile: protocols.ClientProfile{V: protocols.ClientProfileVersion,
		Name: "xtune test", User: u.Name, Country: st.Country, Probe: protocols.ProbeURL}}
	for i, v := range vs {
		if v.Entry.HandshakeOnly() { // OpenVPN and IKEv2 run in other apps
			tp.Skipped = append(tp.Skipped, v.Label)
			continue
		}
		tag := "proxy-" + strconv.Itoa(i)
		c, ok := protocols.ClientEntryFor(st, v.Entry, u, v.K, tag)
		if !ok {
			tp.Skipped = append(tp.Skipped, v.Label)
			continue
		}
		c.ID, c.Key, c.Name = v.Entry.ID+"#"+strconv.Itoa(i), v.Label, v.Label
		tp.Profile.Configs = append(tp.Profile.Configs, c)
	}
	tp.Profile.Frag = protocols.FragOutbounds(protocols.ConfigFrags(tp.Profile.Configs)...)
	return tp
}

// attachTune prints the tune already waiting on this server, for another phone on another network.
func attachTune() error {
	r, err := remote.OpenLocal()
	if err != nil {
		return err
	}
	defer r.Close()
	p, err := loadPending(r)
	if err != nil {
		return err
	}
	if time.Since(time.Unix(p.Created, 0)) > testLifetime {
		return errors.New("the test on the server expired (it runs for two hours): start a new tune")
	}
	out, err := r.Root("cat " + profileFile + " 2>/dev/null || true")
	if err != nil {
		return err
	}
	if strings.TrimSpace(out) == "" {
		return errors.New("the tune waiting on the server has no profile the app can measure: start it again")
	}
	fmt.Println(strings.TrimSpace(out))
	return nil
}

// saveTuneReport stores one network's measurements of the waiting tune. The deploy reads them all.
func saveTuneReport() error {
	raw, err := io.ReadAll(os.Stdin)
	if err != nil {
		return err
	}
	var rep NetReport
	if err := json.Unmarshal(raw, &rep); err != nil || rep.ID == "" {
		return errors.New("the report is not a tune report")
	}
	r, err := remote.OpenLocal()
	if err != nil {
		return err
	}
	defer r.Close()
	have := loadSavedReports(r)
	var keep []*NetReport
	for _, old := range have {
		if old.ID == rep.ID && old.Network == rep.Network && old.ASN == rep.ASN {
			continue
		}
		keep = append(keep, old)
	}
	keep = append(keep, &rep)
	b, _ := json.Marshal(keep)
	return r.Upload(reportsFile, b, "600")
}

// waitingTune prints the tune waiting to be deployed, and which networks have measured it.
func waitingTune() error {
	r, err := remote.OpenLocal()
	if err != nil {
		return err
	}
	defer r.Close()
	out := map[string]any{"id": ""}
	p, err := loadPending(r)
	if err == nil && time.Since(time.Unix(p.Created, 0)) <= testLifetime {
		var nets []map[string]string
		for _, rep := range loadSavedReports(r) {
			if rep.ID != p.ID {
				continue
			}
			nets = append(nets, map[string]string{"name": rep.Network, "asn": rep.ASN})
		}
		out = map[string]any{"id": p.ID, "expires": time.Unix(p.Created, 0).Add(testLifetime).Unix(), "networks": nets}
	}
	b, _ := json.Marshal(out)
	fmt.Println(string(b))
	return nil
}

// loadSavedReports reads the reports phones have sent for the tune that is waiting.
func loadSavedReports(r *remote.Server) []*NetReport {
	out, err := r.Root("cat " + reportsFile + " 2>/dev/null || true")
	if err != nil || strings.TrimSpace(out) == "" {
		return nil
	}
	var reps []*NetReport
	if json.Unmarshal([]byte(out), &reps) != nil {
		return nil
	}
	return reps
}

// discardTest stops a prepared or shared test on this server and forgets it.
func discardTest() error {
	r, err := remote.OpenLocal()
	if err != nil {
		return err
	}
	defer r.Close()
	if _, err := r.Root("rm -f " + remote.Quote(pendingFile) + " " + remote.Quote(profileFile) + " " + remote.Quote(reportsFile)); err != nil {
		return err
	}
	_, err = r.Helper("stop-test")
	if err == nil {
		fmt.Println("test stopped")
	}
	return err
}

// withFamilies adds, for each protocol family the chosen configs lack, the best of that family
// that worked on some network: a server tuned with SSH or AmneziaWG keeps one, like a single
// network's deploy does (deployChoice).
func withFamilies(chosen, vs []*Variant, nets []netScores) []*Variant {
	have := map[string]bool{}
	for _, v := range chosen {
		have[v.Entry.Family()] = true
	}
	total := func(v *Variant) float64 {
		t := 0.0
		for _, ns := range nets {
			t += ns.Score[v.Label]
		}
		return t
	}
	best := map[string]*Variant{}
	var order []string
	for _, v := range vs {
		f := v.Entry.Family()
		if f == "" || have[f] || total(v) <= 0 {
			continue
		}
		if b, ok := best[f]; !ok || total(v) > total(b) {
			if !ok {
				order = append(order, f)
			}
			best[f] = v
		}
	}
	for _, f := range order {
		chosen = append(chosen, best[f])
	}
	return chosen
}
