package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"net"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.zx2c4.com/wireguard/device"
)

type loopbackClientTUN struct {
	*reflectorTUN
	received chan []byte
}

func (t *loopbackClientTUN) Write(buffers [][]byte, offset int) (int, error) {
	for i, buffer := range buffers {
		select {
		case t.received <- append([]byte(nil), buffer[offset:]...):
		case <-t.done:
			return i, os.ErrClosed
		}
	}
	return len(buffers), nil
}

func testLoopbackPacket() []byte {
	packet := make([]byte, 32)
	packet[0], packet[8], packet[9] = 0x45, 64, 17
	binary.BigEndian.PutUint16(packet[2:4], uint16(len(packet)))
	copy(packet[12:16], []byte{10, 7, 0, 10})
	copy(packet[16:20], []byte{10, 7, 0, 1})
	binary.BigEndian.PutUint16(packet[20:22], 30000)
	binary.BigEndian.PutUint16(packet[22:24], 30001)
	binary.BigEndian.PutUint16(packet[24:26], 12)
	copy(packet[28:], "test")
	var sum uint32
	for i := 0; i < 20; i += 2 {
		sum += uint32(binary.BigEndian.Uint16(packet[i:]))
	}
	for sum > 0xffff {
		sum = (sum >> 16) + (sum & 0xffff)
	}
	binary.BigEndian.PutUint16(packet[10:12], ^uint16(sum))
	return packet
}

func TestWireGuardLoopbackRoundTrip(t *testing.T) {
	server, err := newLoopbackServer(0)
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	configuration, err := server.IpcGet()
	if err != nil {
		t.Fatal(err)
	}
	var port string
	for line := range strings.SplitSeq(configuration, "\n") {
		if value, ok := strings.CutPrefix(line, "listen_port="); ok {
			port = value
		}
	}
	if port == "" {
		t.Fatal("responder didn't open its UDP socket")
	}
	clientTUN := &loopbackClientTUN{reflectorTUN: newReflectorTUN(), received: make(chan []byte, 1)}
	client := device.NewDevice(clientTUN, &loopbackBind{}, device.NewLogger(device.LogLevelError, "test client: "))
	defer client.Close()
	// The public client profile shipped by SideStore and SideInstaller.
	clientConfig := fmt.Sprintf("private_key=%s\npublic_key=%s\nendpoint=127.0.0.1:%s\nallowed_ip=10.7.0.1/32\n",
		wireGuardKey("AIIeeUDvk3NeAFJ9BWCQvPJize/9WZibMnGJ/0rt5k4="),
		wireGuardKey("kHDoekeYhBvfW9a9UQ+UCmpbG423eejTjcjW+DT+JF0="), port)
	if err := client.IpcSet(clientConfig); err != nil {
		t.Fatal(err)
	}
	if err := client.Up(); err != nil {
		t.Fatal(err)
	}
	sent := testLoopbackPacket()
	clientTUN.packets <- sent
	select {
	case got := <-clientTUN.received:
		want := append([]byte(nil), sent...)
		copy(want[12:16], sent[16:20])
		copy(want[16:20], sent[12:16])
		if !bytes.Equal(got, want) {
			t.Fatalf("reflected packet differs: got %x, want %x", got, want)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("WireGuard didn't return the loopback packet")
	}

	t.Run("responder handoff", func(t *testing.T) {
		// Switching from SideInstaller/SideStore to JESSI leaves the client
		// holding an old session. Confirm it recovers within our readiness wait.
		server.Close()
		portNumber, err := strconv.ParseUint(port, 10, 16)
		if err != nil {
			t.Fatal(err)
		}
		restarted, err := newLoopbackServer(uint16(portNumber))
		if err != nil {
			t.Fatal(err)
		}
		defer restarted.Close()
		ticker := time.NewTicker(500 * time.Millisecond)
		defer ticker.Stop()
		deadline := time.NewTimer(25 * time.Second)
		defer deadline.Stop()
		for {
			select {
			case <-ticker.C:
				clientTUN.packets <- sent
			case got := <-clientTUN.received:
				if !bytes.Equal(got[12:16], sent[16:20]) {
					t.Fatal("incorrect packet after responder handoff")
				}
				return
			case <-deadline.C:
				t.Fatal("WireGuard didn't recover after switching responders")
			}
		}
	})
}

func TestLoopbackResponderReferenceCounting(t *testing.T) {
	if JessiLoopbackStart() != 1 {
		t.Skip("shared loopback port is already in use")
	}
	defer JessiLoopbackStop()
	if JessiLoopbackStart() != 1 {
		t.Fatal("second session couldn't share the responder")
	}
	JessiLoopbackStop()
	probe, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 51820})
	if err == nil {
		probe.Close()
		t.Fatal("ending one session stopped another session's responder")
	}
	JessiLoopbackStop()
	probe, err = net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 51820})
	if err != nil {
		t.Fatal("last session didn't release the shared port:", err)
	}
	defer probe.Close()
	if JessiLoopbackStart() != 0 {
		t.Fatal("didn't recognize another process holding the shared port")
	}
}

func TestLoopbackBindKeepsPortLocalAndReleasesIt(t *testing.T) {
	bind := &loopbackBind{}
	_, port, err := bind.Open(0)
	if err != nil {
		t.Fatal(err)
	}
	if !bind.socket.LocalAddr().(*net.UDPAddr).IP.Equal(net.IPv4(127, 0, 0, 1)) {
		t.Fatal("responder is exposed beyond localhost")
	}
	if _, err := bind.ParseEndpoint("192.0.2.1:51820"); err == nil {
		t.Fatal("responder accepted an external endpoint")
	}
	if err := bind.Close(); err != nil {
		t.Fatal(err)
	}
	if _, _, err := bind.Open(port); err != nil {
		t.Fatal("responder didn't release its port:", err)
	}
	bind.Close()
}

func TestLoopbackRejectsUnrelatedTraffic(t *testing.T) {
	reflector := newReflectorTUN()
	defer reflector.Close()
	packet := testLoopbackPacket()
	packet[19] = 2
	if _, err := reflector.Write([][]byte{{}, {0x45}, packet}, 0); err != nil {
		t.Fatal(err)
	}
	select {
	case <-reflector.packets:
		t.Fatal("responder reflected traffic outside the loopback profile")
	default:
	}
}
