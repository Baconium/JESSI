package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/xml"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/jackpal/gateway"
)

// A zero lifetime releases an existing lease, including on cancellation.
// Never use a permanent UPnP lease. The app can disappear without warning.
const leaseSeconds = 120

type portLease func(context.Context, uint32) bool
type router struct {
	ip, local net.IP
	port      uint16
	nonce     [12]byte
}

func mapTCP(ctx context.Context, port int) portLease {
	ip, err := gateway.DiscoverGateway()
	if err != nil || ip.To4() == nil || !ip.IsPrivate() {
		return nil
	}
	u, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: ip, Port: 5351})
	if err != nil {
		return nil
	}
	local := u.LocalAddr().(*net.UDPAddr).IP
	u.Close()
	if !local.IsPrivate() {
		return nil
	}
	g := router{ip: ip, local: local, port: uint16(port)}
	if _, err := rand.Read(g.nonce[:]); err != nil {
		return nil
	}
	if g.pcp(ctx, leaseSeconds) {
		return g.pcp
	}
	if g.pmp(ctx, leaseSeconds) {
		return g.pmp
	}
	return g.upnp(ctx)
}

func (g router) exchange(ctx context.Context, packet []byte) []byte {
	if ctx.Err() != nil {
		return nil
	}
	conn, err := net.DialUDP("udp4", &net.UDPAddr{IP: g.local}, &net.UDPAddr{IP: g.ip, Port: 5351})
	if err != nil {
		return nil
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(time.Second))
	if _, err = conn.Write(packet); err != nil {
		return nil
	}
	var buf [1100]byte
	n, err := conn.Read(buf[:])
	if err != nil {
		return nil
	}
	return buf[:n]
}

// PCP MAP (RFC 6887), with PREFER_FAILURE since the public port must match
// the port the broker can verify. Use a fresh mapping nonce per session.
func (g router) pcp(ctx context.Context, seconds uint32) bool {
	var p [60]byte
	p[0], p[1], p[36] = 2, 1, 6
	binary.BigEndian.PutUint32(p[4:], seconds)
	copy(p[8:], g.local.To16())
	copy(p[24:], g.nonce[:])
	binary.BigEndian.PutUint16(p[40:], g.port)
	binary.BigEndian.PutUint16(p[42:], g.port)
	copy(p[44:], net.IPv4zero.To16())
	data := p[:]
	if seconds > 0 {
		data = append(data, 2, 0, 0, 0)
	}
	r := g.exchange(ctx, data)
	if len(r) < 60 || r[0] != 2 || r[1] != 129 || r[3] != 0 || r[36] != 6 || [12]byte(r[24:36]) != g.nonce || binary.BigEndian.Uint16(r[40:]) != g.port {
		return false
	}
	return seconds == 0 || (binary.BigEndian.Uint32(r[4:]) >= 60 && binary.BigEndian.Uint16(r[42:]) == g.port)
}

// NAT-PMP (RFC 6886), TCP opcode 2.
func (g router) pmp(ctx context.Context, seconds uint32) bool {
	var p [12]byte
	p[1] = 2
	binary.BigEndian.PutUint16(p[4:], g.port)
	if seconds > 0 {
		binary.BigEndian.PutUint16(p[6:], g.port)
	}
	binary.BigEndian.PutUint32(p[8:], seconds)
	r := g.exchange(ctx, p[:])
	if len(r) != 16 || r[0] != 0 || r[1] != 130 || binary.BigEndian.Uint16(r[2:]) != 0 || binary.BigEndian.Uint16(r[8:]) != g.port {
		return false
	}
	if seconds == 0 {
		return true
	}
	if binary.BigEndian.Uint16(r[10:]) != g.port || binary.BigEndian.Uint32(r[12:]) < 60 {
		g.pmp(ctx, 0)
		return false
	}
	return true
}

type service struct {
	Kind    string `xml:"serviceType"`
	Control string `xml:"controlURL"`
}

func (g router) localURL(u *url.URL) bool {
	return u != nil && u.Scheme == "http" && u.User == nil && u.Hostname() == g.ip.String()
}
func (g router) discover(ctx context.Context) *url.URL {
	if ctx.Err() != nil {
		return nil
	}
	c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: g.local})
	if err != nil {
		return nil
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(2200 * time.Millisecond))
	const query = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n"
	for _, ip := range []net.IP{g.ip, net.IPv4(239, 255, 255, 250)} {
		c.WriteToUDP([]byte(query), &net.UDPAddr{IP: ip, Port: 1900})
	}
	var buf [4096]byte
	for ctx.Err() == nil {
		n, peer, err := c.ReadFromUDP(buf[:])
		if err != nil {
			return nil
		}
		if !peer.IP.Equal(g.ip) {
			continue
		}
		res, e := http.ReadResponse(bufio.NewReader(strings.NewReader(string(buf[:n]))), nil)
		if e != nil {
			continue
		}
		res.Body.Close()
		location, e := url.Parse(res.Header.Get("Location"))
		if e == nil && res.StatusCode == 200 && g.localURL(location) {
			return location
		}
	}
	return nil
}

func (g router) upnp(ctx context.Context) portLease {
	location := g.discover(ctx)
	if location == nil {
		return nil
	}
	dialer := net.Dialer{LocalAddr: &net.TCPAddr{IP: g.local}}
	client := &http.Client{Timeout: 3 * time.Second, Transport: &http.Transport{DialContext: dialer.DialContext, DisableKeepAlives: true}, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	req, err := http.NewRequestWithContext(ctx, "GET", location.String(), nil)
	if err != nil {
		return nil
	}
	res, err := client.Do(req)
	if err != nil {
		return nil
	}
	defer res.Body.Close()
	if res.StatusCode != 200 {
		return nil
	}
	dec := xml.NewDecoder(io.LimitReader(res.Body, 512<<10))
	for {
		tok, err := dec.Token()
		if err != nil {
			return nil
		}
		el, ok := tok.(xml.StartElement)
		if !ok || el.Name.Local != "service" {
			continue
		}
		var svc service
		if dec.DecodeElement(&svc, &el) != nil {
			return nil
		}
		switch svc.Kind {
		case "urn:schemas-upnp-org:service:WANIPConnection:1", "urn:schemas-upnp-org:service:WANIPConnection:2", "urn:schemas-upnp-org:service:WANPPPConnection:1":
		default:
			continue
		}
		control, e := location.Parse(strings.TrimSpace(svc.Control))
		if e != nil || svc.Control == "" || !g.localURL(control) {
			continue
		}
		apply := g.soap(client, control.String(), svc.Kind)
		if apply(ctx, leaseSeconds) {
			return apply
		}
	}
}

func (g router) soap(client *http.Client, endpoint, service string) portLease {
	port := strconv.Itoa(int(g.port))
	description := "JESSI-" + hex.EncodeToString(g.nonce[:6])
	return func(ctx context.Context, seconds uint32) bool {
		call := func(verb, extra string) ([]byte, bool) {
			body := fmt.Sprintf(`<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:%s xmlns:u="%s"><NewRemoteHost></NewRemoteHost><NewExternalPort>%s</NewExternalPort><NewProtocol>TCP</NewProtocol>%s</u:%s></s:Body></s:Envelope>`, verb, service, port, extra, verb)
			req, err := http.NewRequestWithContext(ctx, "POST", endpoint, strings.NewReader(body))
			if err != nil {
				return nil, false
			}
			req.Header.Set("Content-Type", "text/xml; charset=utf-8")
			req.Header.Set("SOAPAction", strconv.Quote(service+"#"+verb))
			res, err := client.Do(req)
			if err != nil {
				return nil, false
			}
			defer res.Body.Close()
			data, err := io.ReadAll(io.LimitReader(res.Body, 16384))
			return data, err == nil && res.StatusCode == 200
		}
		if seconds == 0 {
			// Do not delete a lease that another host acquired after us.
			data, ok := call("GetSpecificPortMappingEntry", "")
			if !ok {
				return false
			}
			dec := xml.NewDecoder(strings.NewReader(string(data)))
			for {
				t, e := dec.Token()
				if e != nil {
					return false
				}
				el, isStart := t.(xml.StartElement)
				if !isStart || el.Name.Local != "GetSpecificPortMappingEntryResponse" {
					continue
				}
				var resp struct{ NewInternalClient, NewInternalPort, NewPortMappingDescription string }
				if dec.DecodeElement(&resp, &el) != nil || resp.NewInternalClient != g.local.String() || resp.NewInternalPort != port || resp.NewPortMappingDescription != description {
					return false
				}
				_, ok = call("DeletePortMapping", "")
				return ok
			}
		}
		extra := fmt.Sprintf("<NewInternalPort>%s</NewInternalPort><NewInternalClient>%s</NewInternalClient><NewEnabled>1</NewEnabled><NewPortMappingDescription>%s</NewPortMappingDescription><NewLeaseDuration>%d</NewLeaseDuration>", port, g.local.String(), description, seconds)
		_, ok := call("AddPortMapping", extra)
		return ok
	}
}
