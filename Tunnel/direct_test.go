package main

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type roundTrip func(*http.Request) (*http.Response, error)

func (f roundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

// Run the direct listener and DNS heartbeat with a loopback-only test
// verifier. No gateway operations or external HTTP calls are needed.
func TestDirectLifecycle(t *testing.T) {
	ln, e := net.Listen("tcp4", "127.0.0.1:0")
	if e != nil {
		t.Fatal(e)
	}
	defer ln.Close()
	go func() {
		for {
			c, e := ln.Accept()
			if e != nil {
				return
			}
			go func() { defer c.Close(); io.Copy(c, c) }()
		}
	}()
	port, e := net.Listen("tcp", "127.0.0.1:0")
	if e != nil {
		t.Fatal(e)
	}
	addr := port.Addr().String()
	base := port.Addr().(*net.TCPAddr).Port
	port.Close()
	d := &directRoute{settings: settings{Direct: true, Base: base, Ticket: strings.Repeat("f", 64), Address: "world.mc.jessipro.men", Host: "relay.mc.jessipro.men", Ports: []mapping{{ln.Addr().(*net.TCPAddr).Port, 0, "tcp"}}}}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	old := brokerClient
	defer func() { brokerClient = old }()
	var actions []string
	published := make(chan struct{})
	brokerClient = &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
		var q struct {
			Action, Name, Ticket string
			Base                 int
		}
		if json.NewDecoder(r.Body).Decode(&q) != nil || q.Name != "world" || q.Base != base || r.URL.Host != d.Host {
			t.Error("lease request")
		}
		actions = append(actions, q.Action)
		if q.Action == "publish" {
			c, e := net.DialTimeout("tcp", addr, time.Second)
			if e != nil {
				t.Error(e)
				cancel()
				return nil, e
			}
			defer c.Close()
			c.SetDeadline(time.Now().Add(time.Second))
			nonce := make([]byte, 33)
			nonce[6] = 99
			c.Write(nonce)
			got := make([]byte, 32)
			mac := hmac.New(sha256.New, []byte(q.Ticket))
			mac.Write(nonce)
			if _, e = io.ReadFull(c, got); e != nil || !hmac.Equal(mac.Sum(nil), got) {
				t.Error("proof failed")
			}
			close(published)
		}
		return &http.Response{StatusCode: 204, Body: http.NoBody}, nil
	})}
	done := make(chan struct{})
	go func() { defer close(done); d.run(ctx, func() bool { return true }) }()
	select {
	case <-published:
	case <-ctx.Done():
		t.Fatal("no publication")
	}
	for d.mode.Load() != 2 && ctx.Err() == nil {
		time.Sleep(time.Millisecond)
	}
	c, e := net.DialTimeout("tcp", addr, time.Second)
	if e != nil {
		t.Fatal(e)
	}
	c.SetDeadline(time.Now().Add(time.Second))
	if _, e = c.Write([]byte{2, 78, 0, 1, 0, 65}); e != nil {
		t.Fatal(e)
	}
	got := make([]byte, 6)
	if _, e = io.ReadFull(c, got); e != nil || string(got) != "\x02N\x00\x01\x00A" {
		t.Fatal(got, e)
	}
	c.Close()
	cancel()
	<-done
	if strings.Join(actions, ",") != "publish,withdraw" {
		t.Fatal(actions)
	}
	if c, e = net.DialTimeout("tcp", addr, time.Second); e == nil {
		c.Close()
		t.Fatal("still open")
	}

}

func TestMapping(t *testing.T) {
	var conflict atomic.Bool
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		if !strings.Contains(string(body), "<NewProtocol>TCP</NewProtocol>") || !strings.Contains(string(body), "<NewLeaseDuration>120</NewLeaseDuration>") {
			t.Error("unexpected mapping")
		}
		if conflict.Load() {
			w.WriteHeader(500)
			fmt.Fprint(w, "<errorCode>718</errorCode>")
			return
		}
		fmt.Fprint(w, "<AddPortMappingResponse/>")
	}))
	defer srv.Close()
	g := router{ip: net.ParseIP("192.168.0.1"), local: net.ParseIP("192.168.0.42"), port: 30000}
	for target, ok := range map[string]bool{"http://192.168.0.1:80/root.xml": true, "http://192.168.0.2/root": false, "http://user@192.168.0.1/": false, "http://example.org/": false} {
		u, _ := url.Parse(target)
		if g.localURL(u) != ok {
			t.Error(target)
		}
	}
	f := g.soap(srv.Client(), srv.URL, "test")
	if !f(context.Background(), leaseSeconds) {
		t.Fatal("mapping failed")
	}
	conflict.Store(true)
	if f(context.Background(), leaseSeconds) {
		t.Fatal("accepted conflict")
	}
}

func TestRelaySRV(t *testing.T) {
	// Both forced relay and failed direct mode should use the same hostname.
	old := brokerClient
	defer func() { brokerClient = old }()
	for _, direct := range []bool{false, true} {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		listener, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			cancel()
			t.Fatal(err)
		}
		reserved, err := net.Listen("tcp", ":0")
		if err != nil {
			listener.Close()
			cancel()
			t.Fatal(err)
		}
		port := reserved.Addr().(*net.TCPAddr).Port
		reserved.Close()
		d := directRoute{settings: settings{Direct: direct, Host: "relay.mc.jessipro.men", Address: "world.mc.jessipro.men", Base: port, Ports: []mapping{{listener.Addr().(*net.TCPAddr).Port, 0, "tcp"}}}}
		var actions []string
		brokerClient = &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			var q struct {
				Action, Name string
				Base         int
			}
			if json.NewDecoder(r.Body).Decode(&q) != nil || q.Name != "world" || q.Base != port {
				t.Error("invalid relay registration")
			}
			actions = append(actions, q.Action)
			if q.Action == "publish" {
				return &http.Response{StatusCode: 503, Body: http.NoBody}, nil
			}
			if q.Action == "relay-srv" {
				cancel()
			}
			return &http.Response{StatusCode: 204, Body: http.NoBody}, nil
		})}
		d.run(ctx, func() bool { return true })
		cancel()
		listener.Close()
		want := "relay-srv,withdraw"
		if direct {
			want = "publish," + want
		}
		if strings.Join(actions, ",") != want {
			t.Fatalf("direct=%v: %v", direct, actions)
		}
	}
}
