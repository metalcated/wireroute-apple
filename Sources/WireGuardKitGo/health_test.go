// SPDX-License-Identifier: MIT

package main

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/curve25519"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/conn/bindtest"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/tuntest"
)

type healthBind struct {
	conn.Bind
	opened uint32
}

func (b *healthBind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
	receivers, actual, err := b.Bind.Open(port)
	if err == nil {
		atomic.AddUint32(&b.opened, 1)
	}
	return receivers, actual, err
}

// Use WireGuard's in-memory transports, ephemeral keys and no VPN interfaces or external servers.
func TestHealthHandshake(t *testing.T) {
	binds := bindtest.NewChannelBinds()
	client := &healthBind{Bind: binds[0]}
	binds[0] = client
	var tunnels [2]*tuntest.ChannelTUN
	var private, public [2]string
	for i := range binds {
		secret := make([]byte, 32)
		if _, err := rand.Read(secret); err != nil {
			t.Fatal(err)
		}
		key, err := curve25519.X25519(secret, curve25519.Basepoint)
		if err != nil {
			t.Fatal(err)
		}
		private[i], public[i] = hex.EncodeToString(secret), hex.EncodeToString(key)
	}
	for i, bind := range binds {
		logger := device.NewLogger(device.LogLevelSilent, "")
		tunnels[i] = tuntest.NewChannelTUN()
		dev := device.NewDevice(tunnels[i].TUN(), bind, logger)
		handle := int32(i)
		tunnelHandles[handle] = tunnelHandle{dev, logger}
		t.Cleanup(func() { wgTurnOff(handle) })
		cfg := fmt.Sprintf("private_key=%s\npublic_key=%s\nendpoint=127.0.0.1:%d\nallowed_ip=192.0.2.%d/32\n", private[i], public[1-i], i+1, 2-i)
		if err := dev.IpcSet(cfg); err != nil {
			t.Fatal(err)
		}
		if err := dev.Up(); err != nil {
			t.Fatal(err)
		}
	}
	if requestHandshake(-1, public[1]) || requestHandshake(0, "invalid") || requestHandshake(0, public[0]) {
		t.Fatal("accepted an unknown handle, malformed key or unconfigured peer")
	}
	if !requestHandshake(0, public[1]) {
		t.Fatal("handshake request failed")
	}
	waitForHandshake(t)
	packet := tuntest.Ping(netip.MustParseAddr("192.0.2.2"), netip.MustParseAddr("192.0.2.1"))
	transfer := func() {
		t.Helper()
		select {
		case tunnels[0].Outbound <- packet:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out sending test traffic")
		}
		select {
		case incoming := <-tunnels[1].Inbound:
			if !bytes.Equal(incoming, packet) {
				t.Fatal("packet changed")
			}
		case <-time.After(2 * time.Second):
			t.Fatal("timed out receiving test traffic")
		}
	}
	transfer()
	opened := atomic.LoadUint32(&client.opened)
	wgBumpSockets(0)
	for deadline := time.Now().Add(2 * time.Second); atomic.LoadUint32(&client.opened) == opened; {
		if time.Now().After(deadline) {
			t.Fatal("bind never reopened")
		}
		time.Sleep(time.Millisecond)
	}
	transfer()

	// ChannelBind exposes two routes to the same in-memory device. Change
	// only that endpoint, check the existing peer and exercise both routes.
	for _, port := range []int{1, 3, 1} {
		target := fmt.Sprintf("127.0.0.1:%d", port)
		update := fmt.Sprintf("public_key=%s\nupdate_only=true\nendpoint=%s\n", public[1], target)
		if err := tunnelHandles[0].IpcSet(update); err != nil {
			t.Fatal(err)
		}
		runtime, err := tunnelHandles[0].IpcGet()
		if err != nil || strings.Count(runtime, "public_key=") != 1 ||
			!strings.Contains(runtime, "endpoint="+target+"\n") ||
			!strings.Contains(runtime, "allowed_ip=192.0.2.2/32\n") {
			t.Fatal("endpoint update lost the peer, address, or routes")
		}
		transfer()
	}
}

func waitForHandshake(t *testing.T) {
	t.Helper()
	for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); {
		config, err := tunnelHandles[0].IpcGet()
		if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(config, "last_handshake_time_sec=") && !strings.Contains(config, "last_handshake_time_sec=0\n") {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("no completed handshake in runtime counters")
}
