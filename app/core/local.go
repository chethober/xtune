package core

import (
	"context"
	"errors"
	"fmt"
	"net"
	"sync"
	"time"

	"github.com/chethober/xtune/pkg/protocols"
)

// localIdle is how long a local SSH or AmneziaWG tunnel may sit unused before it is closed.
// Observatory probes are at most a minute apart, so a config Auto is still checking stays up;
// a spare "via" hop that nobody dials is released.
var localIdle = 3 * time.Minute

// liveLocal is a Dialer that starts the real tunnel on demand and can drop it when idle.
type liveLocal struct {
	open func() (Dialer, func(), error)

	mu     sync.Mutex
	d      Dialer
	stop   func()
	last   time.Time
	n      int
	closed bool
}

func newLiveLocal(c protocols.ClientEntry) (*liveLocal, error) {
	switch {
	case c.SSH != nil:
		cfg := c.SSH
		return &liveLocal{open: func() (Dialer, func(), error) {
			s := cfg.Session(nil)
			return s, s.Close, nil
		}, last: time.Now()}, nil
	case c.AWG != nil:
		cfg := *c.AWG
		return &liveLocal{open: func() (Dialer, func(), error) {
			a := cfg.Dialer()
			return a, a.Close, nil
		}, last: time.Now()}, nil
	default:
		return nil, fmt.Errorf("%s: not a local engine", c.ID)
	}
}

func (l *liveLocal) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	d, err := l.ensure()
	if err != nil {
		return nil, err
	}
	c, err := d.DialContext(ctx, network, addr)
	if err != nil {
		return nil, err
	}
	l.mu.Lock()
	l.n++
	l.last = time.Now()
	l.mu.Unlock()
	return &idleConn{Conn: c, done: l.release}, nil
}

func (l *liveLocal) ensure() (Dialer, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		return nil, errors.New("closed")
	}
	l.last = time.Now()
	if l.d != nil {
		return l.d, nil
	}
	d, stop, err := l.open()
	if err != nil {
		return nil, err
	}
	l.d, l.stop = d, stop
	return d, nil
}

func (l *liveLocal) release() {
	l.mu.Lock()
	if l.n > 0 {
		l.n--
	}
	l.last = time.Now()
	l.mu.Unlock()
}

func (l *liveLocal) maybeIdle(timeout time.Duration) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed || l.d == nil || l.n > 0 || time.Since(l.last) < timeout {
		return
	}
	if l.stop != nil {
		l.stop()
	}
	l.d, l.stop = nil, nil
}

func (l *liveLocal) close() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.closed = true
	if l.stop != nil {
		l.stop()
	}
	l.d, l.stop = nil, nil
}

// idleConn tracks an open tunnel connection so the reaper knows the tunnel is in use.
type idleConn struct {
	net.Conn
	done func()
	once sync.Once
}

func (c *idleConn) Close() error {
	err := c.Conn.Close()
	c.once.Do(c.done)
	return err
}

func startIdleReaper(locals []*liveLocal) func() {
	if len(locals) == 0 {
		return func() {}
	}
	stop := make(chan struct{})
	go func() {
		t := time.NewTicker(30 * time.Second)
		defer t.Stop()
		for {
			select {
			case <-stop:
				return
			case <-t.C:
				for _, l := range locals {
					l.maybeIdle(localIdle)
				}
			}
		}
	}()
	var once sync.Once
	return func() { once.Do(func() { close(stop) }) }
}
