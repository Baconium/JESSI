package main

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

// Keep FRP registered, including the primary game port. DNS only changes the
// preferred path. Existing installations and self-hosted relays stay private.
type directRoute struct {
	settings
	mode atomic.Int32 // 0 relay, 2 verified, 3 checking
}

var brokerClient = &http.Client{
	Timeout:       16 * time.Second,
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}

func (d *directRoute) report(ctx context.Context, action string) int {
	name, domain, ok := strings.Cut(d.Address, ".")
	if !ok || d.Host != "relay.mc.jessipro.men" || domain != "mc.jessipro.men" {
		return 0
	}
	data, _ := json.Marshal(map[string]any{"name": name, "base": d.Base, "ticket": d.Ticket, "action": action})
	req, err := http.NewRequestWithContext(ctx, "POST", "https://"+d.Host+"/.well-known/jessi-direct", bytes.NewReader(data))
	if err != nil {
		return 0
	}
	req.Header.Set("Content-Type", "application/json")
	res, err := brokerClient.Do(req)
	if err != nil {
		return 0
	}
	defer res.Body.Close()
	return res.StatusCode
}
func wait(ctx context.Context, d time.Duration) bool {
	select {
	case <-ctx.Done():
		return false
	case <-time.After(d):
		return true
	}
}
func (d *directRoute) run(ctx context.Context, ready func() bool) {
	if d.Host != "relay.mc.jessipro.men" || d.Address == "" {
		return
	}
	for !ready() {
		if !wait(ctx, time.Second) {
			return
		}
	}
	// A single lease follows the server between relay and direct mode.
	// Removing it on each failed direct probe would break hostless pings.
	defer func() {
		cleanup, finish := context.WithTimeout(context.Background(), 5*time.Second)
		defer finish()
		d.report(cleanup, "withdraw")
	}()
	var game string
	for _, m := range d.Ports {
		if m.Slot == 0 {
			game = net.JoinHostPort("127.0.0.1", strconv.Itoa(m.Local))
		}
	}
	if game == "" {
		return
	}
	var nextProbe time.Time
	for ctx.Err() == nil {
		if ready() {
			if d.Direct && !time.Now().Before(nextProbe) {
				d.mode.Store(3)
				d.session(ctx, game, ready)
				d.mode.Store(0)
				nextProbe = time.Now().Add(time.Minute)
			}
			if ctx.Err() == nil && ready() {
				// The broker supplies the relay IP. No listener, reachability
				// probe or router mapping is needed for a relay SRV lease.
				d.report(ctx, "relay-srv")
			}
		}
		if !wait(ctx, 25*time.Second) {
			return
		}
	}
}

func (d *directRoute) session(parent context.Context, game string, ready func() bool) {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	// Never claim the game's port before Minecraft itself has started.
	for {
		c, e := net.DialTimeout("tcp", game, time.Second)
		if e == nil {
			c.Close()
			break
		}
		if !wait(ctx, 2*time.Second) || !ready() {
			return
		}
	}
	ln, err := net.Listen("tcp", ":"+strconv.Itoa(d.Base))
	if err != nil {
		return
	}
	defer ln.Close()
	stop := context.AfterFunc(ctx, func() { ln.Close() })
	defer stop()
	var enabled atomic.Bool
	go func() {
		slots := make(chan struct{}, 128)
		for {
			c, e := ln.Accept()
			if e != nil {
				return
			}
			select {
			case slots <- struct{}{}:
				go func() { defer func() { <-slots }(); d.forward(ctx, c, game, &enabled) }()
			default:
				c.Close()
			}
		}
	}()
	var mapping portLease
	defer func() {
		enabled.Store(false)
		cancel()
		d.mode.Store(0)
		if mapping != nil {
			cleanup, finish := context.WithTimeout(context.Background(), 2*time.Second)
			defer finish()
			mapping(cleanup, 0)
		}
	}()
	// Try an already routable host first. Only request short TCP leases for
	// this session's assigned port, never the RCON port or any extra proxies.
	if status := d.report(ctx, "publish"); status != http.StatusNoContent {
		// A failed API request or invalid allocation must not open a port.
		if status != http.StatusConflict || ctx.Err() != nil || !ready() {
			return
		}
		mapping = mapTCP(ctx, d.Base)
		if mapping == nil || d.report(ctx, "publish") != http.StatusNoContent {
			return
		}
	}
	enabled.Store(true)
	d.mode.Store(2)
	for wait(ctx, 25*time.Second) {
		if !ready() {
			return
		}
		if mapping != nil && !mapping(ctx, leaseSeconds) {
			return
		}
		if d.report(ctx, "publish") != http.StatusNoContent {
			return
		}
	}
}

// Only a zero-length frame is reserved for the challenge. Modern and legacy
// Minecraft packets are forwarded unchanged to the configured local server.
func (d *directRoute) forward(ctx context.Context, c net.Conn, game string, enabled *atomic.Bool) {
	defer c.Close()
	stop := context.AfterFunc(ctx, func() { c.Close() })
	defer stop()
	c.SetDeadline(time.Now().Add(8 * time.Second))
	var first [1]byte
	if _, err := io.ReadFull(c, first[:]); err != nil {
		return
	}
	if first[0] == 0 {
		var nonce [33]byte
		if _, err := io.ReadFull(c, nonce[1:]); err != nil {
			return
		}
		mac := hmac.New(sha256.New, []byte(d.Ticket))
		mac.Write(nonce[:])
		c.Write(mac.Sum(nil))
		return
	}
	if !enabled.Load() {
		return
	}
	upstream, err := net.DialTimeout("tcp", game, 2*time.Second)
	if err != nil {
		return
	}
	defer upstream.Close()
	c.SetDeadline(time.Time{})
	if _, err = upstream.Write(first[:]); err != nil {
		return
	}
	go func() { io.Copy(upstream, c); upstream.Close() }()
	io.Copy(c, upstream)
}
