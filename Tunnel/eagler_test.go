package main

import (
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strconv"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

// Run against the real FRPS and PHP plugin with tests/run_local.py.
func TestEagler(t *testing.T) {
	host := os.Getenv("TEST_EAGLER_HOST")
	if host == "" {
		t.Skip("use the relay integration suite")
	}
	base, _ := strconv.Atoi(os.Getenv("TEST_BASE"))
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != host {
			http.Error(w, "unexpected host", 400)
			return
		}
		if !websocket.IsWebSocketUpgrade(r) {
			io.WriteString(w, "EaglerWeb")
			return
		}
		upgrader := websocket.Upgrader{}
		ws, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer ws.Close()
		ws.SetReadDeadline(time.Now().Add(5 * time.Second))
		kind, payload, err := ws.ReadMessage()
		if err == nil {
			ws.WriteMessage(kind, payload)
		}
	}))
	defer origin.Close()
	s := settings{Host: "127.0.0.1", Ticket: os.Getenv("TEST_TICKET"), Base: base, EaglerHost: host, Ports: []mapping{{origin.Listener.Addr().(*net.TCPAddr).Port, 0, "tcp"}}}
	svc, names, err := configure(s, os.Getenv("TEST_CERT"))
	if err != nil || len(names) != 2 {
		t.Fatal(names, err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	finished := make(chan struct{})
	go func() { defer close(finished); svc.Run(ctx) }()
	defer func() { cancel(); <-finished }()
	for _, name := range names {
		for {
			st, ok := svc.StatusExporter().GetProxyStatus(name)
			if ok && st.Phase == "running" {
				break
			}
			if ctx.Err() != nil {
				t.Fatal("registration failed", name)
			}
			time.Sleep(50 * time.Millisecond)
		}
	}
	endpoint := "127.0.0.1:" + os.Getenv("TEST_HTTP_PORT")
	client := &http.Client{Timeout: 3 * time.Second}
	for _, domain := range []string{host, "other.play.example.org"} {
		req, _ := http.NewRequest("GET", "http://"+endpoint+"/index.html", nil)
		req.Host = domain
		res, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		body, err := io.ReadAll(res.Body)
		res.Body.Close()
		if err != nil || (domain == host) != (string(body) == "EaglerWeb") {
			t.Fatal(domain, res.Status, err)
		}
	}
	u := url.URL{Scheme: "ws", Host: endpoint, Path: "/"}
	ws, _, err := websocket.DefaultDialer.DialContext(ctx, u.String(), http.Header{"Host": {host}, "Origin": {"https://" + host}})
	if err != nil {
		t.Fatal(err)
	}
	defer ws.Close()
	ws.SetReadDeadline(time.Now().Add(4 * time.Second))
	if err = ws.WriteMessage(websocket.BinaryMessage, []byte("hello")); err != nil {
		t.Fatal(err)
	}
	kind, body, err := ws.ReadMessage()
	if err != nil || kind != websocket.BinaryMessage || string(body) != "hello" {
		t.Fatal(kind, err)
	}
}
