package core

import (
	"context"
	"io"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"github.com/chethober/xtune/pkg/protocols"
)

func TestChosenAutoCap(t *testing.T) {
	p := &Profile{}
	for i := 0; i < 8; i++ {
		id := string(rune('a' + i))
		p.Configs = append(p.Configs, protocols.ClientEntry{ID: id, Engine: "xray", Outbound: J{"protocol": "freedom"}})
	}
	out, err := chosen(p, Options{})
	if err != nil {
		t.Fatal(err)
	}
	if len(out) != autoPoolCap {
		t.Fatalf("auto loaded %d configs, want %d", len(out), autoPoolCap)
	}
	if out[0].ID != "a" || out[4].ID != "e" {
		t.Fatalf("kept the first ranked configs: %v", idsOf(out))
	}
	pool := []string{"h", "g", "f", "e", "d", "c"}
	out, err = chosen(p, Options{Pool: pool})
	if err != nil {
		t.Fatal(err)
	}
	if len(out) != autoPoolCap || out[0].ID != "h" || out[4].ID != "d" {
		t.Fatalf("pool cap: %v", idsOf(out))
	}
	out, err = chosen(p, Options{Selected: "h"})
	if err != nil || len(out) != 1 || out[0].ID != "h" {
		t.Fatalf("a selected config is not capped: %v %v", out, err)
	}
}

func idsOf(cs []protocols.ClientEntry) []string {
	var out []string
	for _, c := range cs {
		out = append(out, c.ID)
	}
	return out
}

func TestEvictJobs(t *testing.T) {
	jobsMu.Lock()
	jobs = map[string]*Job{}
	jobsMu.Unlock()
	now := time.Now()

	running := &Job{ID: "run"}
	old := &Job{ID: "old", Done: true, finishedAt: now.Add(-jobTTL - time.Minute)}
	jobsMu.Lock()
	jobs[running.ID] = running
	jobs[old.ID] = old
	for i := 0; i < maxFinishedJobs+3; i++ {
		id := "f" + string(rune('a'+i))
		jobs[id] = &Job{ID: id, Done: true, finishedAt: now.Add(time.Duration(i) * time.Second)}
	}
	evictJobsLocked(now)
	_, keepRun := jobs["run"]
	_, keepOld := jobs["old"]
	n := 0
	for _, j := range jobs {
		if j.Done {
			n++
		}
	}
	jobsMu.Unlock()
	if !keepRun {
		t.Fatal("evicted a running job")
	}
	if keepOld {
		t.Fatal("kept a job past the TTL")
	}
	if n != maxFinishedJobs {
		t.Fatalf("kept %d finished jobs, want %d", n, maxFinishedJobs)
	}
}

type stubDialer struct {
	n atomic.Int32
}

func (s *stubDialer) DialContext(context.Context, string, string) (net.Conn, error) {
	s.n.Add(1)
	a, b := net.Pipe()
	go func() { io.Copy(io.Discard, b); b.Close() }()
	return a, nil
}

func TestLiveLocalIdle(t *testing.T) {
	var starts, stops atomic.Int32
	d := &stubDialer{}
	l := &liveLocal{
		open: func() (Dialer, func(), error) {
			starts.Add(1)
			return d, func() { stops.Add(1) }, nil
		},
		last: time.Now(),
	}
	c, err := l.DialContext(context.Background(), "tcp", "example:1")
	if err != nil {
		t.Fatal(err)
	}
	if starts.Load() != 1 {
		t.Fatalf("starts %d", starts.Load())
	}
	l.maybeIdle(time.Millisecond)
	if stops.Load() != 0 {
		t.Fatal("tore down a tunnel that still had an open connection")
	}
	c.Close()
	time.Sleep(5 * time.Millisecond)
	l.maybeIdle(time.Millisecond)
	if stops.Load() != 1 {
		t.Fatalf("idle tunnel was not closed: stops=%d", stops.Load())
	}
	c, err = l.DialContext(context.Background(), "tcp", "example:1")
	if err != nil {
		t.Fatal(err)
	}
	c.Close()
	if starts.Load() != 2 {
		t.Fatalf("did not re-dial after idle close: starts=%d", starts.Load())
	}
	l.close()
}
