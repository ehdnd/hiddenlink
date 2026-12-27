package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"hiddenlink/engine/internal/dns"
	"hiddenlink/engine/internal/fakephone"
	"hiddenlink/engine/internal/link"
	"hiddenlink/engine/internal/socks"
)

// startSingBox runs sing-box where the tests expect the phone. It sends port 53
// of every address to one service and port 7 to the other.
func startSingBox(t *testing.T, resolver, echo netip.AddrPort) (server netip.AddrPort) {
	t.Helper()
	program := os.Getenv("HL_SINGBOX")
	if program == "" {
		t.Skip("HL_SINGBOX does not say where sing-box is")
	}
	reserved, err := net.Listen("tcp4", phoneAddr+":0")
	if err != nil {
		t.Fatal(err)
	}
	server = netip.MustParseAddrPort(reserved.Addr().String())
	reserved.Close()

	config := filepath.Join(t.TempDir(), "config.json")
	if err := os.WriteFile(config, fmt.Appendf(nil, `{
		"log": {"level": "warn"},
		"inbounds": [{
			"type": "mixed", "listen": %q, "listen_port": %d,
			"users": [{"username": "tab", "password": %q}]
		}],
		"outbounds": [{"type": "direct", "tag": "direct"}],
		"route": {"rules": [
			{"port": 53, "outbound": "direct", "override_address": %q, "override_port": %d},
			{"port": 7, "outbound": "direct", "override_address": %q, "override_port": %d}
		]}
	}`, server.Addr(), server.Port(), code, resolver.Addr(), resolver.Port(), echo.Addr(), echo.Port()), 0o600); err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	proxy := exec.Command(program, "run", "-c", config)
	proxy.Stdout, proxy.Stderr = &out, &out
	if err := proxy.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		proxy.Process.Kill()
		proxy.Wait()
		if t.Failed() {
			t.Logf("sing-box said:\n%s", &out)
		}
	})
	eventually(t, "sing-box is ready", func() bool {
		conn, err := net.Dial("tcp4", server.String())
		if err != nil {
			return false
		}
		conn.Close()
		return true
	})
	return server
}

func startResolver(t *testing.T) netip.AddrPort {
	return startService(t, "127.0.0.1", fakephone.ServeDNS, fakephone.Answer)
}

func startEcho(t *testing.T, host string) netip.AddrPort {
	return startService(t, host, func(c net.Conn) { io.Copy(c, c); c.Close() }, bytes.Clone)
}

// startService offers a service on the same port of TCP and UDP.
func startService(t *testing.T, host string, serve func(net.Conn), answer func([]byte) []byte) netip.AddrPort {
	t.Helper()
	var l net.Listener
	var socket net.PacketConn
	for {
		var err error
		if l, err = net.Listen("tcp4", host+":0"); err != nil {
			t.Fatal(err)
		}
		if socket, err = net.ListenPacket("udp4", l.Addr().String()); err == nil {
			break
		}
		l.Close()
	}
	t.Cleanup(func() { l.Close(); socket.Close() })
	go func() {
		for {
			conn, err := l.Accept()
			if err != nil {
				return
			}
			go serve(conn)
		}
	}()
	go func() {
		b := make([]byte, 64<<10)
		for {
			n, from, err := socket.ReadFrom(b)
			if err != nil {
				return
			}
			socket.WriteTo(answer(b[:n]), from)
		}
	}()
	return netip.MustParseAddrPort(l.Addr().String())
}

func TestSingBoxProtocol(t *testing.T) {
	resolver, near, far := startResolver(t), startEcho(t, "127.0.0.1"), startEcho(t, "127.0.0.2")
	server := &socks.Server{
		Addr: startSingBox(t, resolver, near), User: "tab", Pass: code, Dialer: newDialer(),
	}
	if err := server.Login(t.Context(), time.Second); err != nil {
		t.Errorf("right code: %v", err)
	}
	stranger := &socks.Server{Addr: server.Addr, User: "tab", Pass: "000000", Dialer: newDialer()}
	if err := stranger.Login(t.Context(), time.Second); !errors.Is(err, socks.ErrAuth) {
		t.Errorf("wrong code: %v", err)
	}

	for _, pipelined := range []bool{false, true} {
		if pipelined {
			server.SetPipelined()
		}
		conn, err := server.Connect(t.Context(), near)
		if err != nil {
			t.Fatalf("pipelined %v: %v", pipelined, err)
		}
		expectEcho(t, conn, "hello")
		conn.Close()
		for _, mode := range []socks.UDPMode{socks.UDPOverTCP, socks.UDPAssociate} {
			t.Run(fmt.Sprintf("%s pipelined=%v", mode, pipelined), func(t *testing.T) {
				testDatagrams(t, server, mode, near, far, resolver)
			})
		}
		if server.Pipelined() != pipelined {
			t.Error("pipelining was given up")
		}
	}
}

func testDatagrams(t *testing.T, server *socks.Server, mode socks.UDPMode, near, far, resolver netip.AddrPort) {
	conn, err := server.OpenPacketConn(t.Context(), mode, near)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	giveUp := time.AfterFunc(5*time.Second, func() { conn.Close() })
	defer giveUp.Stop()
	query := dns.Query("example.org")
	for _, d := range []struct {
		to            netip.AddrPort
		payload, want []byte
	}{
		{near, []byte("one"), []byte("one")},
		{far, make([]byte, 1200), make([]byte, 1200)},
		{resolver, query, fakephone.Answer(query)},
		{near, []byte("two"), []byte("two")},
		{far, nil, nil},
	} {
		if err := conn.Send(d.payload, d.to); err != nil {
			t.Fatal(err)
		}
		got, from, err := conn.Receive()
		if err != nil || from != d.to || !bytes.Equal(got, d.want) {
			t.Fatalf("got %d bytes from %v, %v; want %d from %v", len(got), from, err, len(d.want), d.to)
		}
	}
}

func TestSingBoxAsPhone(t *testing.T) {
	port := startSingBox(t, startResolver(t), startEcho(t, "127.0.0.1")).Port()
	app := startApp(t)
	app.expect(link.Idle)
	app.configure(port, "000000")
	app.send(ownNet)
	app.expect(link.Searching)
	app.expect(link.AuthFailed)
	app.configure(port, code)
	app.expect(link.Searching)
	app.expect(link.Up)
	if s := app.expect(link.Up); s.UDP != socks.UDPOverTCP {
		t.Errorf("UDP mode %q", s.UDP)
	}
	tablet := app.connect()
	expectTCP(t, tablet).Close()
	expectUDP(t, tablet)
	expectDNS(t, tablet)
	app.send(`{"t":"quit"}`)
	app.expectExit()
}
