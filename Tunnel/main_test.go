package main

import (
	"context"
	"io"
	"net"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestMappings(t *testing.T) {
	s := settings{Host: "relay.example.org", Ticket: strings.Repeat("a", 64), Base: 30000, Ports: []mapping{{25565, 0, "tcp"}, {19132, 5, "both"}}}
	_, names, err := configure(s, "")
	if err != nil || strings.Join(names, ",") != "jessi-30000-tcp,jessi-30005-tcp,jessi-30005-udp" {
		t.Fatal(names, err)
	}
	for _, bad := range []mapping{{0, 1, "tcp"}, {80, 6, "tcp"}, {80, 0, "tcp"}, {80, 1, "http"}} {
		s.Ports[1] = bad
		if _, _, err := configure(s, ""); err == nil {
			t.Fatal(bad)
		}
	}
}
func TestLoopback(t *testing.T) {
	if os.Getenv("TEST_CERT") == "" {
		t.Skip("run through tests/run_local.py")
	}
	base, _ := strconv.Atoi(os.Getenv("TEST_BASE"))
	s := settings{Host: "127.0.0.1", Ticket: os.Getenv("TEST_TICKET"), Base: base}
	for slot := 0; slot <= 5; slot++ {
		tcp, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		defer tcp.Close()
		local := tcp.Addr().(*net.TCPAddr).Port
		go func() {
			// Legacy pings contain only FE or FE 01. The assigned port must
			// deliver even a single byte without waiting for a modern handshake.
			sizes := []int{5}
			if slot == 0 {
				sizes = append(sizes, 1, 2)
			}
			for _, size := range sizes {
				c, e := tcp.Accept()
				if e != nil {
					return
				}
				b := make([]byte, size)
				c.SetDeadline(time.Now().Add(3 * time.Second))
				if _, e = io.ReadFull(c, b); e == nil {
					if size == 5 {
						b[0] = byte(slot)
					}
					c.Write(b)
				}
				c.Close()
			}
		}()
		kind := "tcp"
		if slot > 0 {
			kind = "both"
			udp, err := net.ListenPacket("udp4", tcp.Addr().String())
			if err != nil {
				t.Fatal(err)
			}
			defer udp.Close()
			go func() {
				b := make([]byte, 128)
				n, a, e := udp.ReadFrom(b)
				if e == nil && n > 0 {
					b[0] = byte(slot)
					udp.WriteTo(b[:n], a)
				}
			}()
		}
		s.Ports = append(s.Ports, mapping{local, slot, kind})
	}
	svc, names, err := configure(s, os.Getenv("TEST_CERT"))
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	go svc.Run(ctx)
	if len(names) != 11 {
		t.Fatal(names)
	}
	for i, name := range names {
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
		slot := (i + 1) / 2
		kind := "tcp"
		if i > 0 && i%2 == 0 {
			kind = "udp"
		}
		c, e := net.DialTimeout(kind, "127.0.0.1:"+strconv.Itoa(base+slot), 3*time.Second)
		if e != nil {
			t.Fatal(e)
		}
		defer c.Close()
		c.SetDeadline(time.Now().Add(3 * time.Second))
		if _, e = c.Write([]byte("hello")); e != nil {
			t.Fatal(e)
		}
		buf := make([]byte, 5)
		if _, e = io.ReadFull(c, buf); e != nil || buf[0] != byte(slot) || string(buf[1:]) != "ello" {
			t.Fatal(name, e)
		}
	}
	for _, ping := range []string{"\xfe", "\xfe\x01"} {
		c, err := net.DialTimeout("tcp", "127.0.0.1:"+strconv.Itoa(base), 3*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		c.SetDeadline(time.Now().Add(3 * time.Second))
		if _, err = io.WriteString(c, ping); err != nil {
			c.Close()
			t.Fatal(err)
		}
		got := make([]byte, len(ping))
		_, err = io.ReadFull(c, got)
		c.Close()
		if err != nil || string(got) != ping {
			t.Fatalf("legacy %x: got %x, %v", ping, got, err)
		}
	}
}
