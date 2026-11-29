package main

import (
	"fmt"
	"io"
	"sort"
	"strings"
	"sync"
)

// liveBoard is the tune's leaderboard on a terminal: a short table redrawn as variants finish.
type liveBoard struct {
	mu      sync.Mutex
	w       io.Writer
	painted int
	total   int
	phase   string
	rows    map[string]TuneEvent
	order   []string
}

func newLiveBoard(w io.Writer) *liveBoard {
	return &liveBoard{w: w, rows: map[string]TuneEvent{}, phase: "screen"}
}

func (b *liveBoard) add(e TuneEvent) {
	b.mu.Lock()
	defer b.mu.Unlock()
	switch e.Event {
	case "plan":
		b.total = e.Total
		b.phase = "screen"
	case "screen", "benchmark":
		if e.Event == "benchmark" {
			b.phase = "benchmark"
		}
		if e.Label == "" {
			return
		}
		if _, ok := b.rows[e.Label]; !ok {
			b.order = append(b.order, e.Label)
		}
		b.rows[e.Label] = e
	default:
		return
	}
	b.paint()
}

func (b *liveBoard) paint() {
	type row struct {
		e     TuneEvent
		score float64
	}
	var rows []row
	done := 0
	for _, label := range b.order {
		e := b.rows[label]
		if e.State != "testing" && e.Event != "" {
			done++
		}
		sc := 0.0
		if e.State != "skipped" && e.N > 0 && e.OK > 0 {
			warm := float64(e.Warm)
			if e.Warm < 0 {
				warm = 3000
			}
			rel := float64(e.OK) / float64(e.N)
			sc = rel * rel * (e.Down + 0.5*e.Up + 3000/(warm+100))
		}
		rows = append(rows, row{e, sc})
	}
	sort.SliceStable(rows, func(i, j int) bool { return rows[i].score > rows[j].score })
	if len(rows) > 8 {
		rows = rows[:8]
	}
	phase := "screening"
	if b.phase == "benchmark" {
		phase = "benchmark"
	}
	total := b.total
	if total == 0 {
		total = len(b.order)
	}
	var lines []string
	lines = append(lines, fmt.Sprintf("  %-10s %d / %d", phase, done, total))
	if len(rows) == 0 {
		lines = append(lines, "  …")
	}
	for i, r := range rows {
		mark := "·"
		switch {
		case r.e.State == "skipped":
			mark = "-"
		case r.e.OK > 0:
			mark = "+"
		case r.e.N > 0:
			mark = "x"
		}
		extra := ""
		if r.e.Down > 0 {
			extra = fmt.Sprintf("  %5.1f Mbps", r.e.Down)
		} else if r.e.Warm > 0 {
			extra = fmt.Sprintf("  %4d ms", r.e.Warm)
		} else if r.e.State == "skipped" {
			extra = "  family blocked"
		}
		label := r.e.Label
		if len(label) > 52 {
			label = label[:51] + "…"
		}
		lines = append(lines, fmt.Sprintf("  %d %s %-52s%s", i+1, mark, label, extra))
	}
	var buf strings.Builder
	if b.painted > 0 {
		fmt.Fprintf(&buf, "\033[%dA\033[J", b.painted)
	}
	for _, l := range lines {
		buf.WriteString(l)
		buf.WriteByte('\n')
	}
	fmt.Fprint(b.w, buf.String())
	b.painted = len(lines)
}
