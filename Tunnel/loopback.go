package main

import "C"

import (
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"sync"
	"syscall"
	"time"

	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun"
)

// Public interoperability keys from SideStore/em_proxy's shared loopback
// profile (also used by SideInstaller's Loopback.conf). This is a local packet
// reflector, not a private VPN connection. WireGuard handles the protocol.
const loopbackServerKey = "UI+sCDEketXDq6vOAidLe0mYiHogMh1TA2zg3CqlxEA="
const loopbackClientKey = "ow01dGyrgRSrjln9bGb6fx0FwY5XKSVMTaoKQ2GDSkM="

var loopback struct {
	sync.Mutex
	device *device.Device
	users  int
}

//export JessiLoopbackStart
func JessiLoopbackStart() C.int {
	loopback.Lock()
	defer loopback.Unlock()
	if loopback.device != nil {
		loopback.users++
		return 1
	}
	server, err := newLoopbackServer(51820)
	if errors.Is(err, syscall.EADDRINUSE) {
		return 0 // Another app may already be answering this shared profile.
	}
	if err != nil {
		return -1
	}
	loopback.device, loopback.users = server, 1
	return 1
}

//export JessiLoopbackStop
func JessiLoopbackStop() {
	loopback.Lock()
	defer loopback.Unlock()
	if loopback.users == 0 {
		return
	}
	loopback.users--
	if loopback.users == 0 {
		loopback.device.Close()
		loopback.device = nil
	}
}

//export JessiLoopbackWait
func JessiLoopbackWait(milliseconds C.int) C.int {
	if milliseconds <= 0 || milliseconds > 30000 {
		return 0
	}
	receiver, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero})
	if err != nil {
		return 0
	}
	defer receiver.Close()
	sender, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: net.IPv4(10, 7, 0, 1), Port: receiver.LocalAddr().(*net.UDPAddr).Port})
	if err != nil {
		return 0
	}
	defer sender.Close()
	var nonce [32]byte
	if _, err := rand.Read(nonce[:]); err != nil {
		return 0
	}
	deadline := time.Now().Add(time.Duration(milliseconds) * time.Millisecond)
	buffer := make([]byte, len(nonce)+1)
	for time.Now().Before(deadline) {
		if _, err := sender.Write(nonce[:]); err != nil {
			return 0
		}
		readDeadline := time.Now().Add(500 * time.Millisecond)
		if deadline.Before(readDeadline) {
			readDeadline = deadline
		}
		receiver.SetReadDeadline(readDeadline)
		n, source, err := receiver.ReadFromUDP(buffer)
		if err == nil && source.IP.Equal(net.IPv4(10, 7, 0, 1)) && bytes.Equal(buffer[:n], nonce[:]) {
			return 1
		}
	}
	return 0
}

func wireGuardKey(encoded string) string {
	key, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil || len(key) != 32 {
		panic("invalid built-in WireGuard key")
	}
	return hex.EncodeToString(key)
}

func newLoopbackServer(port uint16) (*device.Device, error) {
	server := device.NewDevice(newReflectorTUN(), &loopbackBind{}, device.NewLogger(device.LogLevelError, "JESSI loopback: "))
	config := fmt.Sprintf("private_key=%s\nlisten_port=%d\npublic_key=%s\nallowed_ip=10.7.0.10/32\n",
		wireGuardKey(loopbackServerKey), port, wireGuardKey(loopbackClientKey))
	if err := server.IpcSet(config); err != nil {
		server.Close()
		return nil, err
	}
	if err := server.Up(); err != nil {
		server.Close()
		return nil, err
	}
	return server, nil
}

// Bind only to localhost. The shared profile must never expose this responder
// on Wi-Fi or cellular interfaces.
type loopbackBind struct {
	sync.Mutex
	socket *net.UDPConn
}

func (b *loopbackBind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
	b.Lock()
	defer b.Unlock()
	if b.socket != nil {
		return nil, 0, conn.ErrBindAlreadyOpen
	}
	socket, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: int(port)})
	if err != nil {
		return nil, 0, err
	}
	b.socket = socket
	receive := func(packets [][]byte, sizes []int, endpoints []conn.Endpoint) (int, error) {
		n, from, err := socket.ReadFromUDPAddrPort(packets[0])
		if err != nil {
			return 0, err
		}
		sizes[0] = n
		endpoints[0] = &conn.StdNetEndpoint{AddrPort: from}
		return 1, nil
	}
	return []conn.ReceiveFunc{receive}, uint16(socket.LocalAddr().(*net.UDPAddr).Port), nil
}

func (b *loopbackBind) Close() error {
	b.Lock()
	defer b.Unlock()
	if b.socket == nil {
		return nil
	}
	err := b.socket.Close()
	b.socket = nil
	return err
}

func (b *loopbackBind) Send(buffers [][]byte, endpoint conn.Endpoint) error {
	peer, ok := endpoint.(*conn.StdNetEndpoint)
	if !ok || !peer.DstIP().IsLoopback() {
		return conn.ErrWrongEndpointType
	}
	b.Lock()
	socket := b.socket
	b.Unlock()
	if socket == nil {
		return net.ErrClosed
	}
	for _, packet := range buffers {
		if _, err := socket.WriteToUDPAddrPort(packet, peer.AddrPort); err != nil {
			return err
		}
	}
	return nil
}

func (*loopbackBind) ParseEndpoint(value string) (conn.Endpoint, error) {
	address, err := netip.ParseAddrPort(value)
	if err != nil {
		return nil, err
	}
	if !address.Addr().IsLoopback() {
		return nil, conn.ErrWrongEndpointType
	}
	return &conn.StdNetEndpoint{AddrPort: address}, nil
}

func (*loopbackBind) SetMark(uint32) error { return nil }
func (*loopbackBind) BatchSize() int       { return 1 }

type reflectorTUN struct {
	packets chan []byte
	events  chan tun.Event
	done    chan struct{}
	once    sync.Once
}

func newReflectorTUN() *reflectorTUN {
	return &reflectorTUN{packets: make(chan []byte, 128), events: make(chan tun.Event), done: make(chan struct{})}
}

func (t *reflectorTUN) Read(buffers [][]byte, sizes []int, offset int) (int, error) {
	select {
	case <-t.done:
		return 0, os.ErrClosed
	case packet := <-t.packets:
		if len(buffers[0])-offset < len(packet) {
			return 0, io.ErrShortBuffer
		}
		sizes[0] = copy(buffers[0][offset:], packet)
		return 1, nil
	}
}

func (t *reflectorTUN) Write(buffers [][]byte, offset int) (int, error) {
	for i, buffer := range buffers {
		if offset > len(buffer) {
			return i, io.ErrShortBuffer
		}
		packet := append([]byte(nil), buffer[offset:]...)
		// The profile routes only 10.7.0.1 to us. Restrict reflection to that
		// destination and the configured client; never forward arbitrary traffic.
		if len(packet) < 20 || packet[0]>>4 != 4 || int(packet[0]&15)*4 < 20 || int(packet[0]&15)*4 > len(packet) ||
			[4]byte(packet[12:16]) != [4]byte{10, 7, 0, 10} || [4]byte(packet[16:20]) != [4]byte{10, 7, 0, 1} {
			continue
		}
		var source [4]byte
		copy(source[:], packet[12:16])
		copy(packet[12:16], packet[16:20])
		copy(packet[16:20], source[:])
		// Swapping addresses preserves both the IPv4 header checksum and
		// TCP/UDP pseudoheader checksums: their one's-complement sums agree.
		select {
		case <-t.done:
			return i, os.ErrClosed
		case t.packets <- packet:
		default: // Drop rather than stall WireGuard's receive goroutines.
		}
	}
	return len(buffers), nil
}

func (t *reflectorTUN) Close() error {
	t.once.Do(func() { close(t.done); close(t.events) })
	return nil
}

func (*reflectorTUN) File() *os.File             { return nil }
func (*reflectorTUN) MTU() (int, error)          { return 1420, nil }
func (*reflectorTUN) Name() (string, error)      { return "JESSI-loopback", nil }
func (t *reflectorTUN) Events() <-chan tun.Event { return t.events }
func (*reflectorTUN) BatchSize() int             { return 1 }
