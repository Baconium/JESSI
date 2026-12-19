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
)

type mapping struct {
	Local, Slot int
	Kind        string
}
type settings struct {
	Host, Ticket string
	EaglerHost   string
	Base         int
	Ports        []mapping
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
	svc, err := client.NewService(client.ServiceOptions{Common: cfg, ConfigSourceAggregator: source.NewAggregator(configs)})
	return svc, names, err
}

var mu sync.Mutex
var active *client.Service
var cancel context.CancelFunc
var names []string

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
func main() {}
