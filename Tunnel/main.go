// Embedded FRP client. Never load arbitrary FRP configuration from the API.
package main

import "C"
import (
	"context"
	"encoding/json"
	"fmt"
	"github.com/fatedier/frp/client"
	"github.com/fatedier/frp/client/proxy"
	"github.com/fatedier/frp/pkg/config/source"
	v1 "github.com/fatedier/frp/pkg/config/v1"
	"sync"
	"time"
)

type mapping struct {
	Local, Slot int
	Kind        string
}
type settings struct {
	Host, Ticket string
	Address      string
	Direct       bool
	EaglerHost   string
	Base         int
	Ports        []mapping
}

// Negotiate the transport before FRP login so only one session uses the ticket.
// Independent QUIC streams keep packet loss on one player from stalling all players.
type preferredConnector struct {
	client.Connector
	ctx context.Context
	cfg *v1.ClientCommonConfig
}

func relayConnector(ctx context.Context, cfg *v1.ClientCommonConfig) client.Connector {
	tcp := client.NewConnector(ctx, cfg)
	if cfg.Transport.ProxyURL != "" {
		return tcp
	}
	return &preferredConnector{Connector: tcp, ctx: ctx, cfg: cfg}
}

func (c *preferredConnector) Open() error {
	// Bound the delay on networks that silently drop UDP. FRP uses this
	// context for QUIC dialing only. The connection is owned by Close.
	dial, cancel := context.WithTimeout(c.ctx, time.Second)
	defer cancel()
	cfg := *c.cfg
	cfg.Transport.Protocol = "quic"
	// Slot zero on the first allocation is TCP-only, leaving UDP 30000 free.
	cfg.ServerPort = 30000
	q := client.NewConnector(dial, &cfg)
	if err := q.Open(); err == nil {
		c.Connector = q
		return nil
	}
	q.Close()
	if err := c.ctx.Err(); err != nil {
		return err
	}
	return c.Connector.Open()
}

func configure(s settings, ca string) (*client.Service, []string, error) {
	invalid := fmt.Errorf("invalid tunnel settings")
	if len(s.Ticket) != 64 || s.Host == "" || s.Base < 30000 || s.Base > 59994 || len(s.Ports) == 0 || len(s.Ports) > 6 {
		return nil, nil, invalid
	}
	cfg := &v1.ClientCommonConfig{ServerAddr: s.Host, ServerPort: 7000, Metadatas: map[string]string{"ticket": s.Ticket}}
	cfg.Transport.TLS.UseSystemCa = true
	cfg.Transport.TLS.TrustedCaFile = ca
	cfg.Transport.TLS.ServerName = s.Host
	// Keep authenticated work streams ready for status, login and concurrent joins.
	cfg.Transport.PoolCount = 3
	cfg.Transport.HeartbeatInterval = 20
	cfg.Transport.HeartbeatTimeout = 60
	var proxies []v1.ProxyConfigurer
	var names []string
	seen := map[int]bool{}
	for _, m := range s.Ports {
		if m.Local < 1 || m.Local > 65535 || m.Slot < 0 || m.Slot > 5 || seen[m.Slot] || (m.Slot == 0 && m.Kind != "tcp") {
			return nil, nil, invalid
		}
		seen[m.Slot] = true
		if m.Slot == 0 && s.EaglerHost != "" {
			// EaglerWeb and the WebSocket listener share the local Java port.
			web := &v1.HTTPProxyConfig{}
			web.Name = fmt.Sprintf("jessi-%d-eagler", s.Base)
			web.Type = "http"
			web.LocalIP = "127.0.0.1"
			web.LocalPort = m.Local
			web.CustomDomains = []string{s.EaglerHost}
			proxies = append(proxies, web)
			names = append(names, web.Name)
		}
		kinds := []string{m.Kind}
		if m.Kind == "both" {
			kinds = []string{"tcp", "udp"}
		}
		for _, kind := range kinds {
			port := s.Base + m.Slot
			name := fmt.Sprintf("jessi-%d-%s", port, kind)
			b := v1.ProxyBaseConfig{Name: name, Type: kind}
			b.LocalIP = "127.0.0.1"
			b.LocalPort = m.Local
			switch kind {
			case "tcp":
				proxies = append(proxies, &v1.TCPProxyConfig{ProxyBaseConfig: b, RemotePort: port})
			case "udp":
				proxies = append(proxies, &v1.UDPProxyConfig{ProxyBaseConfig: b, RemotePort: port})
			default:
				return nil, nil, invalid
			}
			names = append(names, name)
		}
	}
	if !seen[0] {
		return nil, nil, invalid
	}
	configs := source.NewConfigSource()
	if err := configs.ReplaceAll(proxies, nil); err != nil {
		return nil, nil, err
	}
	svc, err := client.NewService(client.ServiceOptions{Common: cfg, ConnectorCreator: relayConnector, ConfigSourceAggregator: source.NewAggregator(configs)})
	return svc, names, err
}

var mu sync.Mutex
var active *client.Service
var cancel context.CancelFunc
var names []string
var currentRoute *directRoute
var cleanupDone <-chan struct{}

//export JessiStart
func JessiStart(raw *C.char) C.int {
	mu.Lock()
	defer mu.Unlock()
	var s settings
	if active != nil || json.Unmarshal([]byte(C.GoString(raw)), &s) != nil {
		return 0
	}
	svc, list, err := configure(s, "")
	if err != nil {
		return 0
	}
	ctx, stop := context.WithCancel(context.Background())
	active, cancel, names = svc, stop, list
	route := &directRoute{settings: s}
	currentRoute = route
	done := make(chan struct{})
	cleanupDone = done
	go func() {
		defer close(done)
		route.run(ctx, func() bool {
			mu.Lock()
			defer mu.Unlock()
			return active == svc && relayStatus() == 1
		})
	}()
	go func() {
		defer stop()
		_ = svc.Run(ctx)
		mu.Lock()
		if active == svc {
			active = nil
		}
		mu.Unlock()
	}()
	return 1
}

//export JessiStatus
func JessiStatus() C.int {
	mu.Lock()
	defer mu.Unlock()
	if status := relayStatus(); status != 1 {
		return status
	}
	if state := currentRoute.mode.Load(); state != 0 {
		return C.int(state)
	}
	return 1
}

func relayStatus() C.int {
	if active == nil {
		return -1
	}
	for _, name := range names {
		status, ok := active.StatusExporter().GetProxyStatus(name)
		if !ok {
			return 0
		}
		if status.Phase == proxy.ProxyPhaseStartErr {
			return -2
		}
		if status.Phase != proxy.ProxyPhaseRunning {
			return 0
		}
	}
	return 1
}

//export JessiStop
func JessiStop() {
	mu.Lock()
	defer mu.Unlock()
	if active != nil {
		cancel()
		active = nil
	}
}

// Only the dedicated process waits for withdrawal. Never block the app UI.
//
//export JessiWaitForCleanup
func JessiWaitForCleanup() {
	mu.Lock()
	done := cleanupDone
	mu.Unlock()
	if done != nil {
		select {
		case <-done:
		case <-time.After(7 * time.Second):
		}
	}
}

func main() {}
